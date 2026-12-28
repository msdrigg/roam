import CoreGraphics
import Foundation
import Testing
@testable import Roam

/// 340x420 left to right: header y 0-52, field y 52-420, and the rail over
/// the field's left 52 points.
private struct Driver {
    var engine: TouchPadEngine
    var now: TimeInterval = 100
    var log: [(time: TimeInterval, event: TouchPadEvent)] = []

    init(size: CGSize = CGSize(width: 340, height: 420), rightToLeft: Bool = false, backZone: Bool = false) {
        engine = TouchPadEngine(
            layout: TouchPadLayout(size: size, isRightToLeft: rightToLeft, showsBackZone: backZone),
            durations: [30, 60, 90])
    }

    var events: [TouchPadEvent] { log.map(\.event) }

    var presses: [RemoteButton] {
        events.compactMap { if case .press(let button, _) = $0 { button } else { nil } }
    }

    var pressTimes: [TimeInterval] {
        log.compactMap { if case .press = $0.event { $0.time } else { nil } }
    }

    mutating func send(_ id: Int, _ phase: TouchPadTouch.Phase, _ x: CGFloat, _ y: CGFloat, force: Double? = nil) {
        let events = engine.handle(TouchPadTouch(id: id, phase: phase, point: CGPoint(x: x, y: y), time: now, force: force))
        log += events.map { (now, $0) }
    }

    mutating func down(_ x: CGFloat, _ y: CGFloat, id: Int = 1, force: Double? = nil) {
        send(id, .began, x, y, force: force)
    }

    mutating func move(_ x: CGFloat, _ y: CGFloat, id: Int = 1) {
        now += 0.01
        send(id, .moved, x, y)
    }

    mutating func up(_ x: CGFloat, _ y: CGFloat, id: Int = 1) {
        now += 0.01
        send(id, .ended, x, y)
    }

    /// Advances in small steps so each deadline fires close to its own time.
    mutating func wait(_ seconds: TimeInterval) {
        let end = now + seconds
        while now < end - 0.0001 {
            now = min(end, now + 0.005)
            log += engine.tick(now: now).map { (now, $0) }
        }
    }

    mutating func drag(
        from start: CGPoint, to end: CGPoint, steps: Int = 20, duration: TimeInterval? = nil, id: Int = 1
    ) {
        let stepInterval = duration.map { $0 / Double(steps) } ?? 0.01
        for index in 1...steps {
            let fraction = CGFloat(index) / CGFloat(steps)
            now += stepInterval
            send(
                id, .moved,
                start.x + (end.x - start.x) * fraction,
                start.y + (end.y - start.y) * fraction)
        }
    }

    mutating func reveal() {
        engine.revealRail(now: now)
    }

    mutating func clear() {
        log = []
    }
}

struct TouchPadEngineTests {
    // MARK: One finger

    @Test func tapIsOK() {
        var driver = Driver()
        driver.down(196, 200)
        driver.up(198, 201)
        #expect(driver.presses == [RemoteButton.select])
        #expect(driver.events.contains(.ripple(CGPoint(x: 198, y: 201))))
        #expect(driver.events.contains(.haptic(.medium)))
    }

    @Test(arguments: [
        CGPoint(x: 196, y: 60), CGPoint(x: 196, y: 410), CGPoint(x: 60, y: 236), CGPoint(x: 330, y: 236),
    ])
    func tapNearAFieldEdgeIsOK(point: CGPoint) {
        var driver = Driver()
        driver.down(point.x, point.y)
        driver.up(point.x, point.y)
        #expect(driver.presses == [RemoteButton.select])
    }

    @Test(arguments: [
        (CGPoint(x: 30, y: 0), RemoteButton.right),
        (CGPoint(x: -30, y: 0), .left),
        (CGPoint(x: 0, y: -30), .up),
        (CGPoint(x: 0, y: 30), .down),
    ])
    func singleSwipe(delta: CGPoint, expected: RemoteButton) {
        var driver = Driver()
        driver.down(196, 236)
        let end = CGPoint(x: 196 + delta.x, y: 236 + delta.y)
        driver.drag(from: CGPoint(x: 196, y: 236), to: end, steps: 6)
        driver.up(end.x, end.y)
        #expect(driver.presses == [expected])
        let swipes = driver.events.filter { $0 == TouchPadEvent.swiped }
        #expect(swipes.count == 1)
    }

