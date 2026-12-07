//
// Copyright 2026 Vernam contributors
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation

/// The SPEC-v0 3 carrier at the byte level: `DataMessage` field 22094 (wire type 2) holds one
/// VENV1 envelope. Foundation only, so `Scripts/vernam/test-carrier.sh` can compile and run it
/// without the app (see docs/carrier-decision.md in the vernam repo).
public enum VernamCarrierWire {
    /// `DataMessage.vernamEnvelope`. Far above Signal's highest `DataMessage` field (29) and
    /// outside the reserved range 19000-19999.
    public static let fieldNumber: UInt64 = 22094
    static let wireTypeLengthDelimited: UInt64 = 2

    /// The constant body every client shows for a Vernam text message.
    public static let stubBody = "🔒 Vernam message"

    /// The attachment carrier (docs/carrier-decision.md 3): every `B_*` envelope goes as one
    /// attachment with this content type and file name. It is recognized by the content type alone.
    public static let attachmentContentType = "application/vnd.vernam.otp"
    public static let attachmentFileName = "vernam.bin"

    public enum Lookup: Equatable {
        case absent
        case envelope(Data)
        /// Field 22094 more than once, with another wire type, or unparsable unknown bytes.
        case invalid(String)
    }

    /// `tag(22094, 2) || varint(len) || envelope`, appended to a serialized protobuf message.
    /// Protobuf parsing merges concatenated bytes, so the result parses as the same message plus
    /// one unknown field.
    public static func appendField(_ envelope: Data, to message: Data) -> Data {
        var out = message
        appendVarint((fieldNumber << 3) | wireTypeLengthDelimited, to: &out)
        appendVarint(UInt64(envelope.count), to: &out)
        out.append(envelope)
        return out
    }

    /// Finds field 22094 in a message's unknown-field bytes (SwiftProtobuf `UnknownStorage.data`:
    /// the raw tag/value records of every field the generated code does not know).
    public static func lookup(unknownFields data: Data?) -> Lookup {
        guard let data, !data.isEmpty else { return .absent }
        let bytes = [UInt8](data)
        var i = 0
        var found: Data?
        while i < bytes.count {
            guard let tag = readVarint(bytes, &i) else { return .invalid("truncated tag") }
            let field = tag >> 3
            let wireType = tag & 7
            if field == fieldNumber, wireType != wireTypeLengthDelimited {
                return .invalid("field \(fieldNumber) has wire type \(wireType)")
            }
            switch wireType {
            case 0:
                guard readVarint(bytes, &i) != nil else { return .invalid("truncated varint") }
            case 1:
                guard bytes.count - i >= 8 else { return .invalid("truncated fixed64") }
                i += 8
            case 2:
                guard let len = readVarint(bytes, &i), len <= UInt64(bytes.count - i) else {
                    return .invalid("truncated length-delimited field")
                }
                let end = i + Int(len)
                if field == fieldNumber {
                    if found != nil { return .invalid("field \(fieldNumber) appears more than once") }
                    found = Data(bytes[i..<end])
                }
                i = end
            case 5:
                guard bytes.count - i >= 4 else { return .invalid("truncated fixed32") }
                i += 4
            default:
                // Groups (3, 4) are not used by Signal's protos; refuse rather than guess.
                return .invalid("unsupported wire type \(wireType)")
            }
        }
        return found.map { .envelope($0) } ?? .absent
    }

    /// VENV1 header (SPEC-v0 2.4): `v u8 | pad_tag [8] | region u8 | epoch u32 | offset u64 |
    /// bucket u8 | ...`. The bucket byte is at offset 22; 0x40 is the control bucket (2.5).
    static let bucketOffset = 22
    static let controlBucket: UInt8 = 0x40
    static let minimumEnvelopeLength = 31 + 16

    /// True for a control envelope (`ACK`, `GIFT`, `EPOCH`, `LOW`, `RETIRE`). Read from the
    /// clear header, so the receiver can route it without the pad. Not authenticated: a forged
    /// header only changes where the envelope waits; the MAC still decides.
    public static func isControlEnvelope(_ envelope: Data) -> Bool {
        guard envelope.count >= minimumEnvelopeLength else { return false }
        let start = envelope.startIndex
        return envelope[start] == 1 && envelope[start + bucketOffset] == controlBucket
    }

    /// The identity of an envelope: `pad_tag`, region and counter from the clear header
    /// (SPEC-v0 2.4; the counter is a little-endian u64 at 23, or at 25 after a bulk bucket's
    /// u16 `k`). One pad range has one such id, so a kept copy of an opened message is matched
    /// to its envelope by it (STATUS gap 4). Nil for a header too short or of another version.
    public static func envelopeId(_ header: Data) -> String? {
        let bytes = [UInt8](header.prefix(33))
        guard bytes.count >= 31, bytes[0] == 1 else { return nil }
        let counterAt = bytes[bucketOffset] == bulkBucket ? 25 : 23
        guard bytes.count >= counterAt + 8 else { return nil }
        var counter: UInt64 = 0
        for i in 0..<8 {
            counter |= UInt64(bytes[counterAt + i]) << (8 * UInt64(i))
        }
        let tag = bytes[1..<9].map { String(format: "%02x", $0) }.joined()
        return "\(tag)-\(bytes[9])-\(counter)"
    }

    static let bulkBucket: UInt8 = 0x80

    // MARK: Varints

    static func appendVarint(_ value: UInt64, to out: inout Data) {
        var v = value
        while v >= 0x80 {
            out.append(UInt8(v & 0x7f) | 0x80)
            v >>= 7
        }
        out.append(UInt8(v))
    }

    static func readVarint(_ bytes: [UInt8], _ i: inout Int) -> UInt64? {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while i < bytes.count, shift < 64 {
            let b = bytes[i]
            i += 1
            result |= UInt64(b & 0x7f) << shift
            if b & 0x80 == 0 { return result }
            shift += 7
        }
        return nil
    }
}
