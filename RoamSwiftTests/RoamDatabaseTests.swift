import Foundation
import Testing
@testable import Roam

struct RoamDatabaseTests {
    @Test func testDeviceAndAppsPersistAcrossOpen() throws {
        let urls = try makeTemporaryDatabaseURLs()
        let database = try RoamDatabase(databaseURL: urls.database, lockURL: urls.lock)

        let device = Device(
            name: "Living Room",
            location: "http://192.168.1.20:8060",
            udn: "roku:living-room",
            serial: "serial-1"
        )
        let apps = [
            AppLink(name: "Netflix", deviceId: device.id, id: "12", type: "appl", iconHash: "hash-1"),
            AppLink(name: "YouTube", deviceId: device.id, id: "837", type: "appl", iconHash: nil),
        ]

        try database.saveDevice(device)
        try database.saveDeviceApps(deviceId: device.id, apps: apps)
        try database.saveDeviceList([device.id], kind: .visible)
        try database.setPrimaryDevice(id: device.id)

        #expect(database.deviceList() == [device.id])
        #expect(database.primaryDevice()?.id == device.id)
        #expect(database.deviceApps(deviceId: device.id).map(\.id) == ["12", "837"])

        let reopened = try RoamDatabase(databaseURL: urls.database, lockURL: urls.lock)
        #expect(reopened.deviceList() == [device.id])
        #expect(reopened.primaryDevice()?.name == "Living Room")
        #expect(reopened.deviceApps(deviceId: device.id).map(\.name) == ["Netflix", "YouTube"])
    }

    @Test func testFailedWriteDoesNotMutateSnapshot() throws {
        let urls = try makeTemporaryDatabaseURLs()
        let database = try RoamDatabase(databaseURL: urls.database, lockURL: urls.lock)

        do {
            try database.saveDeviceList(["missing-device"], kind: .visible)
            Issue.record("Expected saveDeviceList to fail for a missing device")
        } catch {
            #expect(database.deviceList().isEmpty)
        }
    }

    private func makeTemporaryDatabaseURLs() throws -> (database: URL, lock: URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("RoamDatabaseTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return (
            database: directory.appendingPathComponent("Roam.sqlite"),
            lock: directory.appendingPathComponent(".Roam.sqlite.lock")
        )
    }
}

extension RoamDatabaseTests {
    /// The send attempt count is what stops a message the backend will never
    /// accept from retrying forever, so it has to survive the round trip
    /// through SQLite. The upsert binds its columns positionally, where a
    /// mismatch silently writes the wrong value rather than failing.
    @Test func testSendAttemptCountPersistsAcrossOpen() throws {
        let urls = try makeTemporaryDatabaseURLs()
        let database = try RoamDatabase(databaseURL: urls.database, lockURL: urls.lock)

        var message = Message(
            id: "pending-1",
            message: "Cool",
            author: .me,
            fetchedBackend: false,
            nonce: "nonce-1"
        )
        message.sendAttemptCount = Message.maxSendAttempts
        message.lastSendAttempt = Date(timeIntervalSince1970: 1_700_000_000)
        try database.saveMessage(message)

        let reopened = try RoamDatabase(databaseURL: urls.database, lockURL: urls.lock)
        let stored = try #require(reopened.messages().first { $0.id == "pending-1" })

        #expect(stored.sendAttemptCount == Message.maxSendAttempts)
        #expect(stored.message == "Cool")
        #expect(stored.nonce == "nonce-1")
        #expect(stored.lastSendAttempt == Date(timeIntervalSince1970: 1_700_000_000))
        // The whole point of the field: this one is done retrying on its own.
        #expect(stored.sendFailed)
    }

    /// A message that has not exhausted its attempts must not be marked failed,
    /// or the UI would offer a retry button for something still in flight.
    @Test func testAMessageBelowTheAttemptCeilingIsNotFailed() throws {
        var message = Message(
            id: "pending-2", message: "Still trying", author: .me, fetchedBackend: false)
        message.sendAttemptCount = Message.maxSendAttempts - 1
        #expect(!message.sendFailed)
    }
}