    @Test func firstStepNeeds28Points() {
        var driver = Driver()
        driver.down(196, 236)
        driver.drag(from: CGPoint(x: 196, y: 236), to: CGPoint(x: 223, y: 236))
        #expect(driver.presses.isEmpty)
        driver.move(224, 236)
        #expect(driver.presses == [RemoteButton.right])
    }

    @Test(arguments: [
        (CGFloat(65), 0.09),
        (CGFloat(80), 0.09),
        (CGFloat(80), 0.14),
    ])
    func quickSingleFlickStaysOneStep(distance: CGFloat, duration: TimeInterval) {
        var driver = Driver()
        driver.down(120, 236)
        driver.drag(
            from: CGPoint(x: 120, y: 236),
            to: CGPoint(x: 120 + distance, y: 236),
            steps: 10,
            duration: duration)
        driver.up(120 + distance, 236)
        #expect(driver.presses == [RemoteButton.right])
    }

    @Test func fastDragTakesMoreStepsThanSlowDrag() {
        var slow = Driver()
        slow.down(60, 236)
        slow.drag(from: CGPoint(x: 60, y: 236), to: CGPoint(x: 220, y: 236), steps: 90, duration: 1.5)
        slow.up(220, 236)

        var fast = Driver()
        fast.down(60, 236)
        fast.drag(from: CGPoint(x: 60, y: 236), to: CGPoint(x: 220, y: 236), steps: 16, duration: 0.16)
        fast.up(220, 236)

        #expect(Set(slow.presses) == [.right])
        #expect(Set(fast.presses) == [.right])
        #expect(slow.presses.count == 2)
        #expect(fast.presses.count > slow.presses.count)
    }

    @Test func fastThenSlowInOneSwipe() {
        var driver = Driver()
        driver.down(40, 236)
        // Fast segment: 160pt in 0.16s covers several steps.
        driver.drag(from: CGPoint(x: 40, y: 236), to: CGPoint(x: 200, y: 236), steps: 16, duration: 0.16)
        let afterFast = driver.presses.count
        #expect(afterFast >= 4)

        // Slow segment without lifting: 120pt in 1.2s adds only a couple of fine steps.
        driver.drag(from: CGPoint(x: 200, y: 236), to: CGPoint(x: 320, y: 236), steps: 72, duration: 1.2)
        driver.up(320, 236)
        let slowAdded = driver.presses.count - afterFast
        #expect(slowAdded >= 1 && slowAdded <= 2)
    }

    @Test func longDragWalksSeveralSteps() {
        var driver = Driver()
        driver.down(60, 236)
        driver.drag(from: CGPoint(x: 60, y: 236), to: CGPoint(x: 300, y: 236), steps: 24, duration: 0.24)
        #expect(Set(driver.presses) == [.right])
        #expect(driver.presses.count >= 6)
    }

    @Test func perpendicularNeedsMoreThanAStep() {
        var driver = Driver()
        driver.down(120, 200)
        driver.drag(from: CGPoint(x: 120, y: 200), to: CGPoint(x: 150, y: 200), steps: 5, duration: 0.2)
        #expect(driver.presses == [RemoteButton.right])
        driver.drag(from: CGPoint(x: 150, y: 200), to: CGPoint(x: 155, y: 278), steps: 30, duration: 0.6)
        #expect(driver.presses == [RemoteButton.right])
        driver.drag(from: CGPoint(x: 155, y: 278), to: CGPoint(x: 155, y: 290), steps: 5, duration: 0.1)
        #expect(driver.presses == [RemoteButton.right, .down])
    }

    @Test func slowCreepDoesNotTriggerRepeat() {
        var driver = Driver()
        driver.down(80, 236)
        driver.drag(from: CGPoint(x: 80, y: 236), to: CGPoint(x: 112, y: 236), steps: 10, duration: 0.3)
        #expect(driver.presses == [RemoteButton.right])
        driver.clear()
        // Creep 25pt over 2.5s (10 pt/s): well past restDelay, below slow-step threshold.
        driver.drag(from: CGPoint(x: 112, y: 236), to: CGPoint(x: 137, y: 236), steps: 125, duration: 2.5)
        driver.up(137, 236)
        #expect(driver.presses.isEmpty)
    }

