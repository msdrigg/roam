import CoreGraphics
import Foundation

enum TouchPadTuning {
    // Layout, in points.
    static let headerHeight: CGFloat = 52
    static let headerZoneWidth: CGFloat = 52
    static let backZoneSize: CGFloat = 60
    static let railWidth: CGFloat = 52
    static let powerDeadSpace: CGFloat = 12
    static let chipWidth: CGFloat = 60
    static let chipHeight: CGFloat = 48
    static let chipSpacing: CGFloat = 6
    static let menuGap: CGFloat = 12

    // One finger.
    static let firstStep: CGFloat = 28
    /// Virtual distance from the first step to the second along the same
    /// direction, wider so a single flick does not overshoot into a double move.
    static let secondStep: CGFloat = 80
    /// Virtual distance per step after the second. At slow speeds gain is 1,
    /// so this is also the physical spacing of a slow drag.
    static let nextStep: CGFloat = 64
    static let perpendicularFactor: CGFloat = 1.3
    /// Finger speed (pt/s) below which virtual distance equals physical distance.
    static let lowSpeed: CGFloat = 180
    /// Finger speed (pt/s) where velocity gain reaches `maxSpeedGain`.
    static let highSpeed: CGFloat = 1100
    static let maxSpeedGain: CGFloat = 3.2
    /// EMA time constants for ramping speed up and down. Ramping up slowly keeps
    /// brief single flicks at one step; ramping down quickly drops back to fine
    /// spacing as soon as the finger slows.
    static let speedAttack: TimeInterval = 0.09
    static let speedRelease: TimeInterval = 0.025
    static let tapSlop: CGFloat = 10
    static let holdDelay: TimeInterval = 0.45
    static let forceThreshold: Double = 0.75
    static let forceReleaseThreshold: Double = 0.45
    /// Tight deadzone so slow drags keep resetting the rest timer instead of
    /// entering key repeat.
    static let restSlop: CGFloat = 3
    static let restDelay: TimeInterval = 1.0
    static let restBreak: CGFloat = 6
    static let repeatInterval: TimeInterval = 1.0 / 6
    static let fastRepeatInterval: TimeInterval = 1.0 / 12
    static let fastRepeatAfter: TimeInterval = 1.5
    /// Each Rev or Fwd press steps the Roku's scan speed, so these come slowly.
    static let mediaRepeatInterval: TimeInterval = 1.0

    // Two fingers.
    static let pairTapSlop: CGFloat = 12
    static let pairSwipe: CGFloat = 40
    static let pairVolumeStep: CGFloat = 16

    // Volume rail.
    static let railStep: CGFloat = 14
    static let railHoldDelay: TimeInterval = 0.35
    static let railRepeatInterval: TimeInterval = 1.0 / 8
    static let railReleaseSlop: CGFloat = 16
    static let tapToPickTimeout: TimeInterval = 5
    static let railLinger: TimeInterval = 2
}

struct TouchPadTouch: Equatable {
    enum Phase: Equatable {
        case began, moved, ended, cancelled
    }

    var id: Int
    var phase: Phase
    var point: CGPoint
    var time: TimeInterval
    /// Force divided by the maximum possible force, or nil where the hardware reports none.
    var force: Double?
}

enum TouchPadHaptic: Equatable {
    case light, medium, selection, heavy
}

enum TouchPadEvent: Equatable {
    /// `echo` marks a press with no zone under the finger, which the surface
    /// confirms by flashing the glyph in the middle of the field.
    case press(RemoteButton, echo: Bool)
    case haptic(TouchPadHaptic)
    case ripple(CGPoint)
    case swiped
    case timedMuteShown
    case timedMuteHighlighted(Int?)
    case timedMuteCommitted(Int)
    case timedMuteAwaitingTap
    case timedMuteHidden
}

enum TouchPadTimedMuteMenu: Equatable {
    case hidden
    case dragging(highlighted: Int?)
    case awaitingTap

    var isVisible: Bool { self != .hidden }
}

