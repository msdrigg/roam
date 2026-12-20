//
//  RoamSwiftTests.swift
//  RoamSwiftTests
//
//  Created by Scott Driggers on 10/29/24.
//

import Testing
import Roam
import Foundation

struct RoamSwiftTests {
    @Test func testRokuAppsDecodeElementTextName() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8" ?>
        <apps>
            <app id="tvinput.hdmi2" type="tvin" version="1.0.0">Nintendo Switch</app>
            <app id="41468" type="appl" subtype="sdka" version="3.9.2">Tubi - Free Movies &amp; TV</app>
        </apps>
        """

        let apps = try XMLStreamDecoder().decode([AppLink].self, from: Data(xml.utf8))
        let encodedApps = try JSONSerialization.jsonObject(with: JSONEncoder().encode(apps)) as? [[String: Any]]

        #expect(apps.map(\.id) == ["tvinput.hdmi2", "41468"])
        #expect(encodedApps?.compactMap { $0["name"] as? String } == ["Nintendo Switch", "Tubi - Free Movies & TV"])
        #expect(apps.map(\.type) == ["tvin", "appl"])
        #expect(apps.allSatisfy { $0.deviceId.isEmpty })
    }

    @Test func testWebsocketHeaderdecoding() async throws {
        let hexHeader = "817e1312"
        let data = Data(hexString: hexHeader)!

        let header = WebsocketHeader.parse(from: data)!

        #expect(header.opcode == 0x01, "Opcode should be text")
        #expect(header.payloadLength == 4882, "Payload should be 4882")

        let hexHeader10b = "817f00000000000191b5"
        let data2 = Data(hexString: hexHeader10b)!

        let header2 = WebsocketHeader.parse(from: data2)!

        #expect(header2.opcode == 0x01, "Opcode should be text")
        #expect(header2.payloadLength == 102837, "Payload should be 4882")
    }

    @Test func testAddressableInterfaceRange() async throws {
        // Write your test here and use APIs like `#expect(...)` to check expected conditions.
        let simulatedIface = Addressed4NetworkInterface(
            name: "Sim",
            family: 2,
            address: IP4Address(string: "172.16.33.239")!, netmask: IP4Address(string: "255.255.254.0")!, flags: 34915, nwInterface: nil)

        let range = simulatedIface.scannableIPV4NetworkRange
        let count = range.count
        let start = range.lowerBound
        let end = range.upperBound

        #expect(count == 511)
        #expect(start == IP4Address(string: "172.16.32.0")!)
        #expect(end == IP4Address(string: "172.16.33.255")!)
    }

    @Test func testAddressableInterfaceRangePrefersLocalSubnet() async throws {
        let simulatedIface = Addressed4NetworkInterface(
            name: "Sim",
            family: 2,
            address: IP4Address(string: "192.168.10.22")!, netmask: IP4Address(string: "255.255.0.0")!, flags: 34915, nwInterface: nil)

        let scanRange = Array(simulatedIface.scannableIPV4NetworkRange)
        let prioritizedRange = simulatedIface.preferredScannableIPV4Ranges.flatMap { Array($0) }

        #expect(prioritizedRange.count == scanRange.count)
        #expect(prioritizedRange.sorted() == scanRange)
        #expect(prioritizedRange[0] == IP4Address(string: "192.168.10.0")!)
        #expect(prioritizedRange[22] == IP4Address(string: "192.168.10.22")!)
        #expect(prioritizedRange[255] == IP4Address(string: "192.168.10.255")!)
        #expect(prioritizedRange[256] == IP4Address(string: "192.168.0.0")!)
    }

    @Test func testKebabify() async throws {
        // Write your test here and use APIs like `#expect(...)` to check expected conditions.
        let res1 = kebabify("TestingKebabifyParam")
        let res2 = kebabify("testingKebabifyParam2")
        let res3 = kebabify("TestingKebabifyParamMULTIPLE")

        #expect(res1 == "testing-kebabify-param")
        #expect(res2 == "testing-kebabify-param2")
        #expect(res3 == "testing-kebabify-param-multiple")
    }

    @Test func testConnectRegex() async throws {
        let connectTestCases = [
            "looking for my roku tv",
            "hi yes it wont connect to my tv",
            "Hola no me conecta a mi tele",
            "Cómo puedo conectar mi TV  Ami celular",
            "كيف اشغل الجهاز",
            "Tôi không thể kết nối với TV bằng đồng hồ",
            "Como conectarme a una pantalla ?",
            "I keep putting the IP address but it's not working",
            "I am trying to control my TV, but it is not connecting, and it says that the TV is not on",
            "Why can't I find my tv",
            "How can I get my Roku to connect?",
            "كيف اشبكه مع التلفزيون",
            "No puedo conectar mi televisión",
            "how can i find. a roku device",
            "it wont find my tv",
            "the roku wont pick up my tv only my tv in the other room",
            "I am trying to connect my 55 inch Roku TV to this app and it's not working. I added my number thing and it's not working.",
            "Your app is not working. I have my TV connected to the app, but when I press the button it don't work",
            "Hi Scott, I put in the IP Address, and it said the name of my Roku, but no buttons work. Please help",
        ]

        let thirdPartyTestCases = [
            "Why. Isn't my app working",
            "im trying to use the remote app on my tv but it isn't working",
            "It only lets me turn up and down the volume",
            "I can only turn the sound on my tv from my watch and nothing",
            "It won't let me use any buttons except for the volume buttons in the home button",
            "I can turn my TV up and down, but it won't let me do anything else",
            "Why won't it work when I push the up and down buttons but then when I push the volume buttons it works",
        ]

        // Test that all connect test cases return RoboMessage.cantConnect
        for testCase in connectTestCases {
            let result = await checkRoboMessage(testCase)
            #expect(result == .cantConnect, "Expected .cantConnect for: '\(testCase)', but got: \(String(describing: result))")
        }

        // Test that all third party test cases return RoboMessage.thirdPartyApps
        for testCase in thirdPartyTestCases {
            let result = await checkRoboMessage(testCase)
            #expect(result == .thirdPartyApps, "Expected .thirdPartyApps for: '\(testCase)', but got: \(String(describing: result))")
        }

        // Test cases that should return nil (no match)
        let noMatchTestCases = [
            "Hello there",
            "What's the weather like?",
            "How are you doing today?",
            "Can you help me with math?",
            "Random message that doesn't match any pattern",
            "",
            "   ", // whitespace only
        ]

        for testCase in noMatchTestCases {
            let result = await checkRoboMessage(testCase)
            #expect(result == nil, "Expected nil for: '\(testCase)', but got: \(String(describing: result))")
        }
    }

    // MARK: Logging

    @Test func logMessageRendersInterpolationsAndIgnoresPrivacy() {
        // Every one of the app's ~800 log call sites goes through this, and
        // most carry `privacy: .public` left over from `Logger`. The annotation
        // has to keep compiling and the value has to survive it.
        let count = 3
        let name: String? = nil
        let message: LogMessage =
            "found \(count, privacy: .public) devices, primary \(name ?? "none", privacy: .public)"
        #expect(message.text == "found 3 devices, primary none")

        // Strings interpolate as themselves, not as `"quoted"`.
        let bare: LogMessage = "plain \("value") end"
        #expect(bare.text == "plain value end")

        // A literal with no interpolation at all still works.
        let literal: LogMessage = "starting up"
        #expect(literal.text == "starting up")
    }

    @Test func fileLogLinesDecodeAsFileLogEntry() throws {
        // `FileLog` writes JSON by hand for speed but reads it back with
        // `JSONDecoder`. The two are written independently, so the escaping has
        // to be pinned or a stray quote silently drops a line on read - exactly
        // the lines around a crash, which is where log messages are least
        // predictable.
        let awkward = "quote \" backslash \\ newline \n tab \t control \u{01} unicode ✅"
        let line = FileLog.encodedLine(
            timestamp: 1_786_834_162.976,
            level: "Error",
            category: "Rendering",
            message: awkward
        )
        #expect(line.hasSuffix("\n"))

        let entry = try JSONDecoder().decode(
            FileLogEntry.self, from: Data(line.utf8))
        #expect(entry.message == awkward)
        #expect(entry.level == "Error")
        #expect(entry.category == "Rendering")
        #expect(abs(entry.date.timeIntervalSince1970 - 1_786_834_162.976) < 0.001)
    }
}

/// The diagnostics summary is posted as several Discord messages, and the app
/// hides a message by looking for the `:ninja:` prefix. Only the first message
/// used to carry it, so a user with enough devices to spill onto a second
/// message saw the rest of their own diagnostics dump appear in the chat.
struct DiagnosticsSummaryPackingTests {
    private func longEntry(_ marker: String) -> String {
        "- \(marker) " + String(repeating: "x", count: 900) + "\n"
    }

    @Test func everyPackedMessageIsHiddenFromTheUser() throws {
        // Enough entries to force several messages, not just the first.
        let entries = (0..<8).map { longEntry("device\($0)") }
        let messages = packIntoDiscordMessages(entries, label: "test")

        #expect(messages.count > 1)
        for message in messages {
            #expect(message.hasPrefix(":ninja:"))
            #expect(isHiddenMessage(message))
        }
    }

    @Test func packedMessagesStayUnderDiscordsLimitWithTheMarker() throws {
        let entries = (0..<8).map { longEntry("device\($0)") }

        for message in packIntoDiscordMessages(entries, label: "test") {
            #expect(message.count <= discordMessageContentLimit)
        }
    }

    @Test func aSingleOverlongEntryIsClampedAndStillHidden() throws {
        let huge = String(repeating: "y", count: discordMessageContentLimit * 3)
        let messages = packIntoDiscordMessages([huge], label: "test")

        #expect(messages.count == 1)
        let only = try #require(messages.first)
        #expect(only.hasPrefix(":ninja:"))
        #expect(only.count <= discordMessageContentLimit)
    }
}

struct PastedUrlTests {
    private func parse(_ url: String) -> [String]? {
        parsePastedUrl(url).map { [$0.0, $0.1["contentId"] ?? "", $0.1["mediaType"] ?? ""] }
    }

    @Test func youTube() {
        let video = ["837", "dQw4w9WgXcQ", "episode"]
        #expect(parse("https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=42") == video)
        #expect(parse("https://youtu.be/dQw4w9WgXcQ?si=abc123") == video)
        #expect(parse("https://youtu.be/dQw4w9WgXcQ") == video)
        #expect(parse("https://m.youtube.com/shorts/dQw4w9WgXcQ?feature=share") == video)
        #expect(parse("https://www.youtube.com/live/dQw4w9WgXcQ") == video)
        #expect(parse("https://www.youtube.com/@channel") == ["837", "", ""])
        #expect(parse("https://notyoutube.com/watch?v=dQw4w9WgXcQ") == nil)
    }

    @Test func appleTVLaunchTargets() {
        func url(_ link: String) -> String? { Roam.appleTVLaunchTarget(link)?.url?.absoluteString }
        func app(_ link: String) -> String? { Roam.appleTVLaunchTarget(link)?.bundleID }
        let watch = "youtube://www.youtube.com/watch?v=dQw4w9WgXcQ"
        #expect(url("https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=42") == watch)
        #expect(url(" https://youtu.be/dQw4w9WgXcQ?si=abc\n") == watch)
        #expect(url("https://m.youtube.com/shorts/dQw4w9WgXcQ") == watch)
        #expect(url("https://www.youtube.com/@channel") == "youtube://www.youtube.com/@channel")
        #expect(app("https://www.youtube.com/@channel") == "com.google.ios.youtube")
        #expect(url("https://www.netflix.com/title/80057281") == "nflx://www.netflix.com/title/80057281")
        #expect(url("https://play.hbomax.com/video/watch/a/b") == "https://play.hbomax.com/video/watch/a/b")
        #expect(url("https://play.hbomax.com/movie/abc") == "wbdstreaming://play.hbomax.com/movie/abc")
        #expect(url("https://watch.sling.com/1/asset/x") == "slingtv://watch.sling.com/1/asset/x")
        #expect(app("https://www.peacocktv.com/watch/x") == "com.peacocktv.peacock")
        #expect(url("https://www.disneyplus.com/video/abc") == "https://www.disneyplus.com/video/abc")
        let hulu = "0f0b3c8e-6a8d-4d2a-9a3e-4c1f6b0e2d11"
        #expect(url("https://www.hulu.com/watch/\(hulu)") == "hulu://watch/\(hulu)")
        #expect(url("https://www.hulu.com/series/the-bear-\(hulu)") == "hulu://series/\(hulu)")
        #expect(url("https://www.hulu.com/hub/movies") == "hulu://")
        let gti = "amzn1.dv.gti.0ab1c2d3-e4f5-6789-0abc-def123456789"
        #expect(url("https://www.primevideo.com/detail/\(gti)")?.hasPrefix("aiv://aiv/watch?gti=\(gti)&territory=") == true)
        #expect(url("https://www.amazon.com/gp/video/detail/B0ABC") == "aiv://")
        #expect(url("https://watch.plex.tv/movie/heat") == "plex://")
        #expect(url("https://tubitv.com/movies/100/x") == nil)
        #expect(app("https://tubitv.com/movies/100/x") == "com.adrise.tubitv")
        #expect(url("https://tv.youtube.com/watch/AbC?vp=0gE") == "youtubetv://watch/AbC")
        #expect(url("https://tv.youtube.com/browse/UC123") == "youtubetv://")
        #expect(app("https://tv.youtube.com/watch/AbC") == "com.google.ios.youtubeunplugged")
        #expect(url("https://www.paramountplus.com/movies/x/1") == "pplus://www.paramountplus.com/movies/x/1")
        #expect(url("https://tv.apple.com/show/x") == "https://tv.apple.com/show/x")
        #expect(url("https://example.com/x") == "https://example.com/x")
        #expect(app("https://example.com/x") == nil)
        #expect(Roam.appleTVLaunchTarget("not a link") == nil)
    }

    @Test func youTubeTV() {
        #expect(parse("https://tv.youtube.com/watch/AbCdEfGhIjK?vp=0gEEEgIwAQ") == ["195316", "AbCdEfGhIjK", "episode"])
        #expect(parse("https://tv.youtube.com/browse/UC123") == ["195316", "", ""])
    }

    @Test func primeVideo() {
        let gti = "amzn1.dv.gti.0ab1c2d3-e4f5-6789-0abc-def123456789"
        #expect(parse("https://www.amazon.com/gp/video/detail/B0CXYZ1234/ref=atv_dp_share") == ["13", "B0CXYZ1234", "movie"])
        #expect(parse("https://www.amazon.com/gp/video/detail/\(gti)/ref=x") == ["13", gti, "movie"])
        #expect(parse("https://www.primevideo.com/detail/0QXYZ123ABC/ref=atv_sr_def") == ["13", "0QXYZ123ABC", "movie"])
        #expect(parse("https://www.primevideo.com/region/na/detail/Some-Title/0QXYZ123ABC") == ["13", "0QXYZ123ABC", "movie"])
        #expect(parse("https://watch.amazon.com/detail?gti=\(gti)") == ["13", gti, "movie"])
        #expect(parse("https://www.amazon.com/dp/B08N5WRWNW") == nil)
        #expect(parse("https://www.amazon.com/Echo-Dot/dp/B09B8V1LZ3/ref=sr_1_1") == nil)
    }

    @Test func appleTV() {
        #expect(parse("https://tv.apple.com/us/movie/f1-the-movie/umc.cmc.3t6dvnnr87zwd4wmvpdx5came?l=en-US") == ["551012", "umc.cmc.3t6dvnnr87zwd4wmvpdx5came", "movie"])
        #expect(parse("https://tv.apple.com/us/show/severance/umc.cmc.1srk2goyh2q2zdxcx605w8vtx") == ["551012", "umc.cmc.1srk2goyh2q2zdxcx605w8vtx", "series"])
        #expect(
            parse("https://tv.apple.com/us/episode/good-news-about-hell/umc.cmc.4ttl8z7sglzcbfyvkm9xq5qa?showId=umc.cmc.1srk2goyh2q2zdxcx605w8vtx")
                == ["551012", "umc.cmc.4ttl8z7sglzcbfyvkm9xq5qa", "episode"]
        )
        #expect(parse("https://tv.apple.com/us") == ["551012", "", ""])
    }

    @Test func plex() {
        #expect(parse("https://watch.plex.tv/movie/the-matrix") == ["13535", "the-matrix", "movie"])
        #expect(parse("https://watch.plex.tv/en-GB/show/the-office-us") == ["13535", "the-office-us", "series"])
        #expect(parse("https://watch.plex.tv/show/the-office-us/season/2/episode/1") == ["13535", "the-office-us", "episode"])
        #expect(parse("https://app.plex.tv/desktop") == ["13535", "", ""])
    }
}

struct ReviewPromptPolicyTests {
    private func freshDefaults() -> UserDefaults {
        let suite = "com.msdrigg.roam.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    @Test func waitsForRepeatDayOrHighEngagement() {
        let defaults = freshDefaults()
        let now = Date(timeIntervalSince1970: 1_765_000_000)

        // 10 standard actions on day 1 do not prompt yet.
        defaults.set(1, forKey: "usageDayCount")
        for _ in 0..<10 {
            #expect(!ReviewPromptPolicy.recordActionAndShouldPrompt(
                defaults: defaults,
                currentVersion: "1.69",
                now: now
            ))
        }

        // Returning on day 2 makes the next action prompt.
        defaults.set(2, forKey: "usageDayCount")
        #expect(ReviewPromptPolicy.recordActionAndShouldPrompt(
            defaults: defaults,
            currentVersion: "1.69",
            now: now
        ))
    }

    @Test func promptsOnDelightMomentOnceThresholdReached() {
        let defaults = freshDefaults()
        let now = Date(timeIntervalSince1970: 1_765_000_000)

        defaults.set(1, forKey: "usageDayCount")
        defaults.set(3, forKey: "userMajorAction")

        // A delight moment (voice search / headphones) adds weight 3 -> reaches 6 and prompts.
        #expect(ReviewPromptPolicy.recordActionAndShouldPrompt(
            weight: 3,
            isDelightMoment: true,
            defaults: defaults,
            currentVersion: "1.69",
            now: now
        ))
        #expect(defaults.string(forKey: "appVersionAtLastReviewRequest") == "1.69")
        #expect(defaults.object(forKey: "dateOfLastReviewRequest") as? Date == now)
    }

    @Test func respectsVersionAndSameVersionCooldowns() {
        let defaults = freshDefaults()
        let cal = Calendar(identifier: .gregorian)
        let t0 = Date(timeIntervalSince1970: 1_765_000_000)

        defaults.set(2, forKey: "usageDayCount")
        defaults.set(15, forKey: "userMajorAction")

        #expect(ReviewPromptPolicy.recordActionAndShouldPrompt(
            defaults: defaults,
            currentVersion: "1.69",
            now: t0,
            calendar: cal
        ))

        // 20 days later on a newer version: still inside 30-day cooldown.
        let t20 = cal.date(byAdding: .day, value: 20, to: t0)!
        #expect(!ReviewPromptPolicy.shouldPrompt(
            defaults: defaults,
            currentVersion: "1.70",
            now: t20,
            calendar: cal
        ))

        // 31 days later on a newer version: eligible.
        let t31 = cal.date(byAdding: .day, value: 31, to: t0)!
        #expect(ReviewPromptPolicy.shouldPrompt(
            defaults: defaults,
            currentVersion: "1.70",
            now: t31,
            calendar: cal
        ))

        // 60 days later on the SAME version: blocked until 120 days.
        let t60 = cal.date(byAdding: .day, value: 60, to: t0)!
        #expect(!ReviewPromptPolicy.shouldPrompt(
            defaults: defaults,
            currentVersion: "1.69",
            now: t60,
            calendar: cal
        ))

        // 121 days later on the SAME version: eligible again.
        let t121 = cal.date(byAdding: .day, value: 121, to: t0)!
        #expect(ReviewPromptPolicy.shouldPrompt(
            defaults: defaults,
            currentVersion: "1.69",
            now: t121,
            calendar: cal
        ))
    }
}