    @Test func swipeAndRestRepeatsThenRamps() {
        var driver = Driver()
        driver.down(120, 236)
        driver.drag(from: CGPoint(x: 120, y: 236), to: CGPoint(x: 150, y: 236), steps: 5)
        let stepTime = driver.now
        driver.clear()
        driver.wait(0.95)
        #expect(driver.presses.isEmpty)
        driver.wait(3)
        let times = driver.pressTimes
        #expect(Set(driver.presses) == [.right])
        #expect(abs(times[0] - (stepTime + TouchPadTuning.restDelay)) < 0.01)
        #expect(abs((times[1] - times[0]) - 1.0 / 6) < 0.01)
        let late = times.filter { $0 > times[0] + 1.6 }
        #expect(late.count >= 2)
        #expect(abs((late[1] - late[0]) - 1.0 / 12) < 0.01)
    }

    @Test func movingEndsTheRepeat() {
        var driver = Driver()
        driver.down(120, 236)
        driver.drag(from: CGPoint(x: 120, y: 236), to: CGPoint(x: 150, y: 236), steps: 5)
        driver.wait(1.3)
        let count = driver.presses.count
        #expect(count >= 2)
        driver.move(150, 250)
        driver.wait(0.5)
        #expect(driver.presses.count == count)
    }

    @Test func holdSendsOptionsOnceAndLiftIsSilent() {
        var driver = Driver()
        driver.down(196, 200)
        driver.wait(0.44)
        #expect(driver.presses.isEmpty)
        driver.wait(1)
        #expect(driver.presses == [RemoteButton.options])
        #expect(driver.events.contains(.press(.options, echo: true)))
        #expect(driver.events.contains(.haptic(.heavy)))
        driver.drag(from: CGPoint(x: 196, y: 200), to: CGPoint(x: 300, y: 300))
        driver.up(300, 300)
        #expect(driver.presses == [RemoteButton.options])
    }

    @Test func forcePressSendsOptionsAndSuppressesTheHold() {
        var driver = Driver()
        driver.down(196, 200, force: 0.9)
        #expect(driver.presses == [RemoteButton.options])
        #expect(driver.events.contains(.press(.options, echo: true)))
        driver.wait(1)
        driver.up(196, 200)
        #expect(driver.presses == [RemoteButton.options])
    }

    @Test func forceRisingMidTouchStillSuppressesTheHold() {
        var driver = Driver()
        driver.down(196, 200, force: 0.2)
        driver.now += 0.1
        driver.send(1, .moved, 197, 200, force: 0.8)
        driver.wait(1)
        driver.up(197, 200)
        #expect(driver.presses == [RemoteButton.options])
    }

    @Test func forceAfterAStepRepeatsDirectionAndStopsOnRelease() {
        var driver = Driver()
        driver.down(120, 236)
        driver.drag(from: CGPoint(x: 120, y: 236), to: CGPoint(x: 150, y: 236), steps: 5)
        #expect(driver.presses == [RemoteButton.right])
        driver.clear()
        // Firm press while resting repeats the direction immediately, without sending Options.
        driver.now += 0.05
        driver.send(1, .moved, 150, 236, force: 0.95)
        #expect(driver.presses == [RemoteButton.right])
        #expect(!driver.presses.contains(.options))
        driver.wait(0.4)
        let repeatedCount = driver.presses.count
        #expect(repeatedCount >= 3)
        // Easing off pressure stops the repeat.
        driver.now += 0.02
        driver.send(1, .moved, 150, 236, force: 0.2)
        driver.wait(0.5)
        #expect(driver.presses.count == repeatedCount)
        driver.up(150, 236)
    }

    @Test func lightForceIsAnOrdinaryTap() {
        var driver = Driver()
        driver.down(196, 200, force: 0.3)
        driver.up(196, 200)
        #expect(driver.presses == [RemoteButton.select])
    }

    // MARK: Media scan

    @Test func sidewaysRestScansWhileMediaIsActive() {
        var driver = Driver()
        driver.engine.mediaActive = true
        driver.down(120, 236)
        driver.drag(from: CGPoint(x: 120, y: 236), to: CGPoint(x: 150, y: 236), steps: 5)
        driver.clear()
        driver.wait(3.1)
        #expect(driver.presses == [RemoteButton.fastForward, .fastForward, .fastForward])
        #expect(driver.events.contains(.press(.fastForward, echo: true)))
        let times = driver.pressTimes
        #expect(abs((times[1] - times[0]) - 1.0) < 0.01)
    }