/// The touch pad's gesture grammar, free of UIKit and wall-clock time so it can
/// be driven from tests. Feed it touches, and call `tick(now:)` once
/// `nextDeadline` passes.
struct TouchPadEngine {
    private enum Axis {
        case horizontal, vertical
    }

    private struct Single {
        let id: Int
        let origin: TouchPadRegion
        let start: CGPoint
        let startTime: TimeInterval
        var point: CGPoint
        var lastTime: TimeInterval
        var alongProgress: CGFloat = 0
        var acrossProgress: CGFloat = 0
        var smoothedSpeed: CGFloat = 0
        var maxTravel: CGFloat = 0
        var steps = 0
        var axis: Axis = .horizontal
        var lastDirection: RemoteButton = .right
        var restPoint: CGPoint
        var restSince: TimeInterval
        var repeatStart: TimeInterval?
        var repeatByForce = false
        var nextRepeat: TimeInterval = 0
        var repeatsMedia = false
        var holdFired = false

        var isUndecided: Bool { steps == 0 && !holdFired }
    }

    private struct Pair {
        let ids: [Int]
        var points: [Int: CGPoint]
        let startCentroid: CGPoint
        let startTime: TimeInterval
        var maxTravel: CGFloat = 0
        var axis: Axis?
        var volumeSteps = 0
        var holdFired = false
    }

    private struct Rail {
        let id: Int
        let start: CGPoint
        let startTime: TimeInterval
        let third: TouchPadRailThird
        var point: CGPoint
        var maxTravel: CGFloat = 0
        var steps = 0
        var nextRepeat: TimeInterval?
        var picker = false
        /// The rail was showing when the finger landed. A tap or hold on a
        /// hidden rail only reveals it.
        let acts: Bool
        var revealed: Bool
        var sliding: Bool { maxTravel >= TouchPadTuning.tapSlop }
        var isUndecided: Bool { !sliding && nextRepeat == nil && !picker }
    }

    private enum Gesture {
        case none
        case single(Single)
        case pair(Pair)
        case rail(Rail)
        /// Decided or abandoned: everything is ignored until the last finger lifts.
        case finished
    }

    var layout: TouchPadLayout
    let durations: [Int]
    /// The device has a media player playing, paused or buffering, so a
    /// sideways swipe-and-rest scans instead of repeating the arrow.
    var mediaActive = false

    private(set) var touchPoints: [Int: CGPoint] = [:]
    /// How far the finger has slid along the rail in the current touch.
    private(set) var railOffset: CGFloat?
    private(set) var timedMuteMenu: TouchPadTimedMuteMenu = .hidden
    /// The rail draws only around volume activity.
    private(set) var railVisible = false
    private var railHideDeadline: TimeInterval?
    private var gesture: Gesture = .none
    private var tapToPickDeadline: TimeInterval?

    init(layout: TouchPadLayout, durations: [Int]) {
        self.layout = layout
        self.durations = durations
    }

    var isTracking: Bool { !touchPoints.isEmpty }

    var nextDeadline: TimeInterval? {
        [gestureDeadline, tapToPickDeadline, railHideDeadline].compactMap { $0 }.min()
    }

    private var gestureDeadline: TimeInterval? {
        switch gesture {
        case .single(let single):
            if single.holdFired {
                return nil
            }
            if single.steps == 0 {
                guard single.maxTravel < TouchPadTuning.tapSlop else { return nil }
                switch single.origin {
                case .field, .zone(.back): return single.startTime + TouchPadTuning.holdDelay
                default: return nil
                }
            }
            if single.repeatStart != nil {
                return single.nextRepeat
            }
            return single.restSince + TouchPadTuning.restDelay
        case .rail(let rail):
            if rail.picker {
                return nil
            }
            if let next = rail.nextRepeat {
                return next
            }
            if rail.sliding || (!rail.acts && rail.revealed) {
                return nil
            }
            return rail.startTime + TouchPadTuning.railHoldDelay
        case .pair(let pair):
            guard !pair.holdFired, pair.axis == nil, pair.maxTravel < TouchPadTuning.pairTapSlop else {
                return nil
            }
            return pair.startTime + TouchPadTuning.holdDelay
        case .none, .finished:
            return nil
        }
    }

