#if os(iOS)
import Observation
import QuartzCore
import RoamAppleTV
import SwiftUI
import UIKit

/// Drives a `TouchPadEngine` from UIKit touches and turns its events into
/// haptics, visual feedback and presses.
@MainActor
@Observable
final class TouchPadModel {
    struct Flash: Equatable {
        let button: RemoteButton
        let serial: Int
    }

    struct Ripple: Equatable {
        let point: CGPoint
        let serial: Int
    }

    private(set) var glowPoints: [Int: CGPoint] = [:]
    private(set) var knurlPhase: CGFloat = 0
    private(set) var timedMuteMenu: TouchPadTimedMuteMenu = .hidden
    private(set) var isTouching = false
    private(set) var railVisible = false
    private(set) var flashCounts: [RemoteButton: Int] = [:]
    private(set) var echo: Flash?
    private(set) var ripple: Ripple?

    @ObservationIgnored var onPress: (RemoteButton) -> Void = { _ in }
    /// Set for an Apple TV, which takes the finger's path itself. Points run
    /// 0...1000 across the TV's touch surface.
    @ObservationIgnored var onRawTouch: ((AppleTVTouchPhase, CGPoint, TimeInterval) -> Void)?
    @ObservationIgnored var onTimedMute: (Int) -> Void = { _ in }
    @ObservationIgnored var onSwipe: () -> Void = {}

    @ObservationIgnored private var rawTouch: RawTouch?
    @ObservationIgnored private var holdTimer: Timer?
    @ObservationIgnored private var engine: TouchPadEngine
    @ObservationIgnored private var knurlBase: CGFloat = 0
    @ObservationIgnored private var serial = 0
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private let light = UIImpactFeedbackGenerator(style: .light)
    @ObservationIgnored private let medium = UIImpactFeedbackGenerator(style: .medium)
    @ObservationIgnored private let heavy = UIImpactFeedbackGenerator(style: .heavy)
    @ObservationIgnored private let selection = UISelectionFeedbackGenerator()

    init() {
        engine = TouchPadEngine(
            layout: TouchPadLayout(size: .zero, isRightToLeft: false, showsBackZone: false),
            durations: TimedMuteController.durations)
    }

    func setLayout(_ layout: TouchPadLayout) {
        guard engine.layout != layout else { return }
        engine.layout = layout
    }

    func setMediaActive(_ active: Bool) {
        engine.mediaActive = active
    }

    func claims(_ point: CGPoint) -> Bool {
        engine.layout.claims(point)
    }

    func flashCount(_ button: RemoteButton) -> Int {
        flashCounts[button] ?? 0
    }

    func receive(_ touch: TouchPadTouch) {
        if touch.phase == .began {
            light.prepare()
            medium.prepare()
            heavy.prepare()
            selection.prepare()
        }
        if let onRawTouch, forwardRaw(touch, to: onRawTouch) {
            return
        }
        apply(engine.handle(touch))
    }

