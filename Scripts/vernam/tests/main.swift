//
// Copyright 2026 Vernam contributors
// SPDX-License-Identifier: AGPL-3.0-only
//
// Contract checks for the SPEC-v0 3 carrier bytes (VernamCarrierWire). Run by
// Scripts/vernam/test-carrier.sh; no app build.

import Foundation

var failures = 0
func check(_ ok: Bool, _ name: String) {
    if ok {
        print("ok   \(name)")
    } else {
        print("FAIL \(name)")
        failures += 1
    }
}

/// A plausible serialized DataMessage: body (1, "hi"), timestamp (7, varint), a fixed64 (99)
/// and a fixed32 (98) to exercise every wire type the parser skips.
func sampleMessage() -> Data {
    var d = Data([0x0A, 0x02, 0x68, 0x69])          // field 1, wire 2, "hi"
    d.append(contentsOf: [0x38, 0xE8, 0x07])         // field 7, wire 0, 1000
    d.append(contentsOf: [0x99, 0x06] + [UInt8](repeating: 1, count: 8)) // field 99, wire 1
    d.append(contentsOf: [0x95, 0x06] + [UInt8](repeating: 2, count: 4)) // field 98, wire 5
    return d
}

func envelope(bucket: UInt8, ctLen: Int) -> Data {
    var e = Data([1])                                // v
    e.append(Data(repeating: 0xAB, count: 8))        // pad_tag
    e.append(5)                                      // region
    e.append(Data(repeating: 0, count: 4 + 8))       // epoch, offset
    e.append(bucket)                                 // bucket (offset 22)
    e.append(Data(repeating: 0, count: 8))           // counter
    e.append(Data(repeating: 0x5A, count: ctLen + 16)) // ct + tag
    return e
}

// 1. The tag bytes are part of the wire contract with the Android fork: field 22094, wire 2.
let small = envelope(bucket: 0, ctLen: 256)
let wrapped = VernamCarrierWire.appendField(small, to: sampleMessage())
let suffix = [UInt8](wrapped.dropFirst(sampleMessage().count).prefix(3))
check(suffix == [0xF2, 0xE4, 0x0A], "tag(22094, 2) encodes as F2 E4 0A")

// 2. Round trip through a message that has known and unknown fields of every wire type.
check(VernamCarrierWire.lookup(unknownFields: wrapped) == .envelope(small), "wrap then lookup returns the envelope")

// 3. The largest text bucket (16384) needs a 3-byte length varint.
let big = envelope(bucket: 3, ctLen: 16384)
check(
    VernamCarrierWire.lookup(unknownFields: VernamCarrierWire.appendField(big, to: Data())) == .envelope(big),
    "16 KiB envelope round trip",
)

// 4. Absent.
check(VernamCarrierWire.lookup(unknownFields: nil) == .absent, "nil unknown fields: absent")
check(VernamCarrierWire.lookup(unknownFields: Data()) == .absent, "empty unknown fields: absent")
check(VernamCarrierWire.lookup(unknownFields: sampleMessage()) == .absent, "other fields only: absent")

// 5. SPEC-v0 3: more than one occurrence is rejected.
let twice = VernamCarrierWire.appendField(small, to: wrapped)
if case .invalid = VernamCarrierWire.lookup(unknownFields: twice) {
    check(true, "field twice: invalid")
} else {
    check(false, "field twice: invalid")
}

// 6. Field 22094 with another wire type is rejected, not skipped.
var wrongType = Data()
VernamCarrierWire.appendVarint((22094 << 3) | 0, to: &wrongType)
VernamCarrierWire.appendVarint(5, to: &wrongType)
if case .invalid = VernamCarrierWire.lookup(unknownFields: wrongType) {
    check(true, "field 22094 as varint: invalid")
} else {
    check(false, "field 22094 as varint: invalid")
}

// 7. A truncated length is rejected (no read past the end).
if case .invalid = VernamCarrierWire.lookup(unknownFields: wrapped.dropLast(1)) {
    check(true, "truncated envelope: invalid")
} else {
    check(false, "truncated envelope: invalid")
}

// 8. Routing: control bucket 0x40 at header offset 22, version 1.
check(VernamCarrierWire.isControlEnvelope(envelope(bucket: 0x40, ctLen: 64)), "control bucket routes as control")
check(!VernamCarrierWire.isControlEnvelope(small), "text bucket routes as text")
check(!VernamCarrierWire.isControlEnvelope(Data(envelope(bucket: 0x40, ctLen: 64).prefix(30))), "short envelope is not control")
// A sliced Data (non-zero startIndex) must index from its own start.
let sliced = (Data([0xFF]) + envelope(bucket: 0x40, ctLen: 64)).dropFirst()
check(VernamCarrierWire.isControlEnvelope(sliced), "control check on a Data slice")

// 9. Envelope id (STATUS gap 4): pad_tag, region, counter; the bulk counter sits after k.
var textEnv = envelope(bucket: 0, ctLen: 256)
textEnv.replaceSubrange(23..<31, with: [7, 1, 0, 0, 0, 0, 0, 0])
check(VernamCarrierWire.envelopeId(textEnv) == "abababababababab-5-263", "text envelope id")
var bulkHead = envelope(bucket: 0x80, ctLen: 0).prefix(23)
bulkHead.append(contentsOf: [1, 0, 9, 0, 0, 0, 0, 0, 0, 0])
check(VernamCarrierWire.envelopeId(bulkHead) == "abababababababab-5-9", "bulk envelope id reads the counter at 25")
check(VernamCarrierWire.envelopeId(Data(textEnv.prefix(30))) == nil, "short header: no id")

if failures > 0 {
    print("\(failures) failure(s)")
    exit(1)
}
print("all carrier checks passed")