    mutating func handle(_ touch: TouchPadTouch) -> [TouchPadEvent] {
        var events = tick(now: touch.time)
        switch touch.phase {
        case .began:
            touchPoints[touch.id] = touch.point
            began(touch, into: &events)
        case .moved:
            guard touchPoints[touch.id] != nil else { return events }
            touchPoints[touch.id] = touch.point
            moved(touch, into: &events)
        case .ended, .cancelled:
            guard touchPoints.removeValue(forKey: touch.id) != nil else { return events }
            ended(touch, into: &events)
            if touchPoints.isEmpty {
                gesture = .none
                railOffset = nil
            }
        }
        return events
    }

    mutating func tick(now: TimeInterval) -> [TouchPadEvent] {
        var events: [TouchPadEvent] = []
        var guardCount = 0
        while let deadline = nextDeadline, deadline <= now, guardCount < 1000 {
            guardCount += 1
            if let tapToPick = tapToPickDeadline, tapToPick <= deadline {
                tapToPickDeadline = nil
                timedMuteMenu = .hidden
                events.append(.timedMuteHidden)
                continue
            }
            if let hide = railHideDeadline, hide <= deadline {
                railHideDeadline = nil
                railVisible = false
                continue
            }
            fireDeadline(at: deadline, into: &events)
        }
        return events
    }

    /// Shows the rail for volume changed elsewhere, such as the phone's buttons.
    mutating func revealRail(now: TimeInterval) {
        showRail(until: now + TouchPadTuning.railLinger)
    }

    /// A rail touch or an open picker holds the rail up with no deadline.
    private mutating func showRail(until deadline: TimeInterval?) {
        railVisible = true
        if case .rail = gesture {
            railHideDeadline = nil
        } else if let deadline {
            railHideDeadline = max(deadline, tapToPickDeadline ?? deadline)
        } else {
            railHideDeadline = nil
        }
    }

    /// Clears every touch, for when the surface is disabled or leaves the screen.
    mutating func reset() -> [TouchPadEvent] {
        touchPoints = [:]
        gesture = .none
        railOffset = nil
        railVisible = false
        railHideDeadline = nil
        return dismissTimedMute()
    }

    /// Hides the chips, for when one is picked by a tap outside the engine.
    mutating func dismissTimedMute() -> [TouchPadEvent] {
        tapToPickDeadline = nil
        guard timedMuteMenu.isVisible else { return [] }
        timedMuteMenu = .hidden
        return [.timedMuteHidden]
    }

    // MARK: - Touch phases

    private mutating func began(_ touch: TouchPadTouch, into events: inout [TouchPadEvent]) {
        if timedMuteMenu == .awaitingTap, case .none = gesture {
            events += dismissTimedMute()
            gesture = .finished
            return
        }
        let region = layout.region(at: touch.point)
        switch gesture {
        case .none:
            switch region {
            case .outside, .passThrough:
                gesture = .finished
            case .rail:
                gesture = .rail(Rail(
                    id: touch.id, start: touch.point, startTime: touch.time,
                    third: layout.railThird(at: touch.point), point: touch.point,
                    acts: railVisible, revealed: railVisible))
                if railVisible {
                    railHideDeadline = nil
                }
            default:
                var single = Single(
                    id: touch.id, origin: region, start: touch.point, startTime: touch.time,
                    point: touch.point, lastTime: touch.time, restPoint: touch.point, restSince: touch.time)
                checkForce(touch, single: &single, into: &events)
                gesture = .single(single)
            }
        case .single(let single):
            guard single.isUndecided, region != .outside, region != .passThrough,
                let first = touchPoints[single.id]
            else { return }
            beginPair(single.id, first, with: touch)
        case .rail(let rail):
            guard rail.isUndecided, region != .outside, region != .passThrough,
                let first = touchPoints[rail.id]
            else { return }
            if railVisible {
                railHideDeadline = touch.time + TouchPadTuning.railLinger
            }
            beginPair(rail.id, first, with: touch)
        case .pair, .finished:
            return
        }
    }

