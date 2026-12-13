import Foundation
import Security
import Testing
@testable import Roam

// `ECPAuthKeys.swift` is compiled into this target, so the unqualified key and
// map types are this module's. The Keychain store lives only in the app, so
// its tests name `Roam.` types explicitly.

struct FirmwareVersionTests {
    @Test func parsesDottedVersions() throws {
        #expect(try #require(FirmwareVersion("16.0.4")).components == [16, 0, 4])
        #expect(try #require(FirmwareVersion(" 14.5 ")).components == [14, 5])
        #expect(try #require(FirmwareVersion("15.1.4 build 1234")).components == [15, 1, 4])
        #expect(try #require(FirmwareVersion("11.5.0.4312-46")).components == [11, 5, 0, 4312])
        #expect(FirmwareVersion("") == nil)
        #expect(FirmwareVersion("abc") == nil)
        #expect(FirmwareVersion(".14") == nil)
    }

    @Test func comparesNumerically() throws {
        func version(_ text: String) throws -> FirmwareVersion {
            try #require(FirmwareVersion(text))
        }
        #expect(try version("14.5") == version("14.5.0"))
        #expect(try version("14.10") > version("14.9"))
        #expect(try version("9.4") < version("14.5"))
        #expect(try version("14.4.99") < version("14.5"))
        #expect(try version("16.0.4") > version("14.5"))
    }
}

struct ECPAuthKeyMapTests {
    private static let map = ECPAuthKeyMap(
        version: 4,
        keys: [
            .init(minFirmware: "14.5", maxFirmware: "16", key: "FAKE-KEY-A"),
            .init(minFirmware: "16", maxFirmware: nil, key: "FAKE-KEY-B"),
        ]
    )

