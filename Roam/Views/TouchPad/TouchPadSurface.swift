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
    /// 0...1000 across the field.
    @ObservationIgnored var onRawTouch: ((AppleTVTouchPhase, CGPoint) -> Void)?
    @ObservationIgnored var onTimedMute: (Int) -> Void = { _ in }
    @ObservationIgnored var onSwipe: () -> Void = {}

    @ObservationIgnored private var rawTouch: (id: Int, start: CGPoint, time: TimeInterval, last: CGPoint)?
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

    /// One finger in the field goes to the TV as raw touches, and a short
    /// still tap also clicks. Zones and the volume rail keep the engine.
    private func forwardRaw(_ touch: TouchPadTouch, to send: (AppleTVTouchPhase, CGPoint) -> Void) -> Bool {
        let field = engine.layout.field
        guard field.width > 0, field.height > 0 else { return false }
        let scaled = CGPoint(
            x: min(max((touch.point.x - field.minX) / field.width, 0), 1) * 1000,
            y: min(max((touch.point.y - field.minY) / field.height, 0), 1) * 1000)

        guard let active = rawTouch else {
            guard touch.phase == .began, !engine.isTracking, engine.layout.region(at: touch.point) == .field else {
                return false
            }
            rawTouch = (touch.id, touch.point, touch.time, scaled)
            glowPoints[touch.id] = touch.point
            isTouching = true
            send(.began, scaled)
            return true
        }
        guard active.id == touch.id else { return true }
        switch touch.phase {
        case .began, .moved:
            rawTouch?.last = scaled
            glowPoints[touch.id] = touch.point
            send(.moved, scaled)
        case .ended, .cancelled:
            rawTouch = nil
            glowPoints[touch.id] = nil
            isTouching = false
            send(.ended, scaled)
            let travel = hypot(touch.point.x - active.start.x, touch.point.y - active.start.y)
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

    func reset() {
        if let rawTouch {
            self.rawTouch = nil
            glowPoints[rawTouch.id] = nil
            isTouching = false
            onRawTouch?(.ended, rawTouch.last)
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
    var onRawTouch: ((AppleTVTouchPhase, CGPoint) -> Void)?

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