    private mutating func beginPair(_ firstId: Int, _ first: CGPoint, with touch: TouchPadTouch) {
        gesture = .pair(Pair(
            ids: [firstId, touch.id],
            points: [firstId: first, touch.id: touch.point],
            startCentroid: Self.midpoint(first, touch.point),
            startTime: touch.time))
    }

    private mutating func moved(_ touch: TouchPadTouch, into events: inout [TouchPadEvent]) {
        switch gesture {
        case .single(var single) where single.id == touch.id:
            moveSingle(&single, to: touch, into: &events)
            gesture = .single(single)
        case .pair(var pair) where pair.ids.contains(touch.id):
            movePair(&pair, touch: touch, into: &events)
            gesture = .pair(pair)
        case .rail(var rail) where rail.id == touch.id:
            if rail.isUndecided, let single = fieldSwipe(from: rail, at: touch) {
                var single = single
                if railVisible {
                    railHideDeadline = touch.time + TouchPadTuning.railLinger
                }
                moveSingle(&single, to: touch, into: &events)
                gesture = .single(single)
                return
            }
            moveRail(&rail, to: touch, into: &events)
            gesture = .rail(rail)
        default:
            return
        }
    }

    /// A touch that starts on the rail and leaves it sideways is a swipe.
    private func fieldSwipe(from rail: Rail, at touch: TouchPadTouch) -> Single? {
        let dx = touch.point.x - rail.start.x
        let dy = touch.point.y - rail.start.y
        guard max(abs(dx), abs(dy)) >= TouchPadTuning.tapSlop, abs(dx) > abs(dy) else { return nil }
        return Single(
            id: rail.id, origin: .field, start: rail.start, startTime: rail.startTime,
            point: rail.start, lastTime: rail.startTime, restPoint: rail.start, restSince: rail.startTime)
    }

    private mutating func ended(_ touch: TouchPadTouch, into events: inout [TouchPadEvent]) {
        let cancelled = touch.phase == .cancelled
        switch gesture {
        case .single(let single) where single.id == touch.id:
            gesture = .finished
            if !cancelled {
                endSingle(single, at: touch, into: &events)
            }
        case .pair(let pair) where pair.ids.contains(touch.id):
            gesture = .finished
            let quick = touch.time - pair.startTime < TouchPadTuning.holdDelay
            if !cancelled, !pair.holdFired, pair.axis == nil, pair.maxTravel < TouchPadTuning.pairTapSlop, quick {
                events += [.press(.mute, echo: true), .haptic(.medium)]
            }
        case .rail(let rail) where rail.id == touch.id:
            gesture = .finished
            railOffset = nil
            endRail(rail, at: touch, cancelled: cancelled, into: &events)
            if railVisible {
                showRail(until: touch.time + TouchPadTuning.railLinger)
            }
        default:
            return
        }
    }

    // MARK: - One finger

    /// A force press sends Options immediately and counts as the touch's hold,
    /// so the timed hold cannot fire a second Options press.
    private func checkForce(_ touch: TouchPadTouch, single: inout Single, into events: inout [TouchPadEvent]) {
        guard let force = touch.force, force > TouchPadTuning.forceThreshold,
            single.isUndecided, single.origin == .field
        else { return }
        single.holdFired = true
        events += [.press(.options, echo: true), .haptic(.heavy)]
    }

