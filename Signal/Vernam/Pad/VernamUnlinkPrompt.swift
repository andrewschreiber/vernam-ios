//
// Copyright 2026 Vernam contributors
// SPDX-License-Identifier: AGPL-3.0-only
//

import SignalServiceKit
import SignalUI

/// After Signal unlinked a device (Settings > Linked devices, a `// VERNAM:` hook in
/// `LinkedDevicesViewModel.unlinkDevice`): if that device holds pad shares, offer to revoke
/// them (SPEC-v0 2.10 Unlink: a lost or unresponsive device is revoked with what this phone has
/// seen from it, reclaim = 0). Not automatic: the user may unlink Signal and keep the pad.
/// Call on the main thread.
enum VernamUnlinkPrompt {
    static func offer(signalDeviceId: UInt32, deviceName: String) {
        DispatchQueue.global(qos: .userInitiated).async {
            let shares = VernamLinkedDevices.liveShares(signalDeviceId: signalDeviceId)
            guard !shares.isEmpty else { return }
            DispatchQueue.main.async { present(shares, deviceName: deviceName) }
        }
    }

    private static func present(_ shares: [VernamLinkedDevices.Share], deviceName: String) {
        guard let presenter = CurrentAppContext().frontmostViewController() else { return }
        let alert = UIAlertController(
            title: String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_DEVICES_UNLINK_TITLE_FORMAT", comment: "Title of the prompt after a linked device was unlinked in Signal while it holds pad shares. Embeds the device name."), deviceName),
            message: String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_DEVICES_UNLINK_MESSAGE_FORMAT", comment: "Message of the prompt after a linked device was unlinked in Signal. Embeds the number of chats whose pad it shares."), String(shares.count)),
            preferredStyle: .alert,
        )
        alert.addAction(UIAlertAction(title: OWSLocalizedString("VERNAM_DEVICES_UNLINK_KEEP", comment: "Button that keeps an unlinked device's pad shares."), style: .cancel))
        alert.addAction(UIAlertAction(title: OWSLocalizedString("VERNAM_DEVICES_REVOKE", comment: "Action that revokes the pad share of a linked device."), style: .destructive) { _ in
            DispatchQueue.global(qos: .userInitiated).async {
                var failed = 0
                for share in shares {
                    do {
                        try VernamLinkedDevices.revoke(peerAci: share.peerAci, device: share.device)
                    } catch {
                        Logger.warn("Vernam: pad share \(share.device) not revoked: \(error)")
                        failed += 1
                    }
                }
                guard failed > 0 else { return }
                DispatchQueue.main.async {
                    let note = UIAlertController(
                        title: "Vernam",
                        message: String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_DEVICES_UNLINK_FAILED_FORMAT", comment: "Error after some pad shares of an unlinked device could not be revoked. Embeds a number of chats."), String(failed)),
                        preferredStyle: .alert,
                    )
                    note.addAction(UIAlertAction(title: CommonStrings.okButton, style: .default))
                    CurrentAppContext().frontmostViewController()?.present(note, animated: true)
                }
            }
        })
        presenter.present(alert, animated: true)
    }
}
