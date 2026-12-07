//
// Copyright 2026 Vernam contributors
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
import VernamFfi

/// Automatic control envelopes (SPEC-v0 2.8, STATUS gap 6): after every pad send and receive,
/// and on launch, the core decides (`controlsPending`) and hands over every due envelope
/// (`takeDueControls`: queued `EPOCH`/`GIFT`/`SPLIT`/`REVOKE`/`SUBEPOCH`, then a `LOW` for each
/// region that runs low). They go out as transient inline messages (`VernamControlMessage`), to
/// the peer and, once the pad has a linked device, to my own devices (SPEC-v0 2.10). A
/// `RELEASE` from my linked device queues its `REVOKE`s here.
///
/// Main app only, on the inbox queue (serial with `VernamInbox.processPending`). Nothing is
/// taken while this device is not registered: a taken envelope has spent pad, and an unsent
/// `LOW` would not be offered again until the region halves.
public enum VernamControls {
    /// After a send or a receive in the chat with `peerAci`.
    public static func schedule(peerAci: String) {
        guard CurrentAppContext().isMainApp else { return }
        VernamInbox.queue.async {
            guard let link = try? VernamPadRegistry.link(forPeerAci: peerAci) else { return }
            flush(link)
        }
    }

    /// Call on the inbox queue.
    static func flush(_ link: VernamPadLink) {
        let db = SSKEnvironment.shared.databaseStorageRef
        let isRegistered = db.read { DependenciesBridge.shared.tsAccountManager.registrationState(tx: $0).isRegistered }
        guard isRegistered else { return }
        let backgroundTask = OWSBackgroundTask(label: "VernamControls.flush")
        defer { backgroundTask.end() }
        do {
            let pad = try VernamPads.open(link)
            guard try pad.controlsPending() else { return }
            for status in try pad.lowStatus() where status.low {
                Logger.info("Vernam: pad region \(status.region) low: \(status.messagesLeft) messages left (due: \(status.due))")
            }
            let envelopes = try pad.takeDueControls()
            guard !envelopes.isEmpty else { return }
            let toOwnDevices = VernamControlMessage.reachesOwnDevices(pad)
            db.write { tx in
                _ = VernamControlMessage.send(envelopes, toPeerAci: link.peerAci, toOwnDevices: toOwnDevices, tx: tx)
            }
        } catch {
            Logger.warn("Vernam: due controls not sent: \(error)")
        }
    }
}