    private mutating func moveSingle(_ single: inout Single, to touch: TouchPadTouch, into events: inout [TouchPadEvent]) {
        single.maxTravel = max(single.maxTravel, Self.distance(touch.point, single.start))
        checkForce(touch, single: &single, into: &events)
        guard !single.holdFired else {
            single.point = touch.point
            single.lastTime = touch.time
            return
        }

        if single.steps == 0 {
            single.point = touch.point
            single.lastTime = touch.time
            let dx = touch.point.x - single.start.x
            let dy = touch.point.y - single.start.y
            guard max(abs(dx), abs(dy)) >= TouchPadTuning.firstStep else { return }
            let axis: Axis = abs(dx) >= abs(dy) ? .horizontal : .vertical
            step(&single, axis: axis, positive: (axis == .horizontal ? dx : dy) > 0, at: touch, into: &events)
            single.alongProgress = 0
            single.acrossProgress = 0
            single.smoothedSpeed = 0
            events.append(.swiped)
            return
        }

        if single.repeatStart != nil {
            single.point = touch.point
            single.lastTime = touch.time
            let movedOut = Self.distance(touch.point, single.restPoint) > TouchPadTuning.restBreak
            let releasedForce =
                single.repeatByForce && (touch.force.map { $0 < TouchPadTuning.forceReleaseThreshold } ?? false)
            guard movedOut || releasedForce else { return }
            single.repeatStart = nil
            single.repeatByForce = false
            single.alongProgress = 0
            single.acrossProgress = 0
            single.smoothedSpeed = 0
            single.restPoint = touch.point
            single.restSince = touch.time
            return
        }

        let dx = touch.point.x - single.point.x
        let dy = touch.point.y - single.point.y
        let dt = touch.time - single.lastTime
        single.point = touch.point
        single.lastTime = touch.time

        if dt > 0.0001 {
            let instantSpeed = (dx * dx + dy * dy).squareRoot() / CGFloat(dt)
            let tau = instantSpeed > single.smoothedSpeed
                ? TouchPadTuning.speedAttack : TouchPadTuning.speedRelease
            let alpha = CGFloat(1 - exp(-dt / tau))
            single.smoothedSpeed += (instantSpeed - single.smoothedSpeed) * alpha
        }

        let gain = Self.speedGain(for: single.smoothedSpeed)
        single.alongProgress += (single.axis == .horizontal ? dx : dy) * gain
        single.acrossProgress += (single.axis == .horizontal ? dy : dx) * gain

        let perpendicularNeeded = TouchPadTuning.nextStep * TouchPadTuning.perpendicularFactor
        while true {
            let continuingFirst =
                single.steps == 1
                && (single.alongProgress > 0) == (single.lastDirection == .right || single.lastDirection == .down)
            let needed = continuingFirst ? TouchPadTuning.secondStep : TouchPadTuning.nextStep
            if abs(single.acrossProgress) >= perpendicularNeeded,
                abs(single.acrossProgress) > abs(single.alongProgress)
            {
                let axis: Axis = single.axis == .horizontal ? .vertical : .horizontal
                step(&single, axis: axis, positive: single.acrossProgress > 0, at: touch, into: &events)
                single.alongProgress = 0
                single.acrossProgress = 0
                break
            } else if abs(single.alongProgress) >= needed {
                let positive = single.alongProgress > 0
                step(&single, axis: single.axis, positive: positive, at: touch, into: &events)
                single.alongProgress -= positive ? needed : -needed
                single.acrossProgress = 0
            } else {
                break
            }
        }
        if Self.distance(touch.point, single.restPoint) > TouchPadTuning.restSlop {
            single.restPoint = touch.point
            single.restSince = touch.time
        } else if let force = touch.force, force > TouchPadTuning.forceThreshold {
            emitRepeat(&single, at: touch.time, byForce: true, into: &events)
        }
    }

    private func emitRepeat(
        _ single: inout Single, at time: TimeInterval, byForce: Bool, into events: inout [TouchPadEvent]
    ) {
        if single.repeatStart == nil {
            single.repeatStart = time
            single.repeatByForce = byForce
            single.repeatsMedia =
                mediaActive && (single.lastDirection == .left || single.lastDirection == .right)
        }
        if single.repeatsMedia {
            let scan: RemoteButton = single.lastDirection == .left ? .rewind : .fastForward
            events += [.press(scan, echo: true), .haptic(.medium)]
            single.nextRepeat = time + TouchPadTuning.mediaRepeatInterval
        } else {
            events += [.press(single.lastDirection, echo: false), .haptic(.light)]
            let fast = time - (single.repeatStart ?? time) >= TouchPadTuning.fastRepeatAfter
            single.nextRepeat =
                time + (fast ? TouchPadTuning.fastRepeatInterval : TouchPadTuning.repeatInterval)
        }
    }