    /// One finger in the field drives a virtual touch on the TV, and a short
    /// still tap also clicks. A second finger before the first moves or holds
    /// hands both touches to the engine so two-finger gestures work on Apple TV.
    /// Zones and the volume rail keep the engine.
    private func forwardRaw(_ touch: TouchPadTouch, to send: @escaping (AppleTVTouchPhase, CGPoint, TimeInterval) -> Void) -> Bool {
        guard var active = rawTouch else {
            guard touch.phase == .began, !engine.isTracking, engine.layout.region(at: touch.point) == .field else {
                return false
            }
            rawTouch = RawTouch(
                id: touch.id, start: touch.point, current: touch.point, time: touch.time,
                virtual: AppleTVVirtualTouch(send: send))
            glowPoints[touch.id] = touch.point
            isTouching = true
            scheduleRawHold(id: touch.id, at: touch.time + TouchPadTuning.holdDelay)
            return true
        }
        if active.id != touch.id {
            guard touch.phase == .began, !active.held, active.maxTravel < TouchPadTuning.tapSlop else {
                return true
            }
            let region = engine.layout.region(at: touch.point)
            guard region != .outside, region != .passThrough else { return true }
            holdTimer?.invalidate()
            holdTimer = nil
            active.virtual.cancel(time: touch.time)
            rawTouch = nil
            let first = TouchPadTouch(id: active.id, phase: .began, point: active.current, time: touch.time)
            apply(engine.handle(first) + engine.handle(touch))
            return true
        }
        let offset = CGPoint(x: touch.point.x - active.start.x, y: touch.point.y - active.start.y)
        switch touch.phase {
        case .began, .moved:
            active.current = touch.point
            active.maxTravel = max(active.maxTravel, hypot(offset.x, offset.y))
            if !active.held {
                active.virtual.move(by: offset, downTime: active.time, time: touch.time)
            }
            rawTouch = active
            glowPoints[touch.id] = touch.point
        case .ended, .cancelled:
            rawTouch = nil
            glowPoints[touch.id] = nil
            isTouching = false
            holdTimer?.invalidate()
            holdTimer = nil
            if active.held {
                send(.holdEnded, .zero, touch.time)
                return true
            }
            active.virtual.end(downTime: active.time, time: touch.time)
            let travel = hypot(offset.x, offset.y)
            if touch.phase == .ended, travel < TouchPadTuning.tapSlop, touch.time - active.time < TouchPadTuning.holdDelay {
                light.impactOccurred()
                serial += 1
                ripple = Ripple(point: touch.point, serial: serial)
                onPress(.select)
            } else if travel >= TouchPadTuning.tapSlop {
                onSwipe()
            }
        }
        return true
    }

    /// A finger still within tap distance at the hold delay holds Select, which
    /// opens the TV's context menu, until it lifts.
    private func scheduleRawHold(id: Int, at deadline: TimeInterval) {
        holdTimer?.invalidate()
        let timer = Timer(timeInterval: max(0, deadline - CACurrentMediaTime()), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, var active = self.rawTouch, active.id == id,
                      active.maxTravel < TouchPadTuning.tapSlop else { return }
                active.held = true
                self.rawTouch = active
                self.medium.impactOccurred()
                active.virtual.send(.holdBegan, .zero, CACurrentMediaTime())
            }
        }
        timer.tolerance = 0
        RunLoop.main.add(timer, forMode: .common)
        holdTimer = timer
    }

    func reset() {
        holdTimer?.invalidate()
        holdTimer = nil
        if var rawTouch {
            self.rawTouch = nil
            glowPoints[rawTouch.id] = nil
            isTouching = false
            if rawTouch.held {
                rawTouch.virtual.send(.holdEnded, .zero, CACurrentMediaTime())
            } else {
                rawTouch.virtual.end(downTime: rawTouch.time, time: CACurrentMediaTime())
            }
        }
        apply(engine.reset())
    }

    func revealRail() {
        engine.revealRail(now: CACurrentMediaTime())
        apply([])
    }

    /// A chip was tapped while the menu waited for one.
    func pickTimedMute(_ seconds: Int) {
        apply(engine.dismissTimedMute())
        onTimedMute(seconds)
    }

    private func fireTimer() {
        timer = nil
        apply(engine.tick(now: CACurrentMediaTime()))
    }

    private func apply(_ events: [TouchPadEvent]) {
        for event in events {
            switch event {
            case .press(let button, let echoes):
                serial += 1
                flashCounts[button, default: 0] += 1
                if echoes {
                    echo = Flash(button: button, serial: serial)
                }
                onPress(button)
            case .haptic(let kind):
                switch kind {
                case .light: light.impactOccurred()
                case .medium: medium.impactOccurred()
                case .heavy: heavy.impactOccurred()
                case .selection: selection.selectionChanged()
                }
            case .ripple(let point):
                serial += 1
                ripple = Ripple(point: point, serial: serial)
            case .swiped:
                onSwipe()
            case .timedMuteCommitted(let seconds):
                onTimedMute(seconds)
            case .timedMuteShown, .timedMuteHighlighted, .timedMuteAwaitingTap, .timedMuteHidden:
                break
            }
        }
        syncState()
        schedule()
    }

    private func syncState() {
        if glowPoints != engine.touchPoints {
            glowPoints = engine.touchPoints
        }
        if let offset = engine.railOffset {
            knurlPhase = knurlBase + offset
        } else if knurlBase != knurlPhase {
            knurlBase = knurlPhase
        }
        if timedMuteMenu != engine.timedMuteMenu {
            timedMuteMenu = engine.timedMuteMenu
        }
        if railVisible != engine.railVisible {
            railVisible = engine.railVisible
        }
        if isTouching != engine.isTracking {
            isTouching = engine.isTracking
        }
    }

    private func schedule() {
        timer?.invalidate()
        timer = nil
        guard let deadline = engine.nextDeadline else { return }
        let timer = Timer(timeInterval: max(0, deadline - CACurrentMediaTime()), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.fireTimer() }
        }
        timer.tolerance = 0
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }
}