    @Test func rangesIncludeTheLowerBoundAndExcludeTheUpper() throws {
        func key(_ firmware: String) throws -> String? {
            Self.map.range(for: try #require(FirmwareVersion(firmware)))?.key
        }
        #expect(try key("14.4.9") == nil)
        #expect(try key("14.5") == "FAKE-KEY-A")
        #expect(try key("15.9.9") == "FAKE-KEY-A")
        #expect(try key("16.0") == "FAKE-KEY-B")
        #expect(try key("99") == "FAKE-KEY-B")
    }

    @Test func anUnparseableBoundNeverMatches() throws {
        let map = ECPAuthKeyMap(version: 1, keys: [.init(minFirmware: "x", maxFirmware: nil, key: "FAKE")])
        #expect(map.range(for: try #require(FirmwareVersion("20"))) == nil)
        #expect(map.candidates(firmware: "20") == [.builtIn])
    }

    @Test func decodesTheBackendShape() throws {
        let json = Data(#"{"version": 2, "keys": [{"min_firmware": "14.5", "max_firmware": null, "key": "FAKE"}]}"#.utf8)
        let map = try JSONDecoder().decode(ECPAuthKeyMap.self, from: json)
        #expect(map == ECPAuthKeyMap(version: 2, keys: [.init(minFirmware: "14.5", maxFirmware: nil, key: "FAKE")]))
    }

    @Test func prefersTheMatchingKeyThenFallsBackToBuiltIn() {
        let candidates = Self.map.candidates(firmware: "16.0.4")
        #expect(candidates == [ECPAuthKey(mapKey: "FAKE-KEY-B", version: 4), .builtIn])
    }

    @Test func prefersBuiltInBelowEveryRangeThenTriesTheNewestKey() {
        #expect(Self.map.candidates(firmware: "11.5") == [.builtIn, ECPAuthKey(mapKey: "FAKE-KEY-B", version: 4)])
    }

    @Test func unknownFirmwareStartsWithBuiltIn() {
        #expect(Self.map.candidates(firmware: nil) == [.builtIn, ECPAuthKey(mapKey: "FAKE-KEY-B", version: 4)])
        #expect(Self.map.candidates(firmware: "not a version").first == .builtIn)
    }

    @Test func anEmptyMapOnlyHasTheBuiltInKey() {
        #expect(ECPAuthKeyMap(version: 0, keys: []).candidates(firmware: "16.0.4") == [.builtIn])
    }

    @Test func logDescriptionsNeverContainTheKey() {
        let key = ECPAuthKey(mapKey: "FAKE-SECRET", version: 7)
        #expect(!key.description.contains("FAKE-SECRET"))
    }
}

struct ECPAuthResponseTests {
    /// Computed with the pre-map implementation, to prove the built-in path is
    /// unchanged.
    @Test func theBuiltInKeyAnswersAsBefore() {
        #expect(ECPAuthKey.builtIn.seed == Data("F3A278B8-1C6F-44A9-9D89-F1979CA4C6F1".utf8))
        let request = AuthVerifyRequest(
            challenge: "RoamTestChallenge123", key: .builtIn, requestId: "1", clientName: "Test")
        #expect(request.response == "jh8emWFqfo1KyszOr/ViADq5c/g=")
    }

    @Test func aMapKeyIsAppendedWithoutTransform() {
        let request = AuthVerifyRequest(
            challenge: "RoamTestChallenge123", key: ECPAuthKey(mapKey: "FAKE-MAP-KEY", version: 1),
            requestId: "1", clientName: "Test")
        #expect(request.response == "F0xyMCb8UL/ygTFTFEwGIdQltVE=")
    }

    @Test func theRequestCarriesTheDeviceNameAndRunningId() throws {
        let request = AuthVerifyRequest(
            challenge: "c", key: .builtIn, requestId: "7", clientName: "Scott's MacBook")
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = kebabParamEncodingStrategy()
        let json = try #require(
            try JSONSerialization.jsonObject(with: encoder.encode(request)) as? [String: Any])
        #expect(json["request-id"] as? String == "7")
        #expect(json["param-client-friendly-name"] as? String == "Scott's MacBook")
        #expect(!ECPClientName.current.isEmpty)
        #expect(ECPClientName.current != "Wireless Speaker")
    }

    @Test func clientIDIsAssumedWhenNoMethodsAreOffered() {
        #expect(ECPAuthOutcome.offersClientID(nil))
        #expect(ECPAuthOutcome.offersClientID([]))
        #expect(ECPAuthOutcome.offersClientID(["client-id", "jwt"]))
        #expect(!ECPAuthOutcome.offersClientID(["jwt"]))
    }
}

struct ECPAuthKeychainTests {
    private static let keychain = Roam.ECPAuthKeychain(
        service: "io.msd3.roam.ecp-auth-keys.tests", account: "round-trip")

    /// An unsigned test host has no Keychain entitlement and gets -34018.
    private static let keychainAvailable: Bool = {
        let stored = Roam.StoredECPAuthKeyMap(
            map: Roam.ECPAuthKeyMap(version: 0, keys: []), fetchedAt: Date(timeIntervalSince1970: 0))
        defer { keychain.delete() }
        return keychain.save(stored) == errSecSuccess
    }()