    private static func speedGain(for speed: CGFloat) -> CGFloat {
        guard speed > TouchPadTuning.lowSpeed else { return 1 }
        let span = TouchPadTuning.highSpeed - TouchPadTuning.lowSpeed
        let fraction = min(1, (speed - TouchPadTuning.lowSpeed) / span)
        return 1 + (TouchPadTuning.maxSpeedGain - 1) * fraction
    }

    private func step(
        _ single: inout Single, axis: Axis, positive: Bool, at touch: TouchPadTouch,
        into events: inout [TouchPadEvent]
    ) {
        let direction: RemoteButton =
            switch axis {
            case .horizontal: positive ? .right : .left
            case .vertical: positive ? .down : .up
            }
        single.axis = axis
        single.lastDirection = direction
        single.steps += 1
        single.restPoint = touch.point
        single.restSince = touch.time
        events += [.press(direction, echo: false), .haptic(.light)]
    }

    private func endSingle(_ single: Single, at touch: TouchPadTouch, into events: inout [TouchPadEvent]) {
        guard single.isUndecided, single.maxTravel < TouchPadTuning.tapSlop else { return }
        switch single.origin {
        case .field:
            guard touch.time - single.startTime < TouchPadTuning.holdDelay else { return }
            events += [.press(.select, echo: false), .haptic(.medium), .ripple(touch.point)]
        case .zone(let button):
            events += [.press(button, echo: false), .haptic(.medium)]
        case .deadSpace, .passThrough, .rail, .outside:
            return
        }
    }

    // MARK: - Two fingers

    private mutating func movePair(_ pair: inout Pair, touch: TouchPadTouch, into events: inout [TouchPadEvent]) {
        pair.points[touch.id] = touch.point
        guard !pair.holdFired else { return }
        guard let first = pair.points[pair.ids[0]], let second = pair.points[pair.ids[1]] else { return }
        let centroid = Self.midpoint(first, second)
        let dx = centroid.x - pair.startCentroid.x
        let dy = centroid.y - pair.startCentroid.y
        pair.maxTravel = max(pair.maxTravel, (dx * dx + dy * dy).squareRoot())

        if pair.axis == nil {
            if abs(dx) >= TouchPadTuning.pairSwipe, abs(dx) > abs(dy) {
                pair.axis = .horizontal
                events += [.press(dx < 0 ? .rewind : .fastForward, echo: true), .haptic(.medium)]
            } else if abs(dy) >= TouchPadTuning.pairVolumeStep, abs(dy) > abs(dx) {
                pair.axis = .vertical
            }
        }
        guard pair.axis == .vertical else { return }
        let target = Int((-dy / TouchPadTuning.pairVolumeStep).rounded(.towardZero))
        while pair.volumeSteps != target {
            let louder = pair.volumeSteps < target
            pair.volumeSteps += louder ? 1 : -1
            events += [.press(louder ? .volumeUp : .volumeDown, echo: true), .haptic(.selection)]
            revealRail(now: touch.time)
        }
    }

    // MARK: - Volume rail

    private mutating func moveRail(_ rail: inout Rail, to touch: TouchPadTouch, into events: inout [TouchPadEvent]) {
        rail.point = touch.point
        rail.maxTravel = max(rail.maxTravel, Self.distance(touch.point, rail.start))
        if rail.picker {
            let chip = layout.timedMuteChip(at: touch.point, count: durations.count)
            if timedMuteMenu != .dragging(highlighted: chip) {
                timedMuteMenu = .dragging(highlighted: chip)
                events.append(.timedMuteHighlighted(chip))
                if chip != nil {
                    events.append(.haptic(.selection))
                }
            }
            return
        }
        guard rail.nextRepeat == nil, rail.sliding else { return }
        rail.revealed = true
        railVisible = true
        railOffset = touch.point.y - rail.start.y
        let target = Int(((rail.start.y - touch.point.y) / TouchPadTuning.railStep).rounded(.towardZero))
        while rail.steps != target {
            let louder = rail.steps < target
            rail.steps += louder ? 1 : -1
            events += [.press(louder ? .volumeUp : .volumeDown, echo: false), .haptic(.selection)]
        }
    }

