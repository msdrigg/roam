import XCTest

final class RoamWatchUITestsScreenshotTests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testCaptureScreenshots() async throws {
        let env = ProcessInfo.processInfo.environment
        let locale = env["SCREENSHOT_LOCALE"]
            ?? env["TEST_RUNNER_SCREENSHOT_LOCALE"]
            ?? "en-US"
        print("Capturing screenshots for locale \(locale)")
        try await captureScreenshots(locale: Locale(identifier: locale))
    }

    @MainActor
    func captureScreenshots(locale: Locale) async throws {
        print("Capturing screenshot's for \(locale.identifier)")
        let app = XCUIApplication()
        // -AppleLocale expects NSLocale's underscore form (fr_CA, not fr-CA).
        app.launchArguments += ["-AppleLanguages", "(\(locale.identifier))"]
        app.launchArguments += ["-AppleLocale", locale.identifier.replacingOccurrences(of: "-", with: "_")]
        app.launchArguments += ["-DataTesting"]

        app.launch()
        try await Task.sleep(nanoseconds: 2_000_000_000)
        attach(app, "\(locale.identifier)/9/ScreenScanning")
        app.terminate()

        app.launchArguments += ["-DataLoadTestingData", "-ScreenshotTesting"]
        app.launch()
        try await Task.sleep(nanoseconds: 4_000_000_000)
        attach(app, "\(locale.identifier)/1/Primary")

        // The vertical page transition settles in well under a second.
        app.otherElements["MainTabView"].waitForClickable().swipeUp()
        try await Task.sleep(nanoseconds: 1_500_000_000)
        attach(app, "\(locale.identifier)/2/Controls")

        app.otherElements["MainTabView"].waitForClickable().swipeUp()
        try await Task.sleep(nanoseconds: 2_000_000_000)
        attach(app, "\(locale.identifier)/3/Apps")

        let devicePickerButton = app.buttons["DevicePicker"].firstMatch
        if devicePickerButton.waitForExistence(timeout: 5) {
            devicePickerButton.tap()
            try await Task.sleep(nanoseconds: 5_000_000_000)
            attach(app, "\(locale.identifier)/4/DevicePicker")
        }

        app.terminate()
    }

    private func attach(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.lifetime = .keepAlways
        attachment.name = name
        add(attachment)
    }
}

extension XCUIElement {
    func waitForClickable(timeout: TimeInterval = 10) -> XCUIElement {
        let predicate = NSPredicate(format: "exists == true")
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: self)

        let result = XCTWaiter().wait(for: [expectation], timeout: timeout)

        if result != .completed {
            XCTFail("Button was not clickable within the timeout")
        }

        return self
    }
}