    @Test func leftRestRewinds() {
        var driver = Driver()
        driver.engine.mediaActive = true
        driver.down(250, 236)
        driver.drag(from: CGPoint(x: 250, y: 236), to: CGPoint(x: 220, y: 236), steps: 5)
        driver.clear()
        driver.wait(1.1)
        #expect(driver.presses == [RemoteButton.rewind])
    }

    @Test func sidewaysRestRepeatsArrowsWithoutMedia() {
        var driver = Driver()
        driver.down(120, 236)
        driver.drag(from: CGPoint(x: 120, y: 236), to: CGPoint(x: 150, y: 236), steps: 5)
        driver.clear()
        driver.wait(1.6)
        #expect(Set(driver.presses) == [.right])
        #expect(driver.presses.count > 3)
    }

    @Test func verticalRestAlwaysRepeatsArrows() {
        var driver = Driver()
        driver.engine.mediaActive = true
        driver.down(196, 200)
        driver.drag(from: CGPoint(x: 196, y: 200), to: CGPoint(x: 196, y: 230), steps: 5)
        driver.clear()
        driver.wait(1.6)
        #expect(Set(driver.presses) == [.down])
        #expect(driver.presses.count > 3)
    }

    // MARK: Two fingers

    @Test func twoFingerTapIsMute() {
        var driver = Driver()
        driver.down(150, 200, id: 1)
        driver.down(230, 200, id: 2)
        driver.up(150, 200, id: 1)
        driver.up(230, 200, id: 2)
        #expect(driver.presses == [RemoteButton.mute])
        #expect(driver.events.contains(.press(.mute, echo: true)))
        #expect(driver.events.contains(.haptic(.medium)))
    }

    @Test func twoFingerHoldSendsPlayPauseOnceAndLiftIsSilent() {
        var driver = Driver()
        driver.down(150, 200, id: 1)
        driver.down(230, 200, id: 2)
        driver.wait(0.44)
        #expect(driver.presses.isEmpty)
        driver.wait(0.5)
        #expect(driver.presses == [RemoteButton.playPause])
        #expect(driver.events.contains(.press(.playPause, echo: true)))
        #expect(driver.events.contains(.haptic(.heavy)))
        driver.move(150, 150, id: 1)
        driver.move(230, 150, id: 2)
        driver.up(150, 150, id: 1)
        driver.up(230, 150, id: 2)
        #expect(driver.presses == [RemoteButton.playPause])
    }

    @Test func twoFingerSmallDragSuppressesHoldAndTap() {
        var driver = Driver()
        driver.down(150, 200, id: 1)
        driver.down(230, 200, id: 2)
        driver.move(165, 200, id: 1)
        driver.move(245, 200, id: 2)
        driver.wait(0.6)
        driver.up(165, 200, id: 1)
        driver.up(245, 200, id: 2)
        #expect(driver.presses.isEmpty)
    }

    @Test func twoFingerSidewaysScansOncePerGesture() {
        var driver = Driver()
        driver.down(120, 200, id: 1)
        driver.down(180, 200, id: 2)
        for offset in stride(from: 5, through: 150, by: 5) {
            driver.move(120 + CGFloat(offset), 200, id: 1)
            driver.move(180 + CGFloat(offset), 200, id: 2)
        }
        driver.up(270, 200, id: 1)
        driver.up(330, 200, id: 2)
        #expect(driver.presses == [RemoteButton.fastForward])

        driver.clear()
        driver.down(200, 200, id: 3)
        driver.down(260, 200, id: 4)
        for offset in stride(from: 5, through: 60, by: 5) {
            driver.move(200 - CGFloat(offset), 200, id: 3)
            driver.move(260 - CGFloat(offset), 200, id: 4)
        }
        #expect(driver.presses == [RemoteButton.rewind])
    }

