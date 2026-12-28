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
        sleep(2)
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
        sleep(2)
        attach(app, "AfterHeaderSwipe")
        XCTAssertEqual(visibleTitle(app), secondDevice, "a swipe on the device name did not page")
    }

    @MainActor
    func testBarSwipePagesAndTapOpensGrid() throws {
        let app = launch()
        XCTAssertTrue(titleElement(app, firstDevice).waitForExistence(timeout: 15))
        let dots = app.buttons["AllDevicesButton"]
        XCTAssertTrue(dots.waitForExistence(timeout: 5))
        let frame = dots.frame
        drag(app, from: CGPoint(x: frame.maxX - 8, y: frame.midY), to: CGPoint(x: frame.minX - 60, y: frame.midY))
        sleep(2)
        attach(app, "AfterBarSwipe")
        XCTAssertEqual(visibleTitle(app), secondDevice, "a swipe across the dots did not page")
        XCTAssertTrue(dots.exists, "the swipe also opened the device grid")

        drag(app, from: CGPoint(x: frame.minX + 8, y: frame.midY), to: CGPoint(x: frame.maxX + 60, y: frame.midY))
        sleep(2)
        XCTAssertEqual(visibleTitle(app), firstDevice, "a swipe back across the dots did not page")
    }

    @MainActor
    func testBarLongPressOffersSettings() throws {
        let app = launch()
        let dots = app.buttons["AllDevicesButton"]
        XCTAssertTrue(dots.waitForExistence(timeout: 15))
        sleep(1)
        dots.press(forDuration: 1.2)
        let settings = app.buttons["Settings"].firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 5), "holding the device list button did not open its menu")
        XCTAssertFalse(app.buttons["SettingsButton"].exists, "the hold opened the device list")
        attach(app, "BarContextMenu")
        // The menu ignores taps until it has finished opening.
        sleep(1)
        settings.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5), "the menu did not open Settings")
        attach(app, "SettingsFromBar")
    }

    @MainActor
    func testDeviceMenuSwitches() throws {
        let app = launch()
        XCTAssertTrue(titleElement(app, firstDevice).waitForExistence(timeout: 15))
        let menu = app.descendants(matching: .any)["DeviceSwitcherMenu"].firstMatch
        XCTAssertTrue(menu.waitForExistence(timeout: 5))
        menu.tap()
        let item = app.buttons[secondDevice].firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 5))
        attach(app, "DeviceMenu")
        item.tap()
        sleep(2)
        XCTAssertEqual(visibleTitle(app), secondDevice, "picking a device from the menu did not switch")
    }

    @MainActor
    func testAppsRowDoesNotPage() throws {
        let app = launch()
        XCTAssertTrue(titleElement(app, firstDevice).waitForExistence(timeout: 15))
        let dots = app.buttons["AllDevicesButton"]
        XCTAssertTrue(dots.waitForExistence(timeout: 5))
        sleep(2)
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
        let headphones = app.descendants(matching: .any)["TouchPadHeadphonesButton"]
        XCTAssertTrue(headphones.waitForExistence(timeout: 5))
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
