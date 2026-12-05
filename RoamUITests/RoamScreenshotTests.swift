import XCTest

final class RoamUITestsScreenshotTests: XCTestCase {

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

#if os(iOS)
    /// Captures the tip jar for the App Store Connect in-app purchase review
    /// screenshot. Apple requires one per IAP showing where the purchase
    /// happens; all four tiers live on this single screen, so one capture
    /// serves all of them.
    ///
    /// Kept separate from `testCaptureScreenshots` because this one is not
    /// locale-fanned - review screenshots are English-only - and because the
    /// marketing set is uploaded to a different endpoint.
    ///
    /// Requires the scheme's StoreKit configuration (Roam/TipJar.storekit) so
    /// `Product.products(for:)` resolves; without it the tiers render as
    /// redacted placeholders and the screenshot is useless for review.
    @MainActor
    func testCaptureIAPReviewScreenshot() async throws {
        let app = XCUIApplication()
        appendLocaleArgs(app, locale: Locale(identifier: "en-US"))
        app.launchArguments += [
            "-DataTesting", "-DataLoadTestingData", "-ScreenshotTesting",
            "-OpenTipJar",
        ]
        app.launch()

        // Settings push + sheet presentation + StoreKit product load. The
        // product fetch is the long pole; a shorter wait captures the
        // placeholder prices.
        try await Task.sleep(nanoseconds: 6_000_000_000)

        // Fail loudly rather than uploading a screenshot of the wrong screen -
        // a silently-wrong review asset costs a rejection cycle.
        let restoreButton = app.buttons["Restore Purchases"]
        XCTAssertTrue(
            restoreButton.waitForExistence(timeout: 15),
            "Tip jar sheet did not appear - the -OpenTipJar launch arg may have regressed"
        )

        // The sheet appearing is not enough. If StoreKit hasn't resolved the
        // products the tiers render redacted placeholders instead of prices,
        // which looks fine at a glance but is useless to a reviewer. Require a
        // real price before capturing.
        let firstPrice = app.buttons["$3.00"]
        XCTAssertTrue(
            firstPrice.waitForExistence(timeout: 20),
            "Tip tiers show placeholder prices - the scheme's StoreKit configuration "
                + "(Roam/TipJar.storekit) is not being applied to this test run"
        )

        addScreenshot(app.screenshot(), name: "iap-review/TipJar")
        app.terminate()
    }
#endif

    // MARK: - Common helpers

    /// `-AppleLanguages` needs the BCP-47 form in parens (`(fr-CA)`);
    /// `-AppleLocale` expects NSLocale's underscore form (`fr_CA`).
    private func appendLocaleArgs(_ app: XCUIApplication, locale: Locale) {
        app.launchArguments += ["-AppleLanguages", "(\(locale.identifier))"]
        app.launchArguments += [
            "-AppleLocale",
            locale.identifier.replacingOccurrences(of: "-", with: "_"),
        ]
    }

#if os(iOS)
    @MainActor
    func captureScreenshots(locale: Locale) async throws {
        print("Capturing screenshot's for \(locale.identifier)")
        XCUIDevice.shared.appearance = .dark
        XCUIDevice.shared.orientation = .portrait

        if UIDevice.current.userInterfaceIdiom == .pad {
            try await captureIPadScreenshots(locale: locale)
        } else {
            try await captureIPhoneScreenshots(locale: locale)
        }
    }

    // MARK: - iPhone

    private static let demoArgs = ["-DataTesting", "-DataLoadTestingData", "-ScreenshotTesting"]
    private static let dPadArgs = ["-touchPadEnabled", "NO"]
    private static let touchPadArgs = ["-touchPadEnabled", "YES", "-touchPadCoachShown", "YES"]
    private static let voiceArgs = ["-VoiceCommandPreview", "listening"]
    private static let headphonesArgs = ["-HeadphonesModePreview", "YES"]

    /// Relaunches the app with `args`, waits `settle` seconds and attaches a
    /// screenshot named `<locale>/<order>/<name>`.
    @MainActor
    private func capture(
        _ order: Int, _ name: String, locale: Locale, args: [String], settle: Double,
        fullScreen: Bool = false
    ) async throws {
        let app = XCUIApplication()
        appendLocaleArgs(app, locale: locale)
        app.launchArguments += args
        app.launch()
        try await Task.sleep(nanoseconds: UInt64(settle * 1_000_000_000))
        let shot = fullScreen ? XCUIScreen.main.screenshot() : app.screenshot()
        addScreenshot(shot, name: "\(locale.identifier)/\(order)/\(name)")
        app.terminate()
    }

