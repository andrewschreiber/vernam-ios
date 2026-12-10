//
// Copyright 2026 Vernam contributors
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation

/// Sizing for an optical transfer (SPEC-v0 5.13). Foundation only, so
/// `Scripts/vernam/test-transfer.sh` compiles it without the app.
public enum VernamOpticalPlan {
    /// Research 19 targets 16-256 MiB. A larger source is cut to this many pad bytes: every
    /// frame is shown once, so a bigger pad only makes the phones sit longer in the box.
    public static let maxPadBytes: UInt64 = 256 << 20

    /// The largest pad, in frames, that a source of `sourceBytes` can carry: the most frames
    /// `t` with `sourceBytesFor(t) <= sourceBytes`, at most `maxPadBytes / frameBytes` (but
    /// never under `minFrames`). Nil when even `minFrames` needs more bytes than the source
    /// holds (the 16 MiB minimum, `opticalMinFrames()`).
    public static func targetFrames(
        sourceBytes: UInt64,
        minFrames: UInt64,
        frameBytes: UInt32,
        sourceBytesFor: (UInt64) -> UInt64,
    ) -> UInt64? {
        guard minFrames > 0, frameBytes > 0, sourceBytesFor(minFrames) <= sourceBytes else { return nil }
        let cap = max(minFrames, maxPadBytes / UInt64(frameBytes))
        if sourceBytesFor(cap) <= sourceBytes { return cap }
        // sourceBytesFor is increasing: the answer is in [minFrames, cap).
        var low = minFrames
        var high = cap
        while high - low > 1 {
            let mid = low + (high - low) / 2
            if sourceBytesFor(mid) <= sourceBytes { low = mid } else { high = mid }
        }
        return low
    }

    /// The integer factor that scales a frame of `imagePixels` to fit `screenPixels`: the core
    /// asks for nearest-neighbour scaling by a whole number only (crates/vernam-ffi README).
    public static func integerScale(imagePixels: UInt32, screenPixels: Int) -> Int {
        guard imagePixels > 0, screenPixels > 0 else { return 1 }
        return max(1, screenPixels / Int(imagePixels))
    }

    /// Seconds to show `frames` data frames at `framesPerSecond`, plus the quarter of extra
    /// frames a source holds for frames the camera misses. For the "about N minutes" note.
    public static func estimatedSeconds(frames: UInt64, framesPerSecond: Double) -> Double {
        guard framesPerSecond > 0 else { return 0 }
        return Double(frames) * 1.25 / framesPerSecond
    }
}