private struct RawTouch {
    let id: Int
    let start: CGPoint
    var current: CGPoint
    let time: TimeInterval
    var virtual: AppleTVVirtualTouch
    var maxTravel: CGFloat = 0
    var held = false
}

/// Turns a finger's path into touches on the Apple TV's 1000-unit surface the
/// way Apple's iPhone remote does: the finger moves a virtual touch like a
/// mouse, amplified, starting on the side away from the swipe. When the touch
/// runs off an edge it lifts there and lands again near the centre, so one
/// flick can span several strokes. An absolute pad mapping makes the TV bounce
/// focus back after a swipe.
struct AppleTVVirtualTouch {
    static let gain: CGFloat = 4
    /// Finger travel, in points, before the swipe's direction is trusted.
    static let directionSlop: CGFloat = 4

    let send: (AppleTVTouchPhase, CGPoint, TimeInterval) -> Void
    private var position: CGPoint?
    private var applied = CGPoint.zero
    private var trace: [String] = []

    init(send: @escaping (AppleTVTouchPhase, CGPoint, TimeInterval) -> Void) {
        self.send = send
    }

    /// `travel` is the finger's offset from where it went down, in points.
    mutating func move(by travel: CGPoint, downTime: TimeInterval, time: TimeInterval) {
        if position == nil {
            guard hypot(travel.x, travel.y) >= Self.directionSlop else { return }
            var start = CGPoint(x: 500, y: 500)
            if abs(travel.x) >= abs(travel.y) {
                start.x = travel.x < 0 ? 800 : 200
            } else {
                start.y = travel.y < 0 ? 800 : 200
            }
            emit(.began, start, downTime)
            position = start
        }
        guard var point = position else { return }
        point.x += (travel.x - applied.x) * Self.gain
        point.y += (travel.y - applied.y) * Self.gain
        applied = travel
        while let edge = Self.crossing(point) {
            emit(.ended, edge.exit, time)
            point = edge.reentry
            emit(.began, point, time)
        }
        position = point
        emit(.moved, point, time)
    }

    mutating func end(downTime: TimeInterval, time: TimeInterval) {
        if let position {
            emit(.ended, position, time)
        } else {
            // A tap never chose a direction; the TV still sees the contact.
            emit(.began, CGPoint(x: 500, y: 500), downTime)
            emit(.ended, CGPoint(x: 500, y: 500), time)
        }
        Log.userInteraction.notice("Apple TV touch \(self.trace.joined(separator: " "), privacy: .public)")
    }

    /// Lifts an in-progress touch when handing off to a two-finger gesture,
    /// emitting nothing if no contact was sent yet.
    mutating func cancel(time: TimeInterval) {
        if let position {
            emit(.ended, position, time)
        }
    }

    private mutating func emit(_ phase: AppleTVTouchPhase, _ point: CGPoint, _ time: TimeInterval) {
        let code = switch phase {
        case .began: "b"
        case .moved: "m"
        case .ended: "e"
        case .holdBegan, .holdEnded: "h"
        }
        trace.append("\(code)\(Int(point.x)),\(Int(point.y))")
        send(phase, point, time)
    }