    @MainActor
    private func captureIPhoneScreenshots(locale: Locale) async throws {
        // On a cold launch the data load, the auto-push into the detail pager
        // and the per-page device load take about 5s. A shorter wait renders
        // the remote disabled (grey) with no device header.
        let primaryApp = XCUIApplication()
        appendLocaleArgs(primaryApp, locale: locale)
        primaryApp.launchArguments += Self.demoArgs + Self.dPadArgs
        primaryApp.launch()
        try await Task.sleep(nanoseconds: 7_000_000_000)
        addScreenshot(primaryApp.screenshot(), name: "\(locale.identifier)/1/Primary")

        // The control reads a zero-distance drag, which an XCUI tap can end
        // before SwiftUI sees it, so retry until the pager is gone.
        let allDevicesButton = primaryApp.buttons["AllDevicesButton"]
        var attempts = 0
        while attempts < 4, allDevicesButton.waitForExistence(timeout: 3), allDevicesButton.isHittable {
            attempts += 1
            allDevicesButton.press(forDuration: 0.2)
            try await Task.sleep(nanoseconds: 1_500_000_000)
        }
        if allDevicesButton.exists && allDevicesButton.isHittable {
            print("AllDevicesButton did not open the device list - skipping Home capture")
        } else {
            try await Task.sleep(nanoseconds: 1_500_000_000)
            addScreenshot(primaryApp.screenshot(), name: "\(locale.identifier)/6/Home")
        }
        primaryApp.terminate()

        try await capture(2, "TouchPad", locale: locale, args: Self.demoArgs + Self.touchPadArgs, settle: 7)
        try await capture(
            3, "VoiceSearch", locale: locale, args: Self.demoArgs + Self.touchPadArgs + Self.voiceArgs, settle: 8)
        try await capture(
            4, "Headphones", locale: locale, args: Self.demoArgs + Self.dPadArgs + Self.headphonesArgs, settle: 7)
        // The launch arg is more reliable than tapping the keyboard button
        // under non-en locales. `app.screenshot()` leaves out the system
        // keyboard's window, so this one captures the whole screen.
        try await capture(
            5, "KeyboardOpen", locale: locale, args: Self.demoArgs + Self.dPadArgs + ["-OpenKeyboard"], settle: 5,
            fullScreen: true)
        try await capture(
            7, "Settings", locale: locale, args: Self.demoArgs + Self.dPadArgs + ["-OpenSettings"], settle: 3)

        // XCUIDevice.shared.orientation is a no-op on these sims, so the app
        // rotates itself. XCUIScreen returns the portrait framebuffer and
        // sync-metadata.py rotates the PNG afterwards.
        try await capture(
            8, "LandscapePrimary", locale: locale, args: Self.demoArgs + Self.dPadArgs + ["-ForceLandscapeLeft"],
            settle: 5, fullScreen: true)
        try await capture(9, "ScreenScanning", locale: locale, args: ["-DataTesting"], settle: 1.5)
    }

    // MARK: - iPad

    @MainActor
    private func captureIPadScreenshots(locale: Locale) async throws {
        try await capture(1, "Primary", locale: locale, args: Self.demoArgs + Self.dPadArgs, settle: 4)
        try await capture(2, "TouchPad", locale: locale, args: Self.demoArgs + Self.touchPadArgs, settle: 4)
        try await capture(
            3, "VoiceSearch", locale: locale, args: Self.demoArgs + Self.touchPadArgs + Self.voiceArgs, settle: 6)
        try await capture(
            4, "Headphones", locale: locale, args: Self.demoArgs + Self.dPadArgs + Self.headphonesArgs, settle: 4)
        try await capture(
            5, "KeyboardOpen", locale: locale, args: Self.demoArgs + Self.dPadArgs + ["-OpenKeyboard"], settle: 5,
            fullScreen: true)
        try await capture(
            7, "Settings", locale: locale, args: Self.demoArgs + Self.dPadArgs + ["-OpenSettings"], settle: 3)
        // 8 LandscapePrimary is captured by sync-metadata.py, which rotates
        // the sim through Simulator's menu. An iPad app that is not
        // UIRequiresFullScreen cannot force its own orientation.
        try await capture(9, "ScreenScanning", locale: locale, args: ["-DataTesting"], settle: 1.5)
    }

#elseif os(visionOS)
    @MainActor
    func captureScreenshots(locale: Locale) async throws {
        // visionOS captures are driven via `simctl io screenshot` from the
        // Python orchestrator (XCTest's screenshot APIs return 1x1
        // placeholders on the visionOS sim). This test is a no-op kept so
        // the test bundle still has a target on visionOS.
        print("Skipping XCTest captures for visionOS \(locale.identifier) - handled by simctl")
    }

#elseif os(macOS)
    @MainActor
    func captureScreenshots(locale: Locale) async throws {
        // macOS captures are driven from a Tart-managed macOS guest VM -
        // see scripts/sync-metadata.py and scripts/tart_screenshots.py.
        // The Python orchestrator boots a VM with a 2880x1800 display,
        // mounts a host-built Roam.app via a shared folder, launches it
        // inside the guest, and uses `screencapture` over SSH to grab
        // the guest framebuffer (full display for most states, or just
        // the menu-bar region for the MenuBarExtra state - coordinates
        // come from the app's `-MenuBarExtraReportPath` JSON report
        // emitted by Roam/ScreenshotCapture.swift). XCTest is bypassed
        // because xcodebuild reliably hangs after macOS UI tests.
        print("Skipping XCTest captures for macOS \(locale.identifier) - handled by Tart orchestrator")
    }
#endif

    // MARK: - Attachment

    private func addScreenshot(_ screenshot: XCUIScreenshot, name: String) {
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.lifetime = .keepAlways
        attachment.name = name
        add(attachment)
    }
}

extension XCUIElement {
    func waitForClickable(timeout: TimeInterval = 10, app: XCUIApplication, testCase: XCTestCase) -> XCUIElement {
        #if os(visionOS)
        let predicate = NSPredicate(format: "exists == true")
        #else
        let predicate = NSPredicate(format: "exists == true AND hittable == true")
        #endif
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: self)

        let result = XCTWaiter().wait(for: [expectation], timeout: timeout)

        if result != .completed {
            let debugAttachment = XCTAttachment(string: app.debugDescription)
            debugAttachment.lifetime = .keepAlways
            debugAttachment.name = "FailingAttachment"
            XCTestCase().add(debugAttachment)
            XCTFail("Button was not clickable within the timeout")
        }

        return self
    }
}
