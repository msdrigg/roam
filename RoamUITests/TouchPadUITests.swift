import XCTest

/// Drives the touch pad on a phone with the test devices loaded. Touches that
/// start on the pad must not page; touches on the device name must.
final class TouchPadUITests: XCTestCase {
    private let firstDevice = "Living Room TV"
    private let secondDevice = "Mom's TV"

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
    func testBackButtonInBar() throws {
        let app = launch()
        XCTAssertTrue(titleElement(app, firstDevice).waitForExistence(timeout: 15))
        let back = app.descendants(matching: .any)["TouchPadBackButton"]
        XCTAssertTrue(back.waitForExistence(timeout: 5))
        XCTAssertGreaterThanOrEqual(back.frame.width, 44)
        XCTAssertGreaterThanOrEqual(back.frame.height, 44)
        back.tap()
        back.press(forDuration: 0.8)
        attach(app, "BackButton")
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
