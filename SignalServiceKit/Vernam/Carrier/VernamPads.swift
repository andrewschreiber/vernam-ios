//
// Copyright 2026 Vernam contributors
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
public import VernamFfi

/// Open pads, kept open for the process (opening decrypts the state file). The FFI serializes
/// calls on one pad, so one shared object per pad is safe.
public enum VernamPads {
    private static let cache = AtomicValue<[String: VernamPad]>([:], lock: .init())

    public static func open(_ link: VernamPadLink) throws -> VernamPad {
        if let pad = cache.get()[link.padDirectory] {
            return pad
        }
        let dir = VernamStorage.padsDirectory.appendingPathComponent(link.padDirectory, isDirectory: true)
        let pad = try VernamPad.open(dir: dir.path, vault: VernamKeyVault.shared)
        return cache.update { pads in
            if let existing = pads[link.padDirectory] { return existing }
            pads[link.padDirectory] = pad
            return pad
        }
    }

    /// Keeps a pad that `PendingPad.confirm()` just returned (it is already open).
    public static func adopt(_ pad: VernamPad, padDirectory: String) {
        cache.update { $0[padDirectory] = pad }
    }

    /// Drops a pad after `Closed` or `Internal` ("reopen the pad").
    public static func evict(padDirectory: String) {
        cache.update { $0[padDirectory] = nil }
    }

    /// Errors that may pass: the Keychain is locked (`WhenUnlockedThisDeviceOnly`) or a file is
    /// busy. The envelope waits for the next run.
    static func isTemporary(_ error: PadError) -> Bool {
        switch error {
        case .Vault, .Io, .Closed, .Internal: return true
        default: return false
        }
    }

    static func sendReason(for error: PadError) -> String {
        switch error {
        case .PadExhausted: return "pad used up"
        case .MessageTooLarge: return "text too long"
        case .Retired: return "pad retired"
        case .Revoked: return "this device's pad share was revoked"
        case .Vault, .Io, .Closed, .Internal: return temporarySendReason
        default: return "pad error"
        }
    }

    /// The reason of a send that failed on a temporary error (`isTemporary`). Only this reason
    /// makes a failed label retryable: Resend seals the text again (`VernamOutgoing.checkSendable`).
    static let temporarySendReason = "pad locked, unlock and resend"

    /// The short reason shown on a received message the pad could not open (SPEC-v0 2.7).
    static func receiveReason(for error: PadError) -> String {
        switch error {
        case .UnknownPad: return "no pad on this device"
        case .Replay: return "already opened (replay)"
        case .AuthFailed(let failures, let burned):
            return burned ? "forged or damaged, pad range burned" : "failed authentication (\(failures)/16)"
        case .StaleEpoch: return "old pad epoch"
        case .NotPeerRegion, .OutOfRange, .Format: return "malformed envelope"
        case .ChunkShredded: return "pad bytes already destroyed"
        case .Retired: return "pad retired"
        // SPEC-v0 2.10: after a `REVOKE`, from the unlinked device's part of the pad.
        case .Revoked: return "sent from an unlinked device"
        case .Dropped: return "unreadable content"
        case .Corrupt: return "pad storage damaged"
        case .NoState: return "pad state missing"
        default: return "pad error"
        }
    }
}