    @Test func twoFingerVerticalStepsVolumeBothWays() {
        var driver = Driver()
        driver.down(150, 300, id: 1)
        driver.down(230, 300, id: 2)
        for offset in stride(from: 2, through: 40, by: 2) {
            driver.move(150, 300 - CGFloat(offset), id: 1)
            driver.move(230, 300 - CGFloat(offset), id: 2)
        }
        #expect(driver.presses == [RemoteButton.volumeUp, .volumeUp])
        for offset in stride(from: 38, through: -20, by: -2) {
            driver.move(150, 300 - CGFloat(offset), id: 1)
            driver.move(230, 300 - CGFloat(offset), id: 2)
        }
        #expect(driver.presses == [RemoteButton.volumeUp, .volumeUp, .volumeDown, .volumeDown, .volumeDown])
        #expect(!driver.presses.contains(.rewind) && !driver.presses.contains(.fastForward))
    }

    @Test func lateSecondFingerIsIgnored() {
        var driver = Driver()
        driver.down(120, 236, id: 1)
        driver.drag(from: CGPoint(x: 120, y: 236), to: CGPoint(x: 150, y: 236), steps: 5)
        driver.down(250, 150, id: 2)
        driver.up(250, 150, id: 2)
        driver.up(150, 236, id: 1)
        #expect(driver.presses == [RemoteButton.right])
    }

    @Test func extraFingerAfterHoldIsIgnored() {
        var driver = Driver()
        driver.down(196, 200, id: 1)
        driver.wait(0.5)
        driver.down(250, 150, id: 2)
        driver.up(250, 150, id: 2)
        driver.up(196, 200, id: 1)
        #expect(driver.presses == [RemoteButton.options])
    }

    // MARK: Zones

    @Test func headerZonesTap() {
        var driver = Driver()
        driver.down(26, 26)
        driver.up(26, 26)
        driver.down(314, 26)
        driver.up(314, 26)
        #expect(driver.presses == [RemoteButton.headphonesMode, .power])
    }

    @Test func powerDeadSpaceDoesNothing() {
        var driver = Driver()
        #expect(driver.engine.layout.region(at: CGPoint(x: 282, y: 26)) == .deadSpace)
        driver.down(282, 26)
        driver.up(282, 26)
        #expect(driver.presses.isEmpty)
    }

    @Test func headerMiddleFallsThrough() {
        var driver = Driver()
        let point = CGPoint(x: 196, y: 26)
        #expect(driver.engine.layout.region(at: point) == .passThrough)
        #expect(!driver.engine.layout.claims(point))
        #expect(driver.engine.layout.claims(CGPoint(x: 196, y: 200)))
        driver.down(point.x, point.y)
        driver.drag(from: point, to: CGPoint(x: 260, y: 26))
        driver.up(260, 26)
        #expect(driver.presses.isEmpty)
    }

    @Test func swipeFromAZoneNavigates() {
        var driver = Driver()
        driver.down(26, 40)
        driver.drag(from: CGPoint(x: 26, y: 40), to: CGPoint(x: 26, y: 70), steps: 6)
        driver.up(26, 70)
        #expect(driver.presses == [RemoteButton.down])
    }

    @Test func fieldHasNoZones() {
        let layout = Driver().engine.layout
        #expect(layout.zones.allSatisfy { $0.frame.maxY <= layout.header.maxY })
        #expect(layout.region(at: CGPoint(x: 196, y: 396)) == .field)
        #expect(layout.region(at: CGPoint(x: 330, y: 236)) == .field)
    }

    @Test func backZoneTapsBackAndHoldsHome() {
        var driver = Driver(backZone: true)
        let back = driver.engine.layout.frame(for: .back)!
        #expect(back.maxX == 340)
        #expect(back.maxY == 420)
        #expect(back.minY >= driver.engine.layout.header.maxY)
        driver.down(back.midX, back.midY)
        driver.up(back.midX, back.midY)
        #expect(driver.presses == [RemoteButton.back])
        driver.clear()
        driver.down(back.midX, back.midY)
        driver.wait(0.5)
        driver.up(back.midX, back.midY)
        #expect(driver.presses == [RemoteButton.home])
        #expect(driver.events.contains(.haptic(.heavy)))
    }

    @Test func noBackZoneWhenTheHostHasABar() {
        let layout = TouchPadLayout(size: CGSize(width: 340, height: 420), isRightToLeft: false, showsBackZone: false)
        #expect(layout.frame(for: .back) == nil)
        #expect(Set(layout.zones.map(\.button)) == [.headphonesMode, .power])
    }