    @Test(.enabled(if: keychainAvailable, "the test host has no Keychain access"))
    func roundTrips() {
        let stored = Roam.StoredECPAuthKeyMap(
            map: Roam.ECPAuthKeyMap(
                version: 3, keys: [.init(minFirmware: "14.5", maxFirmware: nil, key: "FAKE-ROUND-TRIP")]),
            fetchedAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
        defer { Self.keychain.delete() }
        #expect(Self.keychain.save(stored) == errSecSuccess)
        #expect(Self.keychain.load() == stored)

        let store = Roam.ECPAuthKeyStore(keychain: Self.keychain)
        #expect(store.candidates(firmware: "16.0.4").first?.seed == Data("FAKE-ROUND-TRIP".utf8))

        Self.keychain.delete()
        #expect(Self.keychain.load() == nil)
    }
}

struct BackendPinTests {
    /// ISRG Root X2, the public root certificate from Let's Encrypt.
    private static let isrgRootX2 = """
        MIICGzCCAaGgAwIBAgIQQdKd0XLq7qeAwSxs6S+HUjAKBggqhkjOPQQDAzBPMQswCQYDVQQGEwJV
        UzEpMCcGA1UEChMgSW50ZXJuZXQgU2VjdXJpdHkgUmVzZWFyY2ggR3JvdXAxFTATBgNVBAMTDElT
        UkcgUm9vdCBYMjAeFw0yMDA5MDQwMDAwMDBaFw00MDA5MTcxNjAwMDBaME8xCzAJBgNVBAYTAlVT
        MSkwJwYDVQQKEyBJbnRlcm5ldCBTZWN1cml0eSBSZXNlYXJjaCBHcm91cDEVMBMGA1UEAxMMSVNS
        RyBSb290IFgyMHYwEAYHKoZIzj0CAQYFK4EEACIDYgAEzZvVn4CDCuwJSvMWSj5cz3es3mcFDR0H
        ttwW+1qLFNvicWDEukWVEYmO6gbf9yoWHKS5xcUy4APgHoIYOIvXRdgKam7mAHf7AlF9ItgKbppb
        d9/w+kHsOdx1ymgHDB/qo0IwQDAOBgNVHQ8BAf8EBAMCAQYwDwYDVR0TAQH/BAUwAwEB/zAdBgNV
        HQ4EFgQUfEKWrt5LSDv6kviejM9ti6lyN5UwCgYIKoZIzj0EAwMDaAAwZQIwe3lORlCEwkSHRhtF
        cP9Ymd70/aTSVaYgLXTWNLxBo1BfASdWtL4ndQavEi51mI38AjEAi/V3bNTIZargCyzuFJ0nN6T5
        U6VR5CmD1/iQMVtCnwr1/q4AaOeMSQ+2b1tbFfLn
        """

    @Test func theSPKIHashOfARootMatchesItsPin() throws {
        let der = try #require(Data(base64Encoded: Self.isrgRootX2, options: .ignoreUnknownCharacters))
        let certificate = try #require(SecCertificateCreateWithData(nil, der as CFData))
        let hash = try #require(Roam.BackendPins.spkiHash(of: certificate))
        #expect(hash == "diGVwiVYbubAI3RW4hB9xU8e/CH2GnkuvVFZE8zmgzI=")
        #expect(Roam.BackendPins.spkiSHA256.contains(hash))
    }

    @Test func garbageHasNoSubjectPublicKeyInfo() {
        #expect(Roam.BackendPins.subjectPublicKeyInfo(fromCertificate: Data([0x30, 0x03, 0x02, 0x01])) == nil)
        #expect(Roam.BackendPins.subjectPublicKeyInfo(fromCertificate: Data()) == nil)
    }
}

struct ECPRelayMessageTests {
    @Test func requestsRoundTrip() {
        for action in [ECPRelayAction.keypress("Select"), .launch("12")] {
            let request = ECPRelayRequest(action: action, deviceId: "udn-1", location: "http://10.0.0.2:8060/")
            #expect(ECPRelayMessage.decode(ECPRelayMessage.encode(request)) == request)
        }
        #expect(ECPRelayMessage.encode(ECPRelayRequest(action: .keypress("Home"), deviceId: "d", location: "l"))["keypress"] as? String == "Home")
        #expect(ECPRelayMessage.decode(["message": "please send devices"]) == nil)
    }

    @Test func repliesRoundTrip() {
        func failure(_ reply: [String: Any]) -> ECPRelayFailure? {
            if case let .failure(failure) = ECPRelayMessage.decodeReply(reply) {
                return failure
            }
            return nil
        }
        #expect(failure(ECPRelayMessage.encodeReply(.success(()))) == nil)
        #expect(failure(ECPRelayMessage.encodeReply(.failure(.noNetwork))) == .noNetwork)
        #expect(failure(["success": false, "reason": "NoBox"]) == .noBox)
        #expect(failure(["success": false]) == .needsReconnect)
        #expect(failure([:]) == .needsReconnect)
    }
}

/// Counts how often each path ran, and answers with scripted results.
private final class RouteScript: @unchecked Sendable {
    var directResults: [ECPDirectResult]
    var relayResult: Result<Void, ECPRelayFailure>
    var directCalls = 0
    var relayCalls = 0

