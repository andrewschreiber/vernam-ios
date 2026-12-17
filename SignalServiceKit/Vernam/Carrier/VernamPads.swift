//
// Copyright 2026 Vernam contributors
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
public import VernamFfi

/// Open pads, kept open for the process (opening decrypts the state file). The FFI serializes
/// calls on one pad, so one shared object per pad is safe.
///
/// One handle per pad directory: vernam-otp holds an exclusive lock on `pad.lock` for the life
/// of each open `VernamPad`, so a second open of the same directory fails at once (`Io`). The
/// open is atomic per directory here (the cache check and `VernamPad.open` run under one lock),
/// so two threads never race to open one pad. Main app only (`VernamStorage`).
public enum VernamPads {
    private static let cache = AtomicValue<[String: VernamPad]>([:], lock: .init())
    /// One lock per pad directory name, held across the cache check and the open.
    private static let openLocks = AtomicValue<[String: NSLock]>([:], lock: .init())

    /// The reason of the `Io` error `open` throws when another handle holds the pad: retryable
    /// (`isTemporary`), the envelope or the send waits until that handle is released.
    static let busyReason = "pad busy: open in another handle"

    public static func open(_ link: VernamPadLink) throws -> VernamPad {
        guard CurrentAppContext().isMainApp else {
            throw VernamStorageError(reason: "pads open only in the main app")
        }
        VernamStorage.migratePadsIfNeeded()
        let name = link.padDirectory
        let lock = openLocks.update { locks in
            if let existing = locks[name] { return existing }
            let created = NSLock()
            locks[name] = created
            return created
        }
        lock.lock()
        defer { lock.unlock() }
        if let pad = cache.get()[name] {
            return pad
        }
        let dir = VernamStorage.padsDirectory.appendingPathComponent(name, isDirectory: true)
        let pad: VernamPad
        do {
            pad = try VernamPad.open(dir: dir.path, vault: VernamKeyVault.shared)
        } catch let error as PadError {
            throw isLockBusy(error) ? PadError.Io(reason: busyReason) : error
        }
        cache.update { $0[name] = pad }
        // A burn found on open shows only in this object (`rollbackDetected`): record it now.
        _ = noteSendingStopped(pad, link: link)
        return pad
    }

    /// vernam-otp's refusal of a second handle on a locked pad directory (`store.rs`, `lock`).
    static func isLockBusy(_ error: PadError) -> Bool {
        guard case .Io(let reason) = error else { return false }
        return reason.contains("already open in another handle")
    }

    /// Keeps a pad that `PendingPad.confirm()` just returned (it is already open).
    public static func adopt(_ pad: VernamPad, padDirectory: String) {
        cache.update { $0[padDirectory] = pad }
    }

    /// The reason of a send refused because this copy burned sending (SPEC-v0 2.8).
    static let stoppedSendingReason = "Pad stopped sending"

    /// True when this copy of the chat's pad burned sending after a rollback (SPEC-v0 2.8,
    /// "Burn instead of skip"): it can still receive, but every send fails. Make a new pad.
    public static func sendingStopped(_ link: VernamPadLink) -> Bool {
        if link.sendingStopped == true { return true }
        guard let pad = try? open(link) else { return false }
        return noteSendingStopped(pad, link: link)
    }

    /// A burned copy has a rollback this session and nothing left to send: no keystream in
    /// any of its own regions (the control region too) and no reserve slab. A rollback skip
    /// keeps control pad for its `EPOCH`s, and may empty only the bulk region.
    @discardableResult
    static func noteSendingStopped(_ pad: VernamPad, link: VernamPadLink) -> Bool {
        if link.sendingStopped == true { return true }
        guard
            (try? pad.info())?.rollbackDetected == true,
            let budget = try? pad.budget(),
            budget.ownedSlabs == 0,
            budget.regions.allSatisfy({ !$0.mine || $0.region == .reserve || $0.remaining == 0 })
        else {
            return false
        }
        do {
            try VernamPadRegistry.markSendingStopped(padDirectory: link.padDirectory)
        } catch {
            Logger.warn("Vernam: stopped-sending state not saved: \(error)")
        }
        return true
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
