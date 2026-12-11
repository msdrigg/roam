import Foundation
import Testing
@testable import RoamAppleTV

func hex(_ s: String) -> Data {
    let c = Array(s.filter(\.isHexDigit))
    return Data(stride(from: 0, to: c.count, by: 2).map { UInt8(String(c[$0...$0 + 1]), radix: 16)! })
}

func bytes(_ b: UInt8...) -> Data { Data(b) }

/// Vectors from pyatv tests/support/test_opack.py.
@Suite struct OPACKTests {
    func roundTrip(_ value: OPACKValue, _ expected: Data) throws {
        #expect(OPACK.encode(value) == expected)
        #expect(try OPACK.decode(expected) == value)
    }

    @Test func scalars() throws {
        try roundTrip(true, bytes(0x01))
        try roundTrip(false, bytes(0x02))
        try roundTrip(nil, bytes(0x04))
        try roundTrip(.uuid(UUID(uuidString: "12345678-1234-5678-1234-567812345678")!),
                      bytes(0x05) + hex("12345678123456781234567812345678"))
        try roundTrip(0, bytes(0x08))
        try roundTrip(0xF, bytes(0x17))
        try roundTrip(0x27, bytes(0x2F))
        try roundTrip(0x28, bytes(0x30, 0x28))
        try roundTrip(0x1FF, bytes(0x31, 0xFF, 0x01))
        try roundTrip(0x1FFFFFF, bytes(0x32, 0xFF, 0xFF, 0xFF, 0x01))
        // Sized integers are signed: the iPhone remote sends 209 as 31 D1 00.
        try roundTrip(0x7F, bytes(0x30, 0x7F))
        try roundTrip(0x80, bytes(0x31, 0x80, 0x00))
        try roundTrip(209, bytes(0x31, 0xD1, 0x00))
        try roundTrip(0x8000, bytes(0x32, 0x00, 0x80, 0x00, 0x00))
        try roundTrip(0x8000_0000, bytes(0x33, 0x00, 0x00, 0x00, 0x80, 0, 0, 0, 0))
        try roundTrip(-56, bytes(0x30, 0xC8))
        #expect(try OPACK.decode(bytes(0x31, 0xFF, 0xFF)) == -1)
        #expect(try OPACK.decode(bytes(0x32, 0x00, 0x00, 0x00, 0x80)) == .int(-0x8000_0000))
        try roundTrip(0x1FFFFFFFFFFFFFF, bytes(0x33, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x01))
        try roundTrip(1.0, bytes(0x36, 0, 0, 0, 0, 0, 0, 0xF0, 0x3F))
        #expect(try OPACK.decode(bytes(0x35, 0, 0, 0x80, 0x3F)) == 1.0)
    }

    @Test func strings() throws {
        try roundTrip("a", bytes(0x41, 0x61))
        try roundTrip("abc", bytes(0x43, 0x61, 0x62, 0x63))
        try roundTrip(.string(String(repeating: "a", count: 0x20)), bytes(0x60) + Data(repeating: 0x61, count: 0x20))
        try roundTrip(.string(String(repeating: "a", count: 33)), bytes(0x61, 0x21) + Data(repeating: 0x61, count: 33))
        try roundTrip(.string(String(repeating: "a", count: 256)), bytes(0x62, 0x00, 0x01) + Data(repeating: 0x61, count: 256))
    }

    @Test func rawBytes() throws {
        try roundTrip(.data(bytes(0xAC)), bytes(0x71, 0xAC))
        try roundTrip(.data(bytes(0x12, 0x34, 0x56)), bytes(0x73, 0x12, 0x34, 0x56))
        try roundTrip(.data(Data(repeating: 0xAD, count: 0x20)), bytes(0x90) + Data(repeating: 0xAD, count: 0x20))
        try roundTrip(.data(Data(repeating: 0x61, count: 33)), bytes(0x91, 0x21) + Data(repeating: 0x61, count: 33))
        try roundTrip(.data(Data(repeating: 0x61, count: 256)), bytes(0x92, 0x00, 0x01) + Data(repeating: 0x61, count: 256))
        try roundTrip(.data(Data(repeating: 0x61, count: 65536)),
                      bytes(0x93, 0x00, 0x00, 0x01, 0x00) + Data(repeating: 0x61, count: 65536))
    }

    @Test func containers() throws {
        try roundTrip([], bytes(0xD0))
        try roundTrip([1, "test", false], bytes(0xD3, 0x09, 0x44, 0x74, 0x65, 0x73, 0x74, 0x02))
        try roundTrip([[true]], bytes(0xD1, 0xD1, 0x01))
        try roundTrip(.array(Array(repeating: "a", count: 15)),
                      bytes(0xDF, 0x41, 0x61) + Data(repeating: 0xA0, count: 14) + bytes(0x03))
        try roundTrip([:], bytes(0xE0))
        try roundTrip(.dictionary([OPACKPair("a", 12), OPACKPair(false, nil)]), bytes(0xE2, 0x41, 0x61, 0x14, 0x02, 0x04))
        try roundTrip(.dictionary([OPACKPair(true, ["a": 2])]), bytes(0xE1, 0x01, 0xE1, 0x41, 0x61, 0x0A))

        var endless = bytes(0xEF)
        var pairs: [OPACKPair] = []
        for x in stride(from: 97, to: 127, by: 2) {
            pairs.append(OPACKPair(.string(String(UnicodeScalar(UInt8(x)))), .string(String(UnicodeScalar(UInt8(x + 1))))))
            endless += bytes(0x41, UInt8(x), 0x41, UInt8(x + 1))
        }
        try roundTrip(.dictionary(pairs), endless + bytes(0x03))
    }