    init(direct: [ECPDirectResult], relay: Result<Void, ECPRelayFailure>) {
        self.directResults = direct
        self.relayResult = relay
    }

    func direct() -> ECPDirectResult {
        directCalls += 1
        return directResults.isEmpty ? .failed : directResults.removeFirst()
    }

    func relay() -> Result<Void, ECPRelayFailure> {
        relayCalls += 1
        return relayResult
    }
}

struct WatchDeviceSyncTests {
    @Test func repeatedDeliveriesShareOneBatch() {
        var inbox = WatchDeviceSync.Inbox()
        let devices = ["tv": ["location": "a"]]
        #expect(inbox.receive([:]) == nil)
        #expect(inbox.receive(devices) == devices)
        #expect(inbox.receive(devices) == nil)
        #expect(inbox.receive(devices) == nil)
        #expect(inbox.advance() == nil)
        #expect(inbox.receive(devices) == devices)
    }

    @Test func pendingChangesKeepTheLatestValuePerDevice() {
        var inbox = WatchDeviceSync.Inbox()
        let first = ["tv": ["location": "a"]]
        let other = ["room": ["location": "b"]]
        #expect(inbox.receive(first) == first)
        #expect(inbox.receive(other) == nil)
        #expect(inbox.receive(["tv": ["location": "c"]]) == nil)
        #expect(inbox.receive(first) == nil)
        #expect(inbox.advance() == other)
        #expect(inbox.advance() == nil)
    }

    private func device() -> Device {
        Device(name: "TV", location: "http://10.0.0.2:8060/", udn: "udn-1", serial: nil)
    }

    @Test func appsRoundTripAndKeepWatchIcons() {
        let apps = [
            AppLink(name: "Netflix", deviceId: "udn-1", id: "12", type: "appl", iconHash: "phone-hash"),
            AppLink(name: "\"Quoted\" & ünïcode", deviceId: "udn-1", id: "13", type: "appl"),
        ]
        let entry = WatchDeviceSync.entry(device(), apps: apps)
        let existing = [AppLink(name: "Netflix", deviceId: "udn-1", id: "12", type: "appl", iconHash: "watch-hash")]
        let decoded = WatchDeviceSync.decodeApps(entry, deviceId: "udn-1", existing: existing)
        #expect(decoded?.map(\.id) == ["12", "13"])
        #expect(decoded?.map(\.name) == ["Netflix", "\"Quoted\" & ünïcode"])
        #expect(decoded?.first?.iconHash == "watch-hash")
        #expect(decoded?.last?.iconHash == nil)
    }

    @Test func anEntryWithoutAppsDecodesToNil() {
        let entry = WatchDeviceSync.entry(device())
        #expect(entry["apps"] == nil)
        #expect(WatchDeviceSync.decodeApps(entry, deviceId: "udn-1", existing: []) == nil)
    }

    @Test func theListIsCapped() {
        let apps = (0..<200).map { AppLink(name: "App \($0)", deviceId: "udn-1", id: "\($0)", type: "appl") }
        let entry = WatchDeviceSync.entry(device(), apps: apps)
        #expect(WatchDeviceSync.decodeApps(entry, deviceId: "udn-1", existing: [])?.count == WatchDeviceSync.maxApps)
    }
}

struct ECPWatchRouterTests {
    private func router(at date: Date = Date(timeIntervalSince1970: 1_000_000)) -> ECPWatchRouter {
        let defaults = UserDefaults(suiteName: "ecp-router-tests-\(UUID().uuidString)")!
        return ECPWatchRouter(memory: ECPRestrictionMemory(defaults: defaults), now: { date })
    }

    private func run(_ router: ECPWatchRouter, _ script: RouteScript) async -> ECPRouteOutcome {
        await router.perform(deviceId: "tv", direct: { script.direct() }, relay: { script.relay() })
    }

