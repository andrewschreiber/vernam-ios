//
// Copyright 2026 Vernam contributors
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
public import VernamFfi

/// The main app's launch hook for the pad layer (called from `AppLifecycleManager`).
///
/// iOS has no rollback-resistant counter (`VernamKeyVault`), so a restored pad state is found
/// through the peer's `ACK` (SPEC-v0 2.8, "Rollback"). Both sides therefore send an `ACK` for
/// every peer region on each launch: the peer then learns quickly when its own state went
/// back. `launchAcks(for:)` builds those envelopes; `VernamInbox` sends them.
public enum VernamLaunch {
    private static let state = AtomicValue<Set<String>>([], lock: .init())

    /// Prepares storage and marks every stored pad as due for a launch `ACK`, once the app is
    /// active.
    public static func didFinishLaunching() {
        // Pads of builds before 2026-12-16 move out of the App Group container before anything
        // opens one (renames only: no file content is read, so a locked phone is fine).
        VernamStorage.migratePadsIfNeeded()
        // `.complete` files cannot be touched while the phone is locked (a background launch),
        // so wait until the app is active.
        CurrentAppContext().runNowOrWhenMainAppIsActive {
            prepareAndMarkDue()
            VernamInbox.scheduleProcessing()
        }
        // Envelopes the NSE stored while the app was in the background wait for the next time
        // the app is active (pad keys need an unlocked phone).
        NotificationCenter.default.addObserver(
            forName: .OWSApplicationDidBecomeActive,
            object: nil,
            queue: nil,
        ) { _ in
            VernamInbox.scheduleProcessing()
        }
    }

    private static func prepareAndMarkDue() {
        do {
            try VernamStorage.prepare()
        } catch {
            Logger.warn("Vernam: storage not prepared: \(error)")
            return
        }
        let due = Set(VernamStorage.padDirectories().map(\.lastPathComponent))
        state.set(due)
        if !due.isEmpty {
            Logger.info("Vernam: \(due.count) pad(s) due for a launch ACK")
        }
    }

    /// Pad directory names still due for their launch `ACK`. `VernamInbox` reads this on its
    /// queue, sends `launchAcks(for:)` for each linked pad, then calls `markAcked`.
    public static func padsDueForLaunchAck() -> Set<String> {
        state.get()
    }

    public static func markAcked(padDirectoryName: String) {
        state.update { $0.remove(padDirectoryName) }
    }

    /// The launch envelopes of one pad: every due control (`EPOCH` or `SUBEPOCH` after a
    /// counter-detected rollback, unsent `GIFT`s, a due `LOW`, queued `SPLIT`/`REVOKE`), and one
    /// `ACK` per peer lane received from (`encryptAcks`: each unsplit region, each entry of a
    /// split region, each peer slab; SPEC-v0 2.10). The `ACK`s go to the peer only; the
    /// controls also reach my own linked devices. Each ACK spends one control block of my pad:
    /// call this once per launch, not per retry.
    public static func launchAcks(for pad: VernamPad) throws -> (controls: [Data], acks: [Data]) {
        let controls = try pad.takeDueControls()
        return (controls, try pad.encryptAcks())
    }
}
