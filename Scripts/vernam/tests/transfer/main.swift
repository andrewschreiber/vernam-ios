//
// Copyright 2026 Vernam contributors
// SPDX-License-Identifier: AGPL-3.0-only
//
// Checks for VernamOpticalPlan (SPEC-v0 5.13 sizing). Run by Scripts/vernam/test-transfer.sh;
// no app build.

import Foundation

var failures = 0
func check(_ ok: Bool, _ name: String) {
    print(ok ? "ok   \(name)" : "FAIL \(name)")
    if !ok { failures += 1 }
}

// The core's numbers at 539ac4b: 8 530 pad bytes per frame, a source holds a quarter more.
let frameBytes: UInt32 = 8530
let minFrames: UInt64 = (16 << 20) / UInt64(frameBytes) + 1
func sourceBytes(_ t: UInt64) -> UInt64 { t * UInt64(frameBytes) * 5 / 4 }

func frames(_ have: UInt64) -> UInt64? {
    VernamOpticalPlan.targetFrames(sourceBytes: have, minFrames: minFrames, frameBytes: frameBytes, sourceBytesFor: sourceBytes)
}

// The 16 MiB system-generator pad is too small for optical (it needs the extra quarter).
check(frames(16 << 20) == nil, "16 MiB source is under the optical minimum")
check(frames(sourceBytes(minFrames) - 1) == nil, "one byte under the minimum source is refused")
check(frames(sourceBytes(minFrames)) == minFrames, "the minimum source gives the minimum pad")
// In between: the largest t that fits, and t + 1 does not.
let mid = sourceBytes(3000) + 100
if let t = frames(mid) {
    check(sourceBytes(t) <= mid && sourceBytes(t + 1) > mid, "largest frame count that fits (\(t))")
} else {
    check(false, "a 3000-frame source gives a pad")
}
// A huge source is cut to 256 MiB of pad.
let cap = VernamOpticalPlan.maxPadBytes / UInt64(frameBytes)
check(frames(1 << 40) == cap, "a 1 TiB source is cut to the 256 MiB cap")

check(VernamOpticalPlan.integerScale(imagePixels: 1116, screenPixels: 1125) == 1, "frame near the screen width: scale 1")
check(VernamOpticalPlan.integerScale(imagePixels: 360, screenPixels: 1125) == 3, "small control frame: whole-number scale 3")
check(VernamOpticalPlan.integerScale(imagePixels: 1200, screenPixels: 1125) == 1, "frame wider than the screen: never under 1")

if failures > 0 {
    print("\(failures) failed")
    exit(1)
}
print("transfer: ok")