    /// Where a point past the surface's edge leaves it, and where it lands
    /// again: back near the centre, carrying the overshoot.
    private static func crossing(_ point: CGPoint) -> (exit: CGPoint, reentry: CGPoint)? {
        func overshoot(_ value: CGFloat) -> CGFloat? {
            if value < 0 { return value }
            if value > 1000 { return value - 1000 }
            return nil
        }
        let dx = overshoot(point.x), dy = overshoot(point.y)
        guard dx != nil || dy != nil else { return nil }
        let exit = CGPoint(x: min(max(point.x, 0), 1000), y: min(max(point.y, 0), 1000))
        let reentry = CGPoint(x: min(max(500 + (dx ?? 0), 0), 1000), y: min(max(500 + (dy ?? 0), 0), 1000))
        return (exit, reentry)
    }
}

/// Reports every raw touch and claims the touch sequence on the first contact,
/// so the pager's scroll and the sheet's dismiss pan never start from the pad.
final class TouchPadGestureRecognizer: UIGestureRecognizer {
    var onTouch: ((TouchPadTouch) -> Void)?
    private var lastPoints: [ObjectIdentifier: CGPoint] = [:]

    private func report(_ touch: UITouch, _ phase: TouchPadTouch.Phase) {
        let key = ObjectIdentifier(touch)
        let point = touch.location(in: view)
        let force: Double? =
            touch.maximumPossibleForce > 0 ? Double(touch.force / touch.maximumPossibleForce) : nil
        if phase == .ended || phase == .cancelled {
            lastPoints[key] = nil
        } else {
            lastPoints[key] = point
        }
        onTouch?(TouchPadTouch(id: key.hashValue, phase: phase, point: point, time: touch.timestamp, force: force))
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        // Three fingers belong to the system's editing gestures (paste,
        // undo), so the pad steps aside and lets them recognize.
        if lastPoints.count + touches.count >= 3 {
            state = state == .possible ? .failed : .cancelled
            return
        }
        for touch in touches {
            report(touch, .began)
        }
        state = state == .possible ? .began : .changed
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        for touch in touches {
            report(touch, .moved)
        }
        state = .changed
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        for touch in touches {
            report(touch, .ended)
        }
        state = lastPoints.isEmpty ? .ended : .changed
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        for touch in touches {
            report(touch, .cancelled)
        }
        state = lastPoints.isEmpty ? .cancelled : .changed
    }

    override func reset() {
        super.reset()
        // Touches still open when the recognizer is cancelled from outside
        // (disabled, or the system took the touch) never report an end.
        let now = CACurrentMediaTime()
        for (key, point) in lastPoints {
            onTouch?(TouchPadTouch(id: key.hashValue, phase: .cancelled, point: point, time: now))
        }
        lastPoints = [:]
    }
}

final class TouchPadSurfaceView: UIView, UIGestureRecognizerDelegate {
    let recognizer = TouchPadGestureRecognizer()
    var claims: (CGPoint) -> Bool = { _ in true }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isMultipleTouchEnabled = true
        recognizer.cancelsTouchesInView = false
        recognizer.delaysTouchesEnded = false
        recognizer.delegate = self
        addGestureRecognizer(recognizer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        super.point(inside: point, with: event) && claims(point)
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        false
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        true
    }
}

struct TouchPadTouchSurface: UIViewRepresentable {
    let model: TouchPadModel
    let isEnabled: Bool
    let mediaActive: Bool
    let onPress: (RemoteButton) -> Void
    let onTimedMute: (Int) -> Void
    let onSwipe: () -> Void
    var onRawTouch: ((AppleTVTouchPhase, CGPoint, TimeInterval) -> Void)?

    private func configure() {
        model.setMediaActive(mediaActive)
        model.onPress = onPress
        model.onRawTouch = onRawTouch
        model.onTimedMute = onTimedMute
        model.onSwipe = onSwipe
    }

    func makeUIView(context: Context) -> TouchPadSurfaceView {
        configure()
        let view = TouchPadSurfaceView()
        view.recognizer.onTouch = { [weak model] touch in
            model?.receive(touch)
        }
        view.claims = { [weak model] point in
            model?.claims(point) ?? false
        }
        view.recognizer.isEnabled = isEnabled
        return view
    }

    func updateUIView(_ view: TouchPadSurfaceView, context: Context) {
        configure()
        if view.recognizer.isEnabled != isEnabled {
            view.recognizer.isEnabled = isEnabled
            if !isEnabled {
                model.reset()
            }
        }
    }
}
#endif
