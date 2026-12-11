import Foundation

enum RtpParseError: Error, Equatable {
    case truncatedHeader(actual: Int, expected: Int)
    case unsupportedVersion(UInt8)
    case truncatedExtension(actual: Int, expected: Int)
    case invalidPadding(padding: Int, available: Int)
}

struct RtpHeaderExtension: Equatable, Sendable {
    let profileID: UInt16
    let data: Data
}

/// RFC 3550 RTP packet with rolling 64-bit sequence number tracking for the
/// jitter buffer.
struct RtpPacket: Comparable, Sendable {
    private static let fixedHeaderSize = 12
    private static let extensionHeaderSize = 4

    static func < (lhs: RtpPacket, rhs: RtpPacket) -> Bool {
        lhs.sequenceNumber > rhs.sequenceNumber
    }

    static func == (lhs: RtpPacket, rhs: RtpPacket) -> Bool {
        lhs.sequenceNumber == rhs.sequenceNumber
    }

    let marker: Bool
    let payloadType: UInt8
    let unwrappedSequenceNumber: UInt16
    let timestamp: UInt32
    let ssrc: UInt32
    let csrcs: [UInt32]
    let headerExtension: RtpHeaderExtension?
    let payload: Data
    let receivedAt: UInt64
    var sequenceNumber: Int64

    var validOpus: Bool {
        Int(payloadType) == globalRTPPayloadType
    }

    /// Updates `sequenceNumber` to account for 16-bit wrapping and returns the
    /// new rolling sequence number.
    mutating func updateWithRollingSequenceNumber(_ rollingSequenceNumber: Int64?) -> Int64 {
        var rls = rollingSequenceNumber ?? Int64(unwrappedSequenceNumber)
        let wrappedSeq = Int64(unwrappedSequenceNumber)
        // 16-bit RTP sequence numbers cycle through 65536 distinct values,
        // not 65535. The previous `% UInt16.max` produced an off-by-one
        // every wrap, drifting unwrapped sequence numbers by 1 each lap.
        let wrappedRange = Int64(UInt16.max) + 1
        let halfRange = wrappedRange / 2
        let diff = wrappedSeq - (rls % wrappedRange)

        if diff < -halfRange {
            // Packet wrapped forward (rls % range was high, packet seq is low).
            rls += diff + wrappedRange
        } else if diff > halfRange {
            // Heavily out-of-order: packet is from before the previous wrap.
            rls += diff - wrappedRange
        } else {
            rls += diff
        }

        sequenceNumber = rls
        return rls
    }

    init(data: Data) throws {
        // RFC 3550 section 5.1 fixed header (12 bytes):
        //  0: V(2) | P(1) | X(1) | CC(4)
        //  1: M(1) | PT(7)
        //  2..3: sequence number (big-endian)
        //  4..7: timestamp (big-endian)
        //  8..11: SSRC (big-endian)
        // 12..: CC * 4 bytes of CSRCs, optional header extension, payload, optional padding
        let parsed = try data.withUnsafeBytes { raw -> (
            marker: Bool,
            payloadType: UInt8,
            sequenceNumber: UInt16,
            timestamp: UInt32,
            ssrc: UInt32,
            csrcs: [UInt32],
            headerExtension: RtpHeaderExtension?,
            payloadRange: Range<Int>
        ) in
            let count = raw.count
            guard count >= Self.fixedHeaderSize else {
                throw RtpParseError.truncatedHeader(actual: count, expected: Self.fixedHeaderSize)
            }
            let bytes = raw.bindMemory(to: UInt8.self)

            let first = bytes[0]
            let version = first >> 6
            guard version == 2 else {
                throw RtpParseError.unsupportedVersion(version)
            }
            let hasPadding = (first & 0x20) != 0
            let hasExtension = (first & 0x10) != 0
            let csrcCount = Int(first & 0x0F)

            let second = bytes[1]
            let marker = (second & 0x80) != 0
            let payloadType = second & 0x7F

            let seq = UInt16(bytes[2]) << 8 | UInt16(bytes[3])
            let ts = UInt32(bytes[4]) << 24 | UInt32(bytes[5]) << 16 | UInt32(bytes[6]) << 8 | UInt32(bytes[7])
            let ssrc = UInt32(bytes[8]) << 24 | UInt32(bytes[9]) << 16 | UInt32(bytes[10]) << 8 | UInt32(bytes[11])

            var offset = Self.fixedHeaderSize
            let csrcBytes = csrcCount * 4
            guard count >= offset + csrcBytes else {
                throw RtpParseError.truncatedHeader(actual: count, expected: offset + csrcBytes)
            }
            var csrcs: [UInt32] = []
            if csrcCount > 0 {
                csrcs.reserveCapacity(csrcCount)
                for i in 0 ..< csrcCount {
                    let base = offset + i * 4
                    let id = UInt32(bytes[base]) << 24
                        | UInt32(bytes[base + 1]) << 16
                        | UInt32(bytes[base + 2]) << 8
                        | UInt32(bytes[base + 3])
                    csrcs.append(id)
                }
                offset += csrcBytes
            }

            let headerExtension: RtpHeaderExtension?
            if hasExtension {
                guard count >= offset + Self.extensionHeaderSize else {
                    throw RtpParseError.truncatedExtension(actual: count - offset, expected: Self.extensionHeaderSize)
                }
                let profileID = UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1])
                let wordCount = Int(UInt16(bytes[offset + 2]) << 8 | UInt16(bytes[offset + 3]))
                let bodyLength = wordCount * 4
                let totalExtLength = Self.extensionHeaderSize + bodyLength
                guard count >= offset + totalExtLength else {
                    throw RtpParseError.truncatedExtension(actual: count - offset, expected: totalExtLength)
                }
                let bodyStart = offset + Self.extensionHeaderSize
                let extData = Data(bytes[bodyStart ..< bodyStart + bodyLength])
                headerExtension = RtpHeaderExtension(profileID: profileID, data: extData)
                offset += totalExtLength
            } else {
                headerExtension = nil
            }

            let available = count - offset
            let payloadEnd: Int
            if hasPadding {
                guard available >= 1 else {
                    throw RtpParseError.invalidPadding(padding: 0, available: available)
                }
                let paddingLength = Int(bytes[count - 1])
                guard paddingLength >= 1, paddingLength <= available else {
                    throw RtpParseError.invalidPadding(padding: paddingLength, available: available)
                }
                payloadEnd = count - paddingLength
            } else {
                payloadEnd = count
            }

            return (marker, payloadType, seq, ts, ssrc, csrcs, headerExtension, offset ..< payloadEnd)
        }

        marker = parsed.marker
        payloadType = parsed.payloadType
        unwrappedSequenceNumber = parsed.sequenceNumber
        timestamp = parsed.timestamp
        ssrc = parsed.ssrc
        csrcs = parsed.csrcs
        headerExtension = parsed.headerExtension
        let start = data.startIndex
        payload = Data(data[(start + parsed.payloadRange.lowerBound) ..< (start + parsed.payloadRange.upperBound)])
        receivedAt = mach_absolute_time()
        sequenceNumber = Int64(parsed.sequenceNumber)
    }
}