    @Test func backReferences() throws {
        try roundTrip(["a", "a"], bytes(0xD2, 0x41, 0x61, 0xA0))
        try roundTrip(["foo", "bar", "foo", "bar"], bytes(0xD4, 0x43, 0x66, 0x6F, 0x6F, 0x43, 0x62, 0x61, 0x72, 0xA0, 0xA1))
        try roundTrip(["a": "b", "c": ["d": "a"], "d": true],
                      bytes(0xE3, 0x41, 0x61, 0x41, 0x62, 0x41, 0x63, 0xE1, 0x41, 0x64, 0xA0, 0xA3, 0x01))
        #expect(try OPACK.decode(bytes(0xDF, 0x30, 0x01, 0x30, 0x02, 0xC1, 0x01, 0x03)) == [1, 2, 2])
        #expect(try OPACK.decode(bytes(0xDF, 0x30, 0x01, 0x30, 0x02, 0xC2, 0x01, 0x00, 0x03)) == [1, 2, 2])
        #expect(try OPACK.decode(bytes(0xDF, 0x30, 0x01, 0x30, 0x02, 0xC3, 0x01, 0x00, 0x00, 0x03)) == [1, 2, 2])
        #expect(try OPACK.decode(bytes(0xDF, 0x30, 0x01, 0x30, 0x02, 0xC4, 0x01, 0x00, 0x00, 0x00, 0x03)) == [1, 2, 2])

        let list1 = bytes(0xDF, 0x41, 0x61) + Data(repeating: 0xA0, count: 15) + bytes(0x03)
        let list2 = bytes(0xDF, 0x41, 0x62) + Data(repeating: 0xA1, count: 15) + bytes(0x03)
        #expect(try OPACK.decode(bytes(0xD2) + list1 + list2) ==
            [.array(Array(repeating: "a", count: 16)), .array(Array(repeating: "b", count: 16))])
    }

    /// pyatv test_pack_more_ptr: 257 one-character byte strings, twice.
    @Test func manyBackReferences() throws {
        let scalars = (0..<257).map { i -> OPACKValue in
            .data(Data(String(Character(UnicodeScalar(UInt32(i))!)).utf8))
        }
        var expected = bytes(0xDF)
        for case .data(let d) in scalars { expected += bytes(0x70 + UInt8(d.count)) + d }
        for i in 0..<257 {
            if i < 0x21 {
                expected += bytes(0xA0 + UInt8(i))
            } else if i <= 0xFF {
                expected += bytes(0xC1, UInt8(i))
            } else {
                expected += bytes(0xC2, UInt8(i & 0xFF), UInt8(i >> 8))
            }
        }
        expected += bytes(0x03)
        try roundTrip(.array(scalars + scalars), expected)
    }

    @Test func goldenRoundTrip() throws {
        let value: OPACKValue = [
            "_i": "_systemInfo",
            "_x": 1254122577,
            "_btHP": false,
            "_c": [
                "_pubID": "AA:BB:CC:DD:EE:FF",
                "_sv": "230.1",
                "_bf": 0,
                "_siriInfo": [
                    "collectorElectionVersion": 1.0,
                    "deviceCapabilities": ["seymourEnabled": 1, "voiceTriggerEnabled": 2],
                    "sharedDataProtoBuf": .data(Data(repeating: 0x08, count: 512)),
                ],
                "_stA": ["com.apple.LiveAudio", "com.apple.siri.wakeup", "com.apple.Seymour",
                         "com.apple.announce", "com.apple.coreduet.sync", "com.apple.SeymourSession"],
                "_i": "6c62fca18b11",
                "_clFl": 128,
                "_idsID": "44E14ABC-DDDD-4188-B661-11BAAAF6ECDE",
                "_hkUID": [.uuid(UUID(uuidString: "17ed160a-81f8-4488-962c-6b1a83eb0081")!)],
                "_dC": "1",
                "_sf": 256,
                "model": "iPhone10,6",
                "name": "iPhone",
            ],
            "_t": 2,
        ]
        #expect(try OPACK.decode(OPACK.encode(value)) == value)
    }

    @Test func rejectsGarbage() {
        #expect(throws: OPACK.DecodeError.self) { try OPACK.decode(bytes(0x00)) }
        #expect(throws: OPACK.DecodeError.self) { try OPACK.decode(bytes(0x43, 0x61)) }
        #expect(throws: OPACK.DecodeError.self) { try OPACK.decode(bytes(0xDF, 0x08)) }
        #expect(throws: OPACK.DecodeError.self) { try OPACK.decode(bytes(0xA3)) }
    }
}