    // MARK: Rail

    @Test func railSlideSteps() {
        var driver = Driver()
        driver.down(26, 200)
        driver.drag(from: CGPoint(x: 26, y: 200), to: CGPoint(x: 26, y: 230), steps: 15)
        #expect(driver.presses == [RemoteButton.volumeDown, .volumeDown])
        #expect(driver.engine.railVisible)
        #expect(driver.engine.railOffset == CGFloat(30))
        driver.drag(from: CGPoint(x: 26, y: 230), to: CGPoint(x: 26, y: 185), steps: 15)
        #expect(driver.presses == [RemoteButton.volumeDown, .volumeDown, .volumeUp, .volumeUp, .volumeUp])
        driver.up(26, 185)
        #expect(driver.engine.railOffset == nil)
    }

    @Test(arguments: [
        (CGFloat(100), RemoteButton.volumeUp),
        (236, .mute),
        (400, .volumeDown),
    ])
    func visibleRailThirdsTap(y: CGFloat, expected: RemoteButton) {
        var driver = Driver()
        driver.reveal()
        driver.down(26, y)
        driver.up(26, y)
        #expect(driver.presses == [expected])
    }

    @Test func railHoldRepeats() {
        var driver = Driver()
        driver.reveal()
        driver.down(26, 100)
        driver.wait(0.34)
        #expect(driver.presses.isEmpty)
        driver.wait(0.52)
        #expect(driver.presses == Array(repeating: .volumeUp, count: 5))
        driver.up(26, 100)
        #expect(driver.presses.count == 5)
    }

    @Test func timedMutePickCommits() {
        var driver = Driver()
        driver.reveal()
        driver.down(26, 210)
        driver.wait(0.4)
        #expect(driver.events.contains(.timedMuteShown))
        #expect(driver.engine.timedMuteMenu == TouchPadTimedMuteMenu.dragging(highlighted: nil))
        driver.move(120, 156)
        #expect(driver.engine.timedMuteMenu == TouchPadTimedMuteMenu.dragging(highlighted: 0))
        driver.move(120, 214)
        #expect(driver.engine.timedMuteMenu == TouchPadTimedMuteMenu.dragging(highlighted: 1))
        driver.up(120, 214)
        #expect(driver.events.last == .timedMuteCommitted(60))
        #expect(driver.engine.timedMuteMenu == TouchPadTimedMuteMenu.hidden)
        #expect(!driver.presses.contains(.mute))
    }

    @Test func timedMuteReleaseOnRailWaitsForATapThenTimesOut() {
        var driver = Driver()
        driver.reveal()
        driver.down(26, 210)
        driver.wait(0.4)
        driver.up(26, 212)
        #expect(driver.engine.timedMuteMenu == TouchPadTimedMuteMenu.awaitingTap)
        driver.wait(4.9)
        #expect(driver.engine.timedMuteMenu == TouchPadTimedMuteMenu.awaitingTap)
        driver.wait(0.2)
        #expect(driver.engine.timedMuteMenu == TouchPadTimedMuteMenu.hidden)
        #expect(driver.events.last == .timedMuteHidden)
    }

    @Test func tapWhileWaitingDismissesWithoutPressing() {
        var driver = Driver()
        driver.reveal()
        driver.down(26, 210)
        driver.wait(0.4)
        driver.up(26, 212)
        driver.down(196, 200)
        driver.up(196, 200)
        #expect(driver.engine.timedMuteMenu == TouchPadTimedMuteMenu.hidden)
        #expect(driver.presses.isEmpty)
    }

    @Test func timedMuteReleaseElsewhereCancels() {
        var driver = Driver()
        driver.reveal()
        driver.down(26, 210)
        driver.wait(0.4)
        driver.move(30, -40)
        driver.up(30, -40)
        #expect(driver.events.last == .timedMuteHidden)
        #expect(!driver.events.contains { if case .timedMuteCommitted = $0 { true } else { false } })
    }

    @Test func cancelledTouchHidesTheChips() {
        var driver = Driver()
        driver.reveal()
        driver.down(26, 210)
        driver.wait(0.4)
        driver.move(120, 210)
        driver.send(1, .cancelled, 120, 210)
        #expect(driver.engine.timedMuteMenu == TouchPadTimedMuteMenu.hidden)
        #expect(!driver.events.contains { if case .timedMuteCommitted = $0 { true } else { false } })
    }

