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

    @Test func testPruneOldFetchedMessagesKeepsNewestAndPreservesPending() throws {
        let urls = try makeTemporaryDatabaseURLs()
        let database = try RoamDatabase(databaseURL: urls.database, lockURL: urls.lock)

        let baseDate = Date(timeIntervalSince1970: 1_730_000_000)
        var fetchedIDs: [String] = []
        for index in 0..<6 {
            let id = generateDiscordSnowflake(baseDate.addingTimeInterval(TimeInterval(index * 60)))
            fetchedIDs.append(id)
            let hash = index == 0 ? "hash-pruned-only" : (index == 1 ? "hash-shared-with-pending" : "hash-kept-\(index)")
            let attachment = Message.SentAttachment(
                id: "att-\(index)",
                dataHash: hash,
                dataSize: 128,
                filename: "file-\(index).png",
                mimetype: "image/png"
            )
            let message = Message(
                id: id,
                message: "Fetched \(index)",
                author: index % 2 == 0 ? .me : .support,
                fetchedBackend: true,
                viewed: true,
                attachments: [attachment]
            )
            try database.saveMessage(message)
        }

        let pendingUpload = AttachmentUpload(
            filename: "pending.png",
            dataHash: "hash-shared-with-pending",
            dataSize: 128,
            contentType: "image/png",
            id: "pending-att"
        )
        let pendingMessage = Message(
            id: "pending-keep-me",
            message: "Waiting to send",
            author: .me,
            fetchedBackend: false,
            viewed: true,
            unsentAttachment: pendingUpload,
            nonce: "nonce-keep"
        )
        try database.saveMessage(pendingMessage)

        let result = try database.pruneOldFetchedMessages(keepLatest: 3)

        #expect(Set(result.prunedMessageIDs) == Set(fetchedIDs.prefix(3)))
        #expect(result.unreferencedAttachmentHashes == Set(["hash-pruned-only", "hash-kept-2"]))
        #expect(result.remainingAttachmentHashes.contains("hash-shared-with-pending"))
        #expect(!result.remainingAttachmentHashes.contains("hash-pruned-only"))

        let reopened = try RoamDatabase(databaseURL: urls.database, lockURL: urls.lock)
        let remainingIDs = Set(reopened.messages().map(\.id))
        #expect(remainingIDs == Set(fetchedIDs.suffix(3) + ["pending-keep-me"]))
    }
}

struct MessagingWireAndAttachmentTests {
    @Test func testDecodeLegacyMessagingUpdateResponse() throws {
        let json = """
        {
          "messages": [
            {
              "id": "1315000000000000001",
              "content": "Hello",
              "author": { "id": "999" },
              "attachments": []
            }
          ],
          "presence": {
            "last_support_typing": "2026-12-08T00:00:00Z",
            "last_self_typing": null
          }
        }
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        decoder.dataDecodingStrategy = .base64
        let decoded = try decoder.decode(MessagingUpdateResponse.self, from: Data(json.utf8))

        #expect(decoded.messages.count == 1)
        #expect(decoded.hasMore == nil)
        #expect(decoded.oldestId == nil)
        #expect(decoded.developerUnlocked == nil)
        #expect(decoded.logCollectionEnabled == nil)
        #expect(decoded.presence.lastSupportTyping != nil)
    }

    @Test func testDecodeV3MessagingUpdateResponseWithLazyAttachment() throws {
        let json = """
        {
          "messages": [
            {
              "id": "1315000000000000002",
              "content": "Screenshot attached",
              "author": { "id": "1229219148228460595" },
              "attachments": [
                {
                  "id": "att-42",
                  "filename": "screen.png",
                  "content_type": "image/png",
                  "data": ""
                }
              ],
              "nonce": "abc123",
              "ai_message": false,
              "human_support_message": false
            }
          ],
          "presence": {
            "last_support_typing": null,
            "last_self_typing": null
          },
          "has_more": true,
          "oldest_id": "1315000000000000002",
          "developer_unlocked": true,
          "log_collection_enabled": true
        }
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        decoder.dataDecodingStrategy = .base64
        let decoded = try decoder.decode(MessagingUpdateResponse.self, from: Data(json.utf8))

        #expect(decoded.hasMore == true)
        #expect(decoded.oldestId == "1315000000000000002")
        #expect(decoded.developerUnlocked == true)
        #expect(decoded.logCollectionEnabled == true)

        let model = try #require(decoded.messages.first)
        let message = Message(model)
        #expect(message.nonce == "abc123")
        #expect(message.sentAttachments.count == 1)
        let attachment = try #require(message.sentAttachments.first)
        #expect(attachment.id == "att-42")
        #expect(attachment.dataHash.isEmpty)
        #expect(attachment.dataSize == 0)
        #expect(attachment.filename == "screen.png")
        #expect(attachment.mimetype == "image/png")
        #expect(!attachment.isDownloadedLocally)
    }