@Suite struct TLV8Tests {
    @Test func shortValues() throws {
        let encoded = TLV8.encode([(.method, bytes(0x00)), (.seqNo, bytes(0x01))])
        #expect(encoded == bytes(0x00, 0x01, 0x00, 0x06, 0x01, 0x01))
        let decoded = try TLV8.decode(encoded)
        #expect(decoded[.method] == bytes(0x00))
        #expect(decoded[.seqNo] == bytes(0x01))
    }

    @Test func longValuesAreFragmented() throws {
        let key = Data((0..<384).map { UInt8($0 & 0xFF) })
        let encoded = TLV8.encode([(.publicKey, key), (.seqNo, bytes(0x03))])
        #expect(encoded.count == 2 + 255 + 2 + 129 + 3)
        #expect(encoded[0] == 0x03 && encoded[1] == 255)
        #expect(encoded[257] == 0x03 && encoded[258] == 129)
        let decoded = try TLV8.decode(encoded)
        #expect(decoded[.publicKey] == key)
        #expect(decoded[.seqNo] == bytes(0x03))
    }

    @Test func truncatedInputThrows() {
        #expect(throws: AppleTVError.self) { try TLV8.decode(bytes(0x03, 0x05, 0x01)) }
    }
}

@Suite struct BinaryPlistTests {
    @Test func rtiPayloadIsAValidKeyedArchive() throws {
        let uuid = Data((0..<16).map { UInt8($0) })
        for payload in [RTI.clearPayload(session: uuid), RTI.insertPayload(session: uuid, text: "Hello wörld")] {
            var format = PropertyListSerialization.PropertyListFormat.xml
            let object = try PropertyListSerialization.propertyList(from: payload, options: [], format: &format)
            #expect(format == .binary)
            let dict = try #require(object as? [String: Any])
            #expect(dict["$archiver"] as? String == "RTIKeyedArchiver")
            #expect((dict["$objects"] as? [Any])?.count == 8)
        }
        let decoded = try BinaryPlist.decode(RTI.insertPayload(session: uuid, text: "Hello wörld"))
        #expect(RTI.property(decoded, ["textOperations", "keyboardOutput", "insertionText"]) == .string("Hello wörld"))
        #expect(RTI.property(decoded, ["textOperations", "targetSessionUUID", "NS.uuidbytes"]) == .data(uuid))
    }

    @Test func parsesTextInputSession() throws {
        let uuid = Data(repeating: 0xAB, count: 16)
        let archive = BinaryPlist.encode(.dict([
            ("$version", .int(100000)),
            ("$archiver", .string("RTIKeyedArchiver")),
            ("$top", .dict([("sessionUUID", .uid(1)), ("documentState", .uid(2))])),
            ("$objects", .array([
                .string("$null"),
                .data(uuid),
                .dict([("docSt", .uid(3))]),
                .dict([("contextBeforeInput", .uid(4)), ("contextAfterInput", .uid(5))]),
                .string("Star "),
                .string("Wars"),
            ])),
        ]))
        #expect(RTI.parseSession(archive) == RTI.Session(uuid: uuid, text: "Star Wars"))
    }

    @Test func foundationWrittenPlistDecodes() throws {
        let source: [String: Any] = ["n": 42, "s": "abc", "u": "ü", "d": Data([1, 2]), "a": [true, 1.5]]
        let data = try PropertyListSerialization.data(fromPropertyList: source, format: .binary, options: 0)
        let decoded = try BinaryPlist.decode(data)
        #expect(decoded["n"] == .int(42))
        #expect(decoded["s"] == .string("abc"))
        #expect(decoded["u"] == .string("ü"))
        #expect(decoded["d"] == .data(Data([1, 2])))
        #expect(decoded["a"] == .array([.bool(true), .real(1.5)]))
    }
}

@Suite struct DiscoveryTests {
    @Test func appleTVUsesMediaRemoteID() {
        let txt = ["rpMac": "1", "rpHN": "fad1075737c9", "rpFl": "0x367A2", "rpMd": "AppleTV14,1", "rpVr": "715.2",
                   "rpBA": "34:8C:AB:19:9A:4F", "rpMRtID": "D0C04375-18A2-4511-9CC5-477F227C1C7B"]
        let advert = CompanionBrowser.advert(name: "Living Room", txt: txt)
        #expect(advert == .init(name: "Living Room", id: "D0C04375-18A2-4511-9CC5-477F227C1C7B", model: "AppleTV14,1"))
    }

    @Test func macsAreSkipped() {
        let txt = ["rpBA": "36:0A:04:20:94:C3", "rpAD": "8e17ad8c3115", "rpFl": "0x20040", "rpHN": "e779d82cad53",
                   "rpMac": "1", "rpVr": "715.2"]
        #expect(CompanionBrowser.advert(name: "MacBook Pro", txt: txt) == nil)
    }
}