    @Test func anUnrestrictedTVIsControlledDirectly() async {
        let router = router()
        let script = RouteScript(direct: [.sent], relay: .success(()))
        #expect(await run(router, script) == .sent)
        #expect(script.relayCalls == 0)
    }

    @Test func aRefusalFallsThroughToTheRelayAndIsRemembered() async {
        let router = router()
        let script = RouteScript(direct: [.refused], relay: .success(()))
        #expect(await run(router, script) == .sent)
        #expect(script.relayCalls == 1)
        #expect(router.prefersRelay("tv"))

        let next = RouteScript(direct: [], relay: .success(()))
        #expect(await run(router, next) == .sent)
        #expect(next.directCalls == 0, "a known-restricted TV skips the doomed HTTP attempt")
    }

    @Test func anUnreachableTVFallsThroughToTheRelayForAWhile() async {
        let start = Date(timeIntervalSince1970: 1_000_000)
        let router = router(at: start)
        let script = RouteScript(direct: [.failed], relay: .success(()))
        #expect(await run(router, script) == .sent)
        #expect(script.relayCalls == 1)
        #expect(router.prefersRelay("tv"))
        #expect(!router.isRestricted("tv"), "unreachable is not the same as limited")

        let later = self.router(at: start.addingTimeInterval(ECPRestrictionMemory.unreachableReprobeInterval + 1))
        let next = ECPWatchRouter(memory: router.memory, now: later.now)
        #expect(!next.prefersRelay("tv"))
    }

    @Test func unreachableEverywhereIsAPlainFailure() async {
        let router = router()
        let script = RouteScript(direct: [.failed], relay: .failure(.phoneUnreachable))
        #expect(await run(router, script) == .failed)
        #expect(script.directCalls == 1)
        #expect(!router.prefersRelay("tv"), "nothing worked, so the next press tries the TV first")
    }

    @Test func restrictedAndPhoneUnreachableIsReported() async {
        let router = router()
        let script = RouteScript(direct: [.refused], relay: .failure(.phoneUnreachable))
        #expect(await run(router, script) == .relayFailed(.phoneUnreachable))
        #expect(script.directCalls == 1, "the refused HTTP attempt is not repeated")
    }

    @Test func aSkippedDirectAttemptIsTriedWhenThePhoneFails() async {
        let router = router()
        router.memory.markRestricted("tv", at: Date(timeIntervalSince1970: 1_000_000))
        let script = RouteScript(direct: [.sent], relay: .failure(.needsReconnect))
        #expect(await run(router, script) == .sent)
        #expect(!router.prefersRelay("tv"), "a TV that accepted HTTP again is no longer restricted")
    }

    @Test func anOfflineTVIsNotReportedAsLimited() async {
        let start = Date(timeIntervalSince1970: 1_000_000)
        let first = router(at: start)
        first.memory.markRestricted("tv", at: start.addingTimeInterval(-60))
        #expect(first.memory.isCurrentlyRestricted("tv"))

        let script = RouteScript(direct: [.failed], relay: .failure(.phoneUnreachable))
        #expect(await run(first, script) == .relayFailed(.phoneUnreachable))
        #expect(!first.memory.isCurrentlyRestricted("tv"), "a TV that stopped answering is offline, not limited")
        #expect(first.isRestricted("tv"), "routing still sends the next press to the phone first")

        let later = ECPWatchRouter(memory: first.memory, now: { start.addingTimeInterval(5) })
        let refused = RouteScript(direct: [.refused], relay: .failure(.phoneUnreachable))
        _ = await run(later, refused)
        #expect(later.memory.isCurrentlyRestricted("tv"), "a fresh refusal brings the card back")
    }

    @Test func aStaleRefusalIsProbedAgain() async {
        let start = Date(timeIntervalSince1970: 1_000_000)
        let later = router(at: start.addingTimeInterval(ECPRestrictionMemory.reprobeInterval + 1))
        later.memory.markRestricted("tv", at: start)
        #expect(!later.prefersRelay("tv"))
        let script = RouteScript(direct: [.sent], relay: .success(()))
        #expect(await run(later, script) == .sent)
        #expect(script.relayCalls == 0)
    }
}