    @Test func testSentAttachmentIsDownloadedLocallyReflectsDiskState() throws {
        let tempContainer = FileManager.default.temporaryDirectory
            .appendingPathComponent("RoamAttachmentTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempContainer, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempContainer) }

        let lazyAttachment = Message.SentAttachment(
            id: "1",
            dataHash: "",
            dataSize: 0,
            filename: "photo.png",
            mimetype: "image/png"
        )
        #expect(!lazyAttachment.isDownloadedLocally)
        #expect(!lazyAttachment.isDownloadedLocally(in: tempContainer))

        let missingFileAttachment = Message.SentAttachment(
            id: "2",
            dataHash: "deadbeef",
            dataSize: 4,
            filename: "photo.png",
            mimetype: "image/png"
        )
        #expect(!missingFileAttachment.isDownloadedLocally(in: tempContainer))

        let fileDir = tempContainer
            .appendingPathComponent("message-attachments", isDirectory: true)
            .appendingPathComponent("deadbeef", isDirectory: true)
        try FileManager.default.createDirectory(at: fileDir, withIntermediateDirectories: true)
        try Data([0x01, 0x02, 0x03, 0x04]).write(to: fileDir.appendingPathComponent("photo.png"))

        #expect(missingFileAttachment.isDownloadedLocally(in: tempContainer))

        deleteAttachmentDirectories(forHashes: ["deadbeef"], containerURL: tempContainer)
        #expect(!missingFileAttachment.isDownloadedLocally(in: tempContainer))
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

    @Test func findRemoteRequiresACompatiblePairedRemote() throws {
        let decoder = XMLStreamDecoder(.convertFromKebabCase)
        func info(supported: Bool, possible: String?) throws -> DeviceInfo {
            let flag = possible.map { "<find-remote-is-possible>\($0)</find-remote-is-possible>" } ?? ""
            let xml = """
                <device-info>
                    <udn>roku:test</udn><serial-number>test</serial-number>
                    <supports-find-remote>\(supported)</supports-find-remote>
                    \(flag)
                </device-info>
                """
            return try decoder.decode(DeviceInfo.self, from: Data(xml.utf8))
        }

        var device = Device(name: "Stick", location: "http://192.168.1.30:8060/", udn: "roku:test")
        let unavailable = try info(supported: true, possible: "false")
        let paired = try info(supported: true, possible: "true")
        _ = device.updateFindRemote(from: unavailable)
        #expect(!device.canFindRemote)
        _ = device.updateFindRemote(from: paired)
        #expect(device.canFindRemote)
        let changed = device.updateFindRemote(from: paired)
        #expect(!changed)
        _ = device.updateFindRemote(from: unavailable)
        #expect(!device.canFindRemote)
        #expect(try !info(supported: true, possible: nil).canFindRemote)
        #expect(try !info(supported: false, possible: "true").canFindRemote)
    }

    @Test func networkNameIsReadFromDeviceInfo() {
        let xml = Data("<device-info><network-type>wifi</network-type><network-name> Tom &amp; Jo </network-name></device-info>".utf8)
        #expect(xmlElementText("network-name", in: xml) == "Tom & Jo")
        #expect(xmlElementText("network-name", in: Data("<device-info><network-type>ethernet</network-type></device-info>".utf8)) == nil)
    }
}

struct ShortcutNameMatchingTests {
    @Test(arguments: [
        ("living room", ["Living Room"]),
        (" LIVING ROOM\n", ["Living Room"]),
        ("tv", ["TV"]),
        ("bed", ["Bedroom TV"]),
        ("cafe", ["Café"]),
        ("room", ["Living Room", "Bedroom TV"]),
        ("garage", []),
        (" ", []),
    ])
    func shortcutTextMatchesNames(query: String, expected: [String]) {
        let names = ["Living Room", "Bedroom TV", "TV", "Café"]
        #expect(names.matchingName(query, name: { $0 }) == expected)
    }
}
