import XCTest

/// Drives the touch pad on a phone with the test devices loaded. Touches that
/// start on the pad must not page; touches on the device name must.
final class TouchPadUITests: XCTestCase {
    private let firstDevice = "Living Room"
    private let secondDevice = "Bedroom"

    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    private func launch(_ extra: [String] = [], coachShown: Bool = true) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += [
            "-DataTesting", "-DataLoadTestingData",
            "-touchPadEnabled", "YES",
            "-touchPadCoachShown", coachShown ? "YES" : "NO",
        ] + extra
        app.launch()
        return app
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    private func visibleTitle(_ app: XCUIApplication) -> String? {
        let window = app.windows.firstMatch.frame
        for name in [firstDevice, secondDevice] {
            let matches = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", name))
            for index in 0..<matches.count {
                let element = matches.element(boundBy: index)
                if element.exists, window.contains(CGPoint(x: element.frame.midX, y: element.frame.midY)) {
                    return name
                }
            }
        }
        return nil
    }

    @MainActor
    private func titleElement(_ app: XCUIApplication, _ name: String) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", name)).firstMatch
    }

    /// Waits until the element can be tapped and has stopped moving. Taps that land
    /// while the remote is still laying out after launch are lost.
    @MainActor
    private func settle(_ element: XCUIElement, timeout: TimeInterval = 15) {
        let deadline = Date().addingTimeInterval(timeout)
        var last = CGRect.null
        var stableSince = Date()
        while Date() < deadline {
            let frame = element.exists && element.isHittable ? element.frame : .null
            if frame.isNull || frame != last {
                last = frame
                stableSince = Date()
            } else if Date().timeIntervalSince(stableSince) >= 1 {
                return
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        XCTFail("\(element) did not settle")
    }

    @MainActor
    private func waitForTitle(_ app: XCUIApplication, _ name: String, timeout: TimeInterval = 8) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while visibleTitle(app) != name {
            guard Date() < deadline else { return false }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        return true
    }

    @MainActor
    private func drag(_ app: XCUIApplication, from: CGPoint, to: CGPoint) {
        let origin = app.windows.firstMatch.coordinate(withNormalizedOffset: .zero)
        let start = origin.withOffset(CGVector(dx: from.x, dy: from.y))
        let end = origin.withOffset(CGVector(dx: to.x, dy: to.y))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .fast, thenHoldForDuration: 0)
    }

    @MainActor
    func testPadBlocksPagingAndHeaderStillPages() throws {
        let app = launch()
        let title = titleElement(app, firstDevice)
        XCTAssertTrue(title.waitForExistence(timeout: 15))
        settle(app.descendants(matching: .any)["DeviceSwitcherMenu"].firstMatch)
        attach(app, "Portrait")
        XCTAssertEqual(visibleTitle(app), firstDevice)

        let window = app.windows.firstMatch.frame
        let nameFrame = title.frame
        let fieldY = nameFrame.maxY + 170
        drag(app, from: CGPoint(x: window.width * 0.8, y: fieldY), to: CGPoint(x: window.width * 0.15, y: fieldY))
        sleep(1)
        drag(app, from: CGPoint(x: window.width * 0.2, y: fieldY), to: CGPoint(x: window.width * 0.85, y: fieldY))
        sleep(1)
        drag(app, from: CGPoint(x: window.midX, y: fieldY - 60), to: CGPoint(x: window.midX, y: fieldY + 240))
        sleep(1)
        attach(app, "AfterPadSwipes")
        XCTAssertEqual(visibleTitle(app), firstDevice, "a swipe on the pad paged or dismissed")
        XCTAssertTrue(app.buttons["AllDevicesButton"].exists, "a swipe on the pad dismissed the pager")

        drag(
            app,
            from: CGPoint(x: nameFrame.midX + 20, y: nameFrame.midY),
            to: CGPoint(x: nameFrame.midX - 220, y: nameFrame.midY))
        XCTAssertTrue(waitForTitle(app, secondDevice), "a swipe on the device name did not page")
        attach(app, "AfterHeaderSwipe")
    }

    @MainActor
    func testBarSwipePagesAndTapOpensGrid() throws {
        let app = launch()
        XCTAssertTrue(titleElement(app, firstDevice).waitForExistence(timeout: 15))
        let dots = app.buttons["AllDevicesButton"]
        settle(dots)
        let frame = dots.frame
        drag(app, from: CGPoint(x: frame.maxX - 8, y: frame.midY), to: CGPoint(x: frame.minX - 60, y: frame.midY))
        XCTAssertTrue(waitForTitle(app, secondDevice), "a swipe across the dots did not page")
        settle(dots)
        attach(app, "AfterBarSwipe")

        drag(app, from: CGPoint(x: frame.minX + 8, y: frame.midY), to: CGPoint(x: frame.maxX + 60, y: frame.midY))
        XCTAssertTrue(waitForTitle(app, firstDevice), "a swipe back across the dots did not page")
    }

    @MainActor
    func testBarLongPressOffersSettings() throws {
        let app = launch()
        let dots = app.buttons["AllDevicesButton"]
        settle(dots)
        dots.press(forDuration: 1.2)
        let settings = app.buttons["Settings"].firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 5), "holding the device list button did not open its menu")
        XCTAssertFalse(app.buttons["SettingsButton"].exists, "the hold opened the device list")
        attach(app, "BarContextMenu")
        // The menu ignores taps until it has finished opening.
        settle(settings)
        settings.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5), "the menu did not open Settings")
        attach(app, "SettingsFromBar")
    }

    @MainActor
    func testDeviceMenuSwitches() throws {
        let app = launch()
        XCTAssertTrue(titleElement(app, firstDevice).waitForExistence(timeout: 15))
        let menu = app.descendants(matching: .any)["DeviceSwitcherMenu"].firstMatch
        settle(menu)
        menu.tap()
        let item = app.buttons[secondDevice].firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 5), "the device menu did not open")
        settle(item)
        attach(app, "DeviceMenu")
        item.tap()
        XCTAssertTrue(waitForTitle(app, secondDevice), "picking a device from the menu did not switch")
    }

    @MainActor
    func testAppsRowDoesNotPage() throws {
        let app = launch()
        XCTAssertTrue(titleElement(app, firstDevice).waitForExistence(timeout: 15))
        let dots = app.buttons["AllDevicesButton"]
        settle(dots)
        let window = app.windows.firstMatch.frame
        // The apps row sits just above the bar.
        let rowY = dots.frame.minY - 90
        drag(app, from: CGPoint(x: window.width * 0.85, y: rowY), to: CGPoint(x: window.width * 0.1, y: rowY))
        sleep(1)
        attach(app, "AfterAppsSwipe")
        XCTAssertEqual(visibleTitle(app), firstDevice, "a swipe on the apps row paged")
    }

    @MainActor
    func testHeadphonesButtonInBar() throws {
        let app = launch()
        XCTAssertTrue(titleElement(app, firstDevice).waitForExistence(timeout: 15))
        // The toolbar wraps the button in another element with the same identifier.
        let headphones = app.buttons["TouchPadHeadphonesButton"]
        settle(headphones)
        XCTAssertGreaterThanOrEqual(headphones.frame.width, 44)
        XCTAssertGreaterThanOrEqual(headphones.frame.height, 44)
        headphones.tap()
        attach(app, "HeadphonesButton")
    }

    @MainActor
    func testCoachAndLandscape() throws {
        let coach = launch(coachShown: false)
        XCTAssertTrue(titleElement(coach, firstDevice).waitForExistence(timeout: 15))
        sleep(2)
        attach(coach, "Coach")
        coach.terminate()

        let landscape = launch(["-ForceLandscapeLeft"])
        XCTAssertTrue(titleElement(landscape, firstDevice).waitForExistence(timeout: 15))
        sleep(3)
        attach(landscape, "Landscape")
        landscape.terminate()

        let settings = launch(["-OpenSettings"])
        sleep(4)
        attach(settings, "Settings")
    }
}