extension RoamDatabaseTests {
    /// The upsert binds columns by position, so a miscounted column list
    /// writes the networks into the wrong field rather than failing.
    @Test func testSeenNetworksPersistAcrossOpen() throws {
        let urls = try makeTemporaryDatabaseURLs()
        let database = try RoamDatabase(databaseURL: urls.database, lockURL: urls.lock)

        var device = Device(name: "Den", location: "http://192.168.1.30:8060", udn: "roku:den", timeZone: "US/Eastern")
        device.recordSeenNetwork("Home")
        device.recordSeenNetwork("Cabin")
        try database.saveDevice(device)

        let reopened = try RoamDatabase(databaseURL: urls.database, lockURL: urls.lock)
        #expect(reopened.device(id: device.id)?.seenNetworks == ["Cabin", "Home"])
        #expect(reopened.device(id: device.id)?.timeZone == "US/Eastern")
    }
}

struct DevicePresenceTests {
    private let home = LocalNetworkSnapshot(
        ranges: [IP4Address(string: "192.168.1.10")!.localNetworkRange(subnetMask: IP4Address(string: "255.255.255.0")!)]
    )

    private func classify(
        online: Bool = false, address: String = "192.168.1.20", seen: [String] = [],
        local: LocalNetworkSnapshot? = nil, current: Set<String> = []
    ) -> DevicePresence {
        DevicePresence.classify(
            isOnline: online, deviceAddress: IP4Address(string: address), seenNetworks: seen,
            local: local ?? home, currentNetworkNames: current
        )
    }

    @Test func onlineWinsEvenFromAnotherSubnet() {
        #expect(classify(online: true, address: "10.0.0.5", seen: ["Cabin"], current: ["Home"]) == .online)
    }

    @Test func addressOutsideEverySubnetIsAnotherNetwork() {
        #expect(classify(address: "10.0.0.5", seen: ["Cabin"]) == .otherNetwork(lastNetwork: "Cabin"))
    }

    @Test func aDeviceSeenOnSeveralNetworksIsLocalOnAnyOfThem() {
        #expect(classify(seen: ["Cabin", "Home"], current: ["Home"]) == .offline)
        #expect(classify(seen: ["Cabin", "Office"], current: ["Home"]) == .otherNetwork(lastNetwork: "Cabin"))
    }

    @Test func noReachableTVsMeansNoNameComparison() {
        #expect(classify(seen: ["Cabin"], current: []) == .offline)
    }

    @Test func noLocalSubnetSkipsTheAddressCheck() {
        #expect(classify(address: "10.0.0.5", local: LocalNetworkSnapshot()) == .offline)
    }

    @Test func unreachableBehindAVPN() {
        var local = home
        local.vpnInterfaces = ["utun4"]
        #expect(classify(local: local) == .vpn)
        #expect(classify(address: "10.0.0.5", local: local) == .otherNetwork(lastNetwork: nil))
    }

    @Test func recordSeenNetworkKeepsNewestFirstWithoutDuplicates() {
        var device = Device(name: "Den", location: "http://192.168.1.30:8060/", udn: "roku:den")
        let changes = ["Home", "Cabin", "Cabin", "Home", "  "].map { device.recordSeenNetwork($0) }
        #expect(changes == [true, true, false, true, false])
        #expect(device.seenNetworks == ["Home", "Cabin"])
        #expect(device.ipv4Address?.addressString == "192.168.1.30")
    }

    @Test func networkNameIsReadFromDeviceInfo() {
        let xml = Data("<device-info><network-type>wifi</network-type><network-name> Tom &amp; Jo </network-name></device-info>".utf8)
        #expect(xmlElementText("network-name", in: xml) == "Tom & Jo")
        #expect(xmlElementText("network-name", in: Data("<device-info><network-type>ethernet</network-type></device-info>".utf8)) == nil)
    }
}