    // MARK: Rail visibility

    @Test func tapOnAHiddenRailOnlyRevealsIt() {
        var driver = Driver()
        #expect(!driver.engine.railVisible)
        driver.down(26, 236)
        driver.up(26, 236)
        #expect(driver.presses.isEmpty)
        #expect(driver.engine.railVisible)
        driver.down(26, 236)
        driver.up(26, 236)
        #expect(driver.presses == [RemoteButton.mute])
    }

    @Test func holdOnAHiddenRailRevealsItAndSendsNothing() {
        var driver = Driver()
        driver.down(26, 100)
        driver.wait(0.3)
        #expect(!driver.engine.railVisible)
        driver.wait(1.5)
        #expect(driver.engine.railVisible)
        driver.up(26, 100)
        #expect(driver.presses.isEmpty)
        #expect(driver.engine.timedMuteMenu == TouchPadTimedMuteMenu.hidden)
    }

    @Test func railHidesTwoSecondsAfterTheLastTouch() {
        var driver = Driver()
        driver.down(26, 236)
        driver.up(26, 236)
        driver.wait(1.9)
        #expect(driver.engine.railVisible)
        driver.wait(0.2)
        #expect(!driver.engine.railVisible)
        driver.down(26, 236)
        driver.up(26, 236)
        #expect(driver.presses.isEmpty)
    }

    @Test func railStaysUpWhileAFingerIsOnIt() {
        var driver = Driver()
        driver.reveal()
        driver.down(26, 300)
        driver.drag(from: CGPoint(x: 26, y: 300), to: CGPoint(x: 26, y: 280), steps: 5)
        driver.wait(3)
        #expect(driver.engine.railVisible)
        driver.up(26, 280)
        driver.wait(2.1)
        #expect(!driver.engine.railVisible)
    }

    @Test func outsideVolumeRevealsTheRail() {
        var driver = Driver()
        driver.reveal()
        #expect(driver.engine.railVisible)
        driver.wait(2.1)
        #expect(!driver.engine.railVisible)
    }

    @Test func twoFingerVolumeRevealsTheRail() {
        var driver = Driver()
        driver.down(150, 300, id: 1)
        driver.down(230, 300, id: 2)
        for offset in stride(from: 2, through: 20, by: 2) {
            driver.move(150, 300 - CGFloat(offset), id: 1)
            driver.move(230, 300 - CGFloat(offset), id: 2)
        }
        #expect(driver.presses == [RemoteButton.volumeUp])
        #expect(driver.engine.railVisible)
    }

    @Test func sidewaysFromTheRailIsASwipe() {
        var driver = Driver()
        driver.down(26, 236)
        driver.drag(from: CGPoint(x: 26, y: 236), to: CGPoint(x: 56, y: 238), steps: 10)
        driver.up(56, 238)
        #expect(driver.presses == [RemoteButton.right])
        #expect(!driver.engine.railVisible)
    }

    @Test func twoFingerTapStartingOnTheRailIsMute() {
        var driver = Driver()
        driver.down(30, 236, id: 1)
        driver.down(110, 236, id: 2)
        driver.up(30, 236, id: 1)
        driver.up(110, 236, id: 2)
        #expect(driver.presses == [RemoteButton.mute])
    }

    // MARK: Layout

    @Test func railStaysLeftInBothDirections() {
        let ltr = TouchPadLayout(size: CGSize(width: 340, height: 420), isRightToLeft: false, showsBackZone: true)
        #expect(ltr.rail == CGRect(x: 0, y: 52, width: 52, height: 368))
        #expect(ltr.region(at: CGPoint(x: 10, y: 200)) == .rail)
        #expect(ltr.timedMuteAnchor.x > ltr.rail.maxX)

        let rtl = TouchPadLayout(size: CGSize(width: 340, height: 420), isRightToLeft: true, showsBackZone: true)
        let rtlBack = rtl.frame(for: .back)!
        #expect(rtl.rail == CGRect(x: 0, y: 52, width: 52, height: 368 - rtlBack.height))
        #expect(rtl.region(at: CGPoint(x: 10, y: 200)) == .rail)
        #expect(rtl.region(at: CGPoint(x: rtlBack.midX, y: rtlBack.midY)) == .zone(.back))
        #expect(rtl.timedMuteAnchor.x > rtl.rail.maxX)
    }

