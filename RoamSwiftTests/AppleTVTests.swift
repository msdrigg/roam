import Foundation
import RoamAppleTV
import SQLite3
import Testing
@testable import Roam

struct AppleTVDeviceKindTests {
    @Test func rowsFromBeforeTheKindColumnReadAsRoku() throws {
        let urls = try makeTemporaryDatabaseURLs()
        do {
            let database = try RoamDatabase(databaseURL: urls.database, lockURL: urls.lock)
            try database.saveDevice(Device(name: "Bedroom", location: "http://192.168.1.30:8060", udn: "roku:old"))
        }
        // Rewind the file to its v6 shape so reopening runs the v7 migration over an existing row.
        try execute(
            [
                "DELETE FROM grdb_migrations WHERE identifier = 'v7'",
                "ALTER TABLE devices DROP COLUMN kind",
            ],
            at: urls.database
        )

        let database = try RoamDatabase(databaseURL: urls.database, lockURL: urls.lock)
        let device = try #require(database.device(id: "roku:old"))
        #expect(device.kind == .roku)
        #expect(!device.isAppleTV)
    }

    private func execute(_ statements: [String], at url: URL) throws {
        var handle: OpaquePointer?
        guard sqlite3_open(url.path, &handle) == SQLITE_OK, let handle else {
            throw CocoaError(.fileReadUnknown)
        }
        defer { sqlite3_close(handle) }
        for sql in statements {
            guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else {
                Issue.record("\(sql): \(String(cString: sqlite3_errmsg(handle)))")
                return
            }
        }
    }

    @Test func appleTVKindAndEndpointSurviveReopen() throws {
        let urls = try makeTemporaryDatabaseURLs()
        let database = try RoamDatabase(databaseURL: urls.database, lockURL: urls.lock)
        let udn = Device.appleTVUDN(serviceID: "AA:BB:CC:DD:EE:FF")
        let device = Device(
            name: "Den",
            location: Device.companionLocation(host: "192.168.1.40", port: 49153),
            udn: udn,
            kind: .appleTV
        )
        try database.saveDevice(device)

        let reopened = try RoamDatabase(databaseURL: urls.database, lockURL: urls.lock)
        let stored = try #require(reopened.device(id: udn))
        #expect(stored.kind == .appleTV)
        #expect(stored.appleTVServiceID == "AA:BB:CC:DD:EE:FF")
        #expect(stored.companionEndpoint?.host == "192.168.1.40")
        #expect(stored.companionEndpoint?.port == 49153)
    }

    @Test func companionLocationBracketsIPv6() {
        let location = Device.companionLocation(host: "fe80::1", port: 49153)
        #expect(location == "companion://[fe80::1]:49153")
        let device = Device(name: "TV", location: location, udn: "apple-tv:x", kind: .appleTV)
        #expect(device.companionEndpoint?.host == "fe80::1")
        #expect(device.companionEndpoint?.port == 49153)
    }

    @Test func legacyJSONWithoutKindDecodesAsRoku() throws {
        let device = Device(name: "TV", location: "http://10.0.0.2:8060", udn: "roku:a")
        var object = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(device)) as? [String: Any])
        object = object.filter { !$0.key.lowercased().contains("kind") }
        let data = try JSONSerialization.data(withJSONObject: object)
        let decoded = try JSONDecoder().decode(Device.self, from: data)
        #expect(decoded.kind == .roku)
    }

    private func makeTemporaryDatabaseURLs() throws -> (database: URL, lock: URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppleTVTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return (
            database: directory.appendingPathComponent("Roam.sqlite"),
            lock: directory.appendingPathComponent(".Roam.sqlite.lock")
        )
    }
}

struct AppleTVButtonMappingTests {
    @Test func navigationAndMediaKeysMap() {
        let expected: [(RemoteButton, AppleTVButton, AppleTVPressAction)] = [
            (.up, .up, .tap), (.down, .down, .tap), (.left, .left, .tap), (.right, .right, .tap),
            (.select, .select, .tap), (.enter, .select, .tap), (.home, .menu, .hold),
            (.back, .menu, .tap), (.backspace, .menu, .tap), (.options, .select, .hold),
            (.playPause, .playPause, .tap), (.rewind, .skipBackward, .tap),
            (.instantReplay, .skipBackward, .tap), (.fastForward, .skipForward, .tap),
            (.volumeUp, .volumeUp, .tap), (.volumeDown, .volumeDown, .tap), (.mute, .mute, .tap),
            (.powerOn, .wake, .tap), (.powerOff, .sleep, .tap),
        ]
        for (remote, button, action) in expected {
            #expect(remote.appleTVKeyPress == AppleTVKeyPress(button, action), "\(remote)")
        }
    }

    @Test func rokuOnlyButtonsHaveNoMapping() {
        for button in RemoteButton.rokuOnly {
            #expect(button.appleTVKeyPress == nil, "\(button)")
        }
        #expect(RemoteButton.rokuOnly.contains(.headphonesMode))
        #expect(RemoteButton.rokuOnly.contains(.inputHDMI1))
    }

    @Test func everyButtonIsMappedOrRokuOnly() {
        for button in RemoteButton.allCases where button != .power {
            #expect((button.appleTVKeyPress != nil) != RemoteButton.rokuOnly.contains(button), "\(button)")
        }
    }
}