    private mutating func endRail(
        _ rail: Rail, at touch: TouchPadTouch, cancelled: Bool, into events: inout [TouchPadEvent]
    ) {
        if rail.picker {
            let chip = cancelled ? nil : layout.timedMuteChip(at: touch.point, count: durations.count)
            let slop = -TouchPadTuning.railReleaseSlop
            if let chip {
                timedMuteMenu = .hidden
                events.append(.timedMuteCommitted(durations[chip]))
            } else if !cancelled, layout.rail.insetBy(dx: slop, dy: slop).contains(touch.point) {
                timedMuteMenu = .awaitingTap
                tapToPickDeadline = touch.time + TouchPadTuning.tapToPickTimeout
                events.append(.timedMuteAwaitingTap)
            } else {
                timedMuteMenu = .hidden
                events.append(.timedMuteHidden)
            }
            return
        }
        guard !cancelled, rail.nextRepeat == nil, !rail.sliding else { return }
        guard rail.acts else {
            railVisible = true
            events.append(.haptic(.light))
            return
        }
        events += [.press(rail.third.button, echo: false), .haptic(.medium)]
    }

    // MARK: - Deadlines

    private mutating func fireDeadline(at time: TimeInterval, into events: inout [TouchPadEvent]) {
        switch gesture {
        case .single(var single):
            if single.steps == 0 {
                if single.origin == .zone(.back) {
                    single.holdFired = true
                    events += [.press(.home, echo: true), .haptic(.heavy)]
                } else {
                    single.holdFired = true
                    events += [.press(.options, echo: true), .haptic(.heavy)]
                }
            } else {
                emitRepeat(&single, at: time, byForce: single.repeatByForce, into: &events)
            }
            gesture = .single(single)
        case .rail(var rail):
            if !rail.acts {
                rail.revealed = true
                railVisible = true
                events.append(.haptic(.light))
            } else if rail.nextRepeat == nil, rail.third == .middle {
                rail.picker = true
                timedMuteMenu = .dragging(highlighted: nil)
                events += [.timedMuteShown, .haptic(.heavy)]
            } else {
                events += [.press(rail.third.button, echo: false), .haptic(.selection)]
                rail.nextRepeat = time + TouchPadTuning.railRepeatInterval
            }
            gesture = .rail(rail)
        case .pair(var pair):
            pair.holdFired = true
            events += [.press(.playPause, echo: true), .haptic(.heavy)]
            gesture = .pair(pair)
        case .none, .finished:
            return
        }
    }

    // MARK: - Media state

    /// Reads the `state` attribute of a `query-media-player` reply, for
    /// example `<player error="false" state="play">`.
    static func mediaPlayerIsActive(_ reply: Data) -> Bool {
        ["play", "pause", "buffer", "buffering"].contains(mediaPlayerState(reply))
    }

    static func mediaPlayerState(_ reply: Data) -> String? {
        guard let text = String(data: reply, encoding: .utf8),
            let tag = text.range(of: "<player\\b[^>]*>", options: .regularExpression),
            let state = text[tag].range(of: "state=\"[^\"]*\"", options: .regularExpression)
        else { return nil }
        return text[state].dropFirst("state=\"".count).dropLast().lowercased()
    }

    // MARK: - Geometry

    private static func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat {
        let dx = a.x - b.x
        let dy = a.y - b.y
        return (dx * dx + dy * dy).squareRoot()
    }

    private static func midpoint(_ a: CGPoint, _ b: CGPoint) -> CGPoint {
        CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
    }
}

/// What the lock screen and headphone play and pause commands should do. Roku has
/// one Play key that toggles, and AirPods send "play" just for being put in.
enum TVPlayback: Equatable {
    case playing, paused
    /// No answer, or nothing with a play state, such as live TV and HDMI.
    case unknown

    init(mediaPlayerState: String?) {
        switch mediaPlayerState {
        case "play", "buffer", "buffering": self = .playing
        case "pause": self = .paused
        default: self = .unknown
        }
    }

    func needsPlayKey(toPlay: Bool) -> Bool {
        toPlay ? self == .paused : self != .paused
    }
}