    @Test func headerAndBackMirrorRightToLeft() {
        let ltr = TouchPadLayout(size: CGSize(width: 340, height: 420), isRightToLeft: false, showsBackZone: true)
        let rtl = TouchPadLayout(size: CGSize(width: 340, height: 420), isRightToLeft: true, showsBackZone: true)
        let ltrHeadphones = ltr.frame(for: .headphonesMode)!
        let ltrBack = ltr.frame(for: .back)!
        let ltrPower = ltr.frame(for: .power)!
        let rtlHeadphones = rtl.frame(for: .headphonesMode)!
        let rtlBack = rtl.frame(for: .back)!
        let rtlPower = rtl.frame(for: .power)!
        #expect(ltrHeadphones.minX == 0)
        #expect(ltrPower.maxX == 340)
        #expect(ltrBack.maxX == 340 && ltrBack.maxY == 420)
        #expect(rtlHeadphones.maxX == 340)
        #expect(rtlBack.minX == 0 && rtlBack.maxY == 420)
        #expect(rtlPower.minX == 0)
        #expect(rtl.region(at: CGPoint(x: 58, y: 26)) == .deadSpace)
        #expect(rtl.rail.maxY <= rtlBack.minY)
    }

    @Test func compactHeightKeepsTheSameZones() {
        let layout = TouchPadLayout(size: CGSize(width: 560, height: 190), isRightToLeft: false, showsBackZone: false)
        #expect(Set(layout.zones.map(\.button)) == [.headphonesMode, .power])
        for zone in layout.zones {
            #expect(zone.frame.width >= 44 && zone.frame.height >= 44)
        }
    }

    @Test func titleSitsBetweenTheHeaderZones() {
        let layout = TouchPadLayout(size: CGSize(width: 340, height: 420), isRightToLeft: false, showsBackZone: true)
        let title = layout.titleFrame
        #expect(title.minX >= layout.frame(for: .headphonesMode)!.maxX)
        #expect(title.maxX <= layout.headerDeadSpace[0].minX)
        #expect(abs(title.midX - layout.header.midX) < 0.5)
    }

    @Test func headerlessLayoutHasNoHeaderZones() {
        let layout = TouchPadLayout(
            size: CGSize(width: 344, height: 300), isRightToLeft: false, showsBackZone: false,
            showsHeadphonesZone: false, showsHeader: false)
        #expect(layout.header == .zero)
        #expect(layout.zones.isEmpty)
        #expect(layout.titleFrame == .zero)
        #expect(layout.field == CGRect(x: 0, y: 0, width: 344, height: 300))
        #expect(layout.rail == CGRect(x: 0, y: 0, width: 52, height: 300))
    }

    // MARK: Media state

    @Test func playAndPauseOnlyPressTheToggleWhenTheTVNeedsIt() {
        func playback(_ state: String) -> TVPlayback {
            TVPlayback(mediaPlayerState: TouchPadEngine.mediaPlayerState(Data("<player state=\"\(state)\" error=\"false\">".utf8)))
        }
        for state in ["play", "buffer"] {
            #expect(!playback(state).needsPlayKey(toPlay: true))
            #expect(playback(state).needsPlayKey(toPlay: false))
        }
        #expect(playback("pause").needsPlayKey(toPlay: true))
        #expect(!playback("pause").needsPlayKey(toPlay: false))
        #expect(!playback("close").needsPlayKey(toPlay: true))
        #expect(playback("close").needsPlayKey(toPlay: false))
    }

    @Test func mediaPlayerStateParsing() {
        func active(_ xml: String) -> Bool {
            TouchPadEngine.mediaPlayerIsActive(Data(xml.utf8))
        }
        #expect(active(#"<?xml version="1.0"?><player error="false" state="play"><plugin id="12" name="Netflix"/></player>"#))
        #expect(active(#"<player error="false" state="pause"></player>"#))
        #expect(active(#"<player state="buffer" error="false"/>"#))
        #expect(!active(#"<player error="false" state="close"/>"#))
        #expect(!active(#"<player error="false" state="stop"/>"#))
        #expect(!active(#"<player error="false" state="none"/>"#))
        #expect(!active("not xml"))
    }
}
