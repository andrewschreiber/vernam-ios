//
// Copyright 2026 Vernam contributors
// SPDX-License-Identifier: AGPL-3.0-only
//

import SignalServiceKit
import SignalUI

extension ConversationSettingsViewController {
    /// The "One-time pad" row (a `// VERNAM:` hook in `updateTableContents`). 1:1 chats only.
    func addVernamPadItemIfNecessary(to section: OWSTableSection) {
        guard VernamPadService.peerAci(of: thread) != nil else { return }
        let thread = self.thread
        let link: VernamPadLink? = {
            guard let peerAci = VernamPadService.peerAci(of: thread) else { return nil }
            return (try? VernamPadRegistry.link(forPeerAci: peerAci)) ?? nil
        }()
        let accessoryText: String
        if link?.sendingStopped == true {
            accessoryText = OWSLocalizedString("VERNAM_PAD_STOPPED_TITLE", comment: "Title of the pad state after this device's copy stopped sending (a restored older state). Also the value of the one-time pad row in conversation settings.")
        } else if link != nil {
            accessoryText = OWSLocalizedString("VERNAM_PAD_ROW_ON", comment: "Value of the one-time pad row in conversation settings when the chat has a pad.")
        } else {
            accessoryText = OWSLocalizedString("VERNAM_PAD_ROW_OFF", comment: "Value of the one-time pad row in conversation settings when the chat has no pad.")
        }
        section.add(.disclosureItem(
            icon: .settingsPrivacy,
            withText: OWSLocalizedString("VERNAM_PAD_TITLE", comment: "Title of the one-time pad screen and of its row in conversation settings."),
            accessoryText: accessoryText,
            actionBlock: { [weak self] in
                self?.navigationController?.pushViewController(VernamPadViewController(thread: thread), animated: true)
            },
        ))
    }
}

/// Conversation settings > One-time pad (docs/integration/ios.md 7): status, budget, make the
/// pad bytes (camera or system generator), transfer (QR or code, local link only; or optical,
/// screen to camera), top up a live pad (SPEC-v0 5.14), verify, retire, and the linked devices
/// that share this phone's pad (SPEC-v0 2.10).
/// Strings: VERNAM_PAD_* in en.lproj/Localizable.strings.
final class VernamPadViewController: OWSTableViewController2 {

    private let thread: TSThread
    private let peerAci: String?
    private let peerName: String
    private var status: VernamPadStatus?
    private var statusError: String?
    private var devices: VernamLinkedDevicesStatus?
    private let queue = DispatchQueue(label: "chat.vernam.padscreen", qos: .userInitiated)

    init(thread: TSThread) {
        self.thread = thread
        self.peerAci = VernamPadService.peerAci(of: thread)
        self.peerName = SSKEnvironment.shared.databaseStorageRef.read { tx in
            SSKEnvironment.shared.contactManagerRef.displayName(for: thread, transaction: tx)
        }
        super.init()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = OWSLocalizedString("VERNAM_PAD_TITLE", comment: "Title of the one-time pad screen and of its row in conversation settings.")
        updateTableContents()
        queue.async { VernamLegacyCourier.removePairings() }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        reload()
    }

    /// Reads the pad off the main thread. Also applies the install rule to directories a
    /// crash or an abandoned transfer left unconfirmed.
    private func reload() {
        guard let peerAci else { return }
        queue.async {
            VernamPadDirs.shredUnconfirmed()
            var status: VernamPadStatus?
            var devices: VernamLinkedDevicesStatus?
            var failure: String?
            do {
                status = try VernamPadService.status(peerAci: peerAci)
                devices = status == nil ? nil : try? VernamLinkedDevices.status(peerAci: peerAci)
            } catch {
                failure = "\(error)"
            }
            DispatchQueue.main.async {
                self.status = status
                self.devices = devices
                self.statusError = failure
                self.updateTableContents()
            }
        }
    }

    private func updateTableContents() {
        let contents = OWSTableContents()
        contents.add(statusSection())
        // A copy that stopped sending (SPEC-v0 2.8) cannot send `RETIRE`, `SPLIT` or `REVOKE`.
        // It stays the chat's pad (sends fail closed, receiving goes on) until a new pad
        // replaces it, so the make and receive sections show as for a chat with no pad.
        let stopped = status?.sendingStopped == true
        if status == nil || stopped {
            contents.add(makeSection())
            contents.add(sendSection(topUp: false))
            contents.add(receiveSection(topUp: false))
        } else if let status, !status.retired {
            // A top-up (SPEC-v0 5.14): the transfer is keyed and authenticated with this pad,
            // and the new pad replaces it after the compare.
            contents.add(makeSection())
            contents.add(sendSection(topUp: true))
            contents.add(receiveSection(topUp: true))
        }
        if status != nil {
            if let devices, devices.isPrimary, !devices.retired, !stopped {
                contents.add(linkedDevicesSection(devices))
            }
            contents.add(manageSection())
        }
        self.contents = contents
    }

    // MARK: Sections

    private func statusSection() -> OWSTableSection {
        let section = OWSTableSection()
        section.headerTitle = OWSLocalizedString("VERNAM_PAD_STATUS_HEADER", comment: "Section header on the pad screen.")
        if let statusError {
            section.add(.label(withText: OWSLocalizedString("VERNAM_PAD_NOT_READABLE", comment: "Status row on the pad screen when the pad cannot be read."), accessoryText: nil, accessoryType: .none))
            section.footerTitle = statusError
            return section
        }
        guard let s = status else {
            section.add(.label(withText: String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_PAD_NONE_FORMAT", comment: "Status row on the pad screen when the chat has no pad. Embeds the contact name."), peerName), accessoryText: nil, accessoryType: .none))
            section.footerTitle = OWSLocalizedString("VERNAM_PAD_NONE_FOOTER", comment: "Footer on the pad screen that explains what a pad is.")
            return section
        }
        if s.sendingStopped {
            section.add(.label(withText: OWSLocalizedString("VERNAM_PAD_STOPPED_TITLE", comment: "Title of the pad state after this device's copy stopped sending (a restored older state). Also the value of the one-time pad row in conversation settings."), accessoryText: nil, accessoryType: .none))
        }
        section.add(.label(withText: OWSLocalizedString("VERNAM_PAD_SIZE", comment: "Status row label on the pad screen: the pad size."), accessoryText: Self.bytes(s.totalLen), accessoryType: .none))
        section.add(.label(withText: OWSLocalizedString("VERNAM_PAD_ID", comment: "Status row label on the pad screen; the value is the first 8 hex digits of the pad tag."), accessoryText: String(s.padTagHex.prefix(8)), accessoryType: .none))
        section.add(.label(withText: OWSLocalizedString("VERNAM_PAD_YOU_CAN_SEND", comment: "Status row label on the pad screen; the value is how much you can still send."), accessoryText: Self.direction(s.mine), accessoryType: .none))
        section.add(.label(withText: String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_PAD_PEER_CAN_SEND_FORMAT", comment: "Status row label on the pad screen. Embeds the contact name."), peerName), accessoryText: Self.direction(s.peer), accessoryType: .none))
        if s.reserveBytesLeft > 0 || s.ownedSlabs > 0 {
            section.add(.label(withText: OWSLocalizedString("VERNAM_PAD_RESERVE", comment: "Status row label on the pad screen: the shared reserve."), accessoryText: String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_PAD_RESERVE_DETAIL_FORMAT", comment: "Value of the reserve row. Embeds a byte size and a number of slabs."), Self.bytes(s.reserveBytesLeft), String(s.ownedSlabs)), accessoryType: .none))
        }
        var notes = s.sendingStopped ? [OWSLocalizedString("VERNAM_PAD_STOPPED_BODY", comment: "Explanation on the pad screen after this device's copy of the pad stopped sending.")] : []
        notes.append(String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_PAD_GRADE_ROLE_FORMAT", comment: "Footer on the pad screen. Embeds the grade description and the role letter of this phone."), s.gradeLabel, "\(s.role)"))
        if s.retired {
            notes.append(OWSLocalizedString("VERNAM_PAD_RETIRED_NOTE", comment: "Footer note on the pad screen for a retired pad."))
        }
        if s.rollbackDetected, !s.sendingStopped {
            notes.append(OWSLocalizedString("VERNAM_PAD_ROLLBACK_NOTE", comment: "Footer note on the pad screen when a rollback of the pad state was detected."))
        }
        if s.pendingControls > 0 {
            notes.append(String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_PAD_PENDING_NOTICES_FORMAT", comment: "Footer note on the pad screen. Embeds a number of pad control notices."), String(s.pendingControls)))
        }
        section.footerTitle = notes.joined(separator: " ")
        return section
    }

    private func makeSection() -> OWSTableSection {
        let section = OWSTableSection()
        section.headerTitle = OWSLocalizedString("VERNAM_PAD_MAKE_HEADER", comment: "Section header on the pad screen.")
        if let pending = VernamEntropyHub.shared.pending {
            section.add(.label(withText: OWSLocalizedString("VERNAM_PAD_READY", comment: "Row label on the pad screen for pad bytes made and not yet sent."), accessoryText: String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_PAD_READY_DETAIL_FORMAT", comment: "Value of the ready row. Embeds a byte size and the grade number."), Self.bytes(pending.byteCount), String(pending.grade)), accessoryType: .none))
            section.add(.actionItem(withText: OWSLocalizedString("VERNAM_PAD_DISCARD", comment: "Button on the pad screen that discards pad bytes not yet sent."), textColor: .Signal.red) { [weak self] in
                VernamEntropyHub.shared.discard()
                self?.updateTableContents()
            })
            section.footerTitle = String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_PAD_READY_FOOTER_FORMAT", comment: "Footer on the pad screen for pad bytes not yet sent. Embeds the grade description."), VernamPadService.gradeLabel(pending.grade))
        } else {
            section.add(.disclosureItem(withText: OWSLocalizedString("VERNAM_PAD_MAKE_CAMERA", comment: "Option on the pad screen: make pad bytes with the camera."), subtitle: OWSLocalizedString("VERNAM_PAD_MAKE_CAMERA_SUBTITLE", comment: "Subtitle of the camera option on the pad screen.")) { [weak self] in
                self?.openCamera()
            })
            section.add(.disclosureItem(withText: OWSLocalizedString("VERNAM_PAD_MAKE_SYSTEM", comment: "Option on the pad screen: make pad bytes with the system random generator."), subtitle: OWSLocalizedString("VERNAM_PAD_MAKE_SYSTEM_SUBTITLE", comment: "Subtitle of the system generator option on the pad screen.")) { [weak self] in
                self?.makeSystemPad()
            })
            section.footerTitle = OWSLocalizedString("VERNAM_PAD_MAKE_FOOTER", comment: "Footer of the make section on the pad screen.")
        }
        return section
    }

    private func sendSection(topUp: Bool) -> OWSTableSection {
        let section = OWSTableSection()
        section.headerTitle = topUp
            ? OWSLocalizedString("VERNAM_PAD_TOPUP_SEND_HEADER", comment: "Section header on the pad screen when the chat already has a pad: send a new pad that tops it up.")
            : OWSLocalizedString("VERNAM_PAD_SEND_HEADER", comment: "Section header on the pad screen.")
        guard let pending = VernamEntropyHub.shared.pending else {
            section.add(.label(withText: OWSLocalizedString("VERNAM_PAD_MAKE_FIRST", comment: "Row on the pad screen when there are no pad bytes to send."), accessoryText: nil, accessoryType: .none))
            return section
        }
        section.add(.disclosureItem(withText: OWSLocalizedString("VERNAM_PAD_SEND_SCAN", comment: "Option on the pad screen: send the pad by scanning a QR code."), subtitle: OWSLocalizedString("VERNAM_PAD_SAME_WIFI_SUBTITLE", comment: "Subtitle of a pad transfer option that needs both phones on one network.")) { [weak self] in
            self?.scan(instructions: OWSLocalizedString("VERNAM_PAD_SEND_SCAN_INSTRUCTIONS", comment: "Instructions under the QR scanner when sending a pad.")) { qr in
                self?.startTransfer(.sendQR(qrText: qr))
            }
        })
        section.add(.disclosureItem(withText: OWSLocalizedString("VERNAM_PAD_SEND_CODE", comment: "Option on the pad screen: send the pad by typing a code."), subtitle: OWSLocalizedString("VERNAM_PAD_SEND_CODE_SUBTITLE", comment: "Subtitle of the type-a-code option on the pad screen.")) { [weak self] in
            self?.typeCode()
        })
        section.add(.disclosureItem(withText: OWSLocalizedString("VERNAM_PAD_OPTICAL", comment: "Option on the pad screen: send or receive the pad optically, from one phone's screen to the other phone's camera."), subtitle: OWSLocalizedString("VERNAM_PAD_OPTICAL_SUBTITLE", comment: "Subtitle of the optical pad transfer option (SPEC-v0 5.13).")) { [weak self] in
            self?.startOpticalSend(pendingBytes: pending.byteCount)
        })
        let footer = OWSLocalizedString("VERNAM_PAD_SEND_FOOTER", comment: "Footer of the send section on the pad screen.")
        section.footerTitle = topUp ? footer + "\n\n" + String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_PAD_TOPUP_FOOTER_FORMAT", comment: "Footer on the pad screen for a top-up (SPEC-v0 5.14). Embeds the contact name."), peerName) : footer
        return section
    }

    /// Optical needs at least 16 MiB of pad plus a quarter for missed frames. Too few bytes:
    /// offer to make that many with the system generator (it replaces the bytes waiting).
    private func startOpticalSend(pendingBytes: UInt64) {
        let need = VernamTransferSession.opticalMinSourceBytes
        guard pendingBytes < need else {
            startTransfer(.sendOptical)
            return
        }
        let message = VernamTransferFailure.opticalTooSmall(have: pendingBytes, need: need).description
        let alert = UIAlertController(title: OWSLocalizedString("VERNAM_PAD_OPTICAL", comment: "Option on the pad screen: send or receive the pad optically, from one phone's screen to the other phone's camera."), message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: CommonStrings.cancelButton, style: .cancel))
        alert.addAction(UIAlertAction(title: String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_PAD_OPTICAL_MAKE_FORMAT", comment: "Button that makes enough pad bytes for an optical transfer with the system generator, replacing the bytes waiting. Embeds a byte size."), Self.bytes(need)), style: .destructive) { [weak self] _ in
            self?.perform(OWSLocalizedString("VERNAM_PAD_MAKING", comment: "Progress title while pad bytes are made.")) { try VernamEntropyHub.shared.makeSystemGeneratorPad(byteCount: need) }
        })
        present(alert, animated: true)
    }

    private func receiveSection(topUp: Bool) -> OWSTableSection {
        let section = OWSTableSection()
        section.headerTitle = topUp
            ? OWSLocalizedString("VERNAM_PAD_TOPUP_RECEIVE_HEADER", comment: "Section header on the pad screen when the chat already has a pad: receive a new pad that tops it up.")
            : OWSLocalizedString("VERNAM_PAD_RECEIVE_HEADER", comment: "Section header on the pad screen.")
        section.add(.disclosureItem(withText: OWSLocalizedString("VERNAM_PAD_RECEIVE_QR", comment: "Option on the pad screen: receive the pad by showing a QR code."), subtitle: OWSLocalizedString("VERNAM_PAD_SAME_WIFI_SUBTITLE", comment: "Subtitle of a pad transfer option that needs both phones on one network.")) { [weak self] in
            self?.startTransfer(.receiveQR)
        })
        section.add(.disclosureItem(withText: OWSLocalizedString("VERNAM_PAD_RECEIVE_CODE", comment: "Option on the pad screen: receive the pad by showing a code."), subtitle: OWSLocalizedString("VERNAM_PAD_RECEIVE_CODE_SUBTITLE", comment: "Subtitle of the show-a-code option on the pad screen.")) { [weak self] in
            self?.startTransfer(.receiveCode)
        })
        section.add(.disclosureItem(withText: OWSLocalizedString("VERNAM_PAD_OPTICAL", comment: "Option on the pad screen: send or receive the pad optically, from one phone's screen to the other phone's camera."), subtitle: OWSLocalizedString("VERNAM_PAD_OPTICAL_SUBTITLE", comment: "Subtitle of the optical pad transfer option (SPEC-v0 5.13).")) { [weak self] in
            self?.startTransfer(.receiveOptical)
        })
        section.footerTitle = OWSLocalizedString("VERNAM_PAD_RECEIVE_FOOTER", comment: "Footer of the receive section on the pad screen.")
        return section
    }

    /// "Linked devices" (STATUS gap 5 item 4): the pad's linked devices, a new share for a
    /// Signal linked device, sending its copy, revoking it.
    private func linkedDevicesSection(_ devices: VernamLinkedDevicesStatus) -> OWSTableSection {
        let section = OWSTableSection()
        section.headerTitle = OWSLocalizedString("VERNAM_DEVICES_HEADER", comment: "Section header on the pad screen for the linked devices that share the pad.")
        for row in devices.rows.sorted(by: { ($0.revoked ? 1 : 0, $0.device) < ($1.revoked ? 1 : 0, $1.device) }) {
            let name = row.name ?? String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_DEVICES_UNNAMED_FORMAT", comment: "Name of a linked device of the pad that has no recorded name. Embeds the pad device number."), String(row.device))
            let state: String
            if row.revoked {
                state = OWSLocalizedString("VERNAM_DEVICES_STATE_REVOKED", comment: "State of a linked device whose pad share was revoked.")
            } else if row.exported {
                state = OWSLocalizedString("VERNAM_DEVICES_STATE_SENT", comment: "State of a linked device that has its pad copy.")
            } else {
                state = OWSLocalizedString("VERNAM_DEVICES_STATE_NOT_SENT", comment: "State of a linked device whose pad copy was not sent yet.")
            }
            let share = row.sharePercent.map { "\($0) % · " } ?? ""
            if row.revoked {
                section.add(.label(withText: name, accessoryText: share + state, accessoryType: .none))
            } else {
                section.add(.item(name: name, accessoryText: share + state, actionBlock: { [weak self] in
                    self?.deviceActions(row, name: name)
                }))
            }
        }
        let signalDevices = VernamLinkedDevices.signalDevices()
        if signalDevices.isEmpty {
            section.add(.label(withText: OWSLocalizedString("VERNAM_DEVICES_NONE_IN_SIGNAL", comment: "Row on the pad screen when Signal has no linked devices to give a pad share."), accessoryText: nil, accessoryType: .none))
        } else {
            section.add(.actionItem(withText: OWSLocalizedString("VERNAM_DEVICES_ADD", comment: "Button on the pad screen that gives a linked device a share of the pad.")) { [weak self] in
                self?.chooseSignalDevice(signalDevices)
            })
        }
        section.footerTitle = OWSLocalizedString("VERNAM_DEVICES_FOOTER", comment: "Footer of the linked devices section on the pad screen.")
        return section
    }

    private func manageSection() -> OWSTableSection {
        let section = OWSTableSection()
        section.headerTitle = OWSLocalizedString("VERNAM_PAD_MANAGE_HEADER", comment: "Section header on the pad screen.")
        guard let peerAci else { return section }
        if let s = status, s.pendingControls > 0 {
            section.add(.actionItem(withText: OWSLocalizedString("VERNAM_PAD_SEND_NOTICES", comment: "Button on the pad screen that sends waiting pad control notices.")) { [weak self] in
                self?.perform(OWSLocalizedString("VERNAM_PAD_SENDING", comment: "Progress title while pad notices are sent.")) { _ = try VernamPadService.sendPendingControls(peerAci: peerAci) }
            })
        }
        // A copy that stopped sending cannot send the `RETIRE` (SPEC-v0 2.8). It offers no shred
        // either: with no pad, the chat would go back to Signal only. A new pad replaces it.
        let stopped = status?.sendingStopped == true
        if stopped {
            // No retire and no shred.
        } else if status?.retired == true {
            section.add(.actionItem(withText: OWSLocalizedString("VERNAM_PAD_SHRED", comment: "Button on the pad screen that deletes a retired pad."), textColor: .Signal.red) { [weak self] in
                self?.confirm(
                    title: OWSLocalizedString("VERNAM_PAD_SHRED_TITLE", comment: "Title of the confirmation before a pad is shredded."),
                    message: OWSLocalizedString("VERNAM_PAD_SHRED_MESSAGE", comment: "Message of the confirmation before a pad is shredded."),
                    action: OWSLocalizedString("VERNAM_PAD_SHRED_ACTION", comment: "Button that confirms shredding a pad."),
                ) {
                    self?.perform(OWSLocalizedString("VERNAM_PAD_SHREDDING", comment: "Progress title while a pad is shredded.")) { try VernamPadService.shred(peerAci: peerAci) }
                }
            })
        } else {
            section.add(.actionItem(withText: OWSLocalizedString("VERNAM_PAD_RETIRE", comment: "Button on the pad screen that retires the pad."), textColor: .Signal.red) { [weak self] in
                self?.confirm(
                    title: OWSLocalizedString("VERNAM_PAD_RETIRE_TITLE", comment: "Title of the confirmation before a pad is retired."),
                    message: String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_PAD_RETIRE_MESSAGE_FORMAT", comment: "Message of the confirmation before a pad is retired. Embeds the contact name."), self?.peerName ?? ""),
                    action: OWSLocalizedString("VERNAM_PAD_RETIRE_ACTION", comment: "Button that confirms retiring a pad."),
                ) {
                    self?.perform(OWSLocalizedString("VERNAM_PAD_RETIRING", comment: "Progress title while a pad is retired.")) { try VernamPadService.retire(peerAci: peerAci) }
                }
            })
        }
        section.footerTitle = stopped
            ? String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_PAD_STOPPED_MANAGE_FOOTER_FORMAT", comment: "Footer of the manage section on the pad screen when this device's copy stopped sending. Embeds the contact name."), peerName)
            : String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_PAD_MANAGE_FOOTER_FORMAT", comment: "Footer of the manage section on the pad screen. Embeds the contact name."), peerName)
        return section
    }

    // MARK: Linked devices

    private func chooseSignalDevice(_ signalDevices: [VernamSignalDevice]) {
        let sheet = ActionSheetController(title: OWSLocalizedString("VERNAM_DEVICES_CHOOSE_TITLE", comment: "Title of the sheet that chooses the linked device for a pad share."))
        for device in signalDevices {
            sheet.addAction(ActionSheetAction(title: device.name) { [weak self] _ in
                self?.askShare(for: device)
            })
        }
        sheet.addAction(OWSActionSheets.cancelAction)
        presentActionSheet(sheet)
    }

    private func askShare(for device: VernamSignalDevice) {
        let alert = UIAlertController(
            title: String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_DEVICES_SHARE_TITLE_FORMAT", comment: "Title of the alert that asks for the pad share of a linked device. Embeds the device name."), device.name),
            message: OWSLocalizedString("VERNAM_DEVICES_SHARE_MESSAGE", comment: "Message of the alert that asks for the pad share of a linked device."),
            preferredStyle: .alert,
        )
        alert.addTextField { field in
            field.text = String(VernamLinkedDevices.defaultSharePercent)
            field.keyboardType = .numberPad
        }
        alert.addAction(UIAlertAction(title: CommonStrings.cancelButton, style: .cancel))
        alert.addAction(UIAlertAction(title: CommonStrings.continueButton, style: .default) { [weak self, weak alert] _ in
            let typed = alert?.textFields?.first?.text?.trimmingCharacters(in: .whitespaces) ?? ""
            guard let share = UInt8(typed), VernamLinkedDevices.shareRange.contains(share) else {
                self?.showError(OWSLocalizedString("VERNAM_DEVICES_ERROR_SHARE", comment: "Error when the pad share for a linked device is not between 1 and 90 percent."))
                return
            }
            self?.assign(device, share: share)
        })
        present(alert, animated: true)
    }

    /// `addDevice` and the `SPLIT`s, then the copy. A Signal device that already holds a live
    /// share gets a new one: the old number is revoked first.
    private func assign(_ device: VernamSignalDevice, share: UInt8) {
        guard let peerAci else { return }
        var number: UInt32?
        perform(OWSLocalizedString("VERNAM_DEVICES_ASSIGNING", comment: "Progress title while a linked device gets its pad share."), then: { [weak self] in
            if let number { self?.chooseCopyMethod(device: number) }
        }) {
            if let old = try VernamLinkedDevices.liveDevice(peerAci: peerAci, signalDeviceId: device.id) {
                try VernamLinkedDevices.revoke(peerAci: peerAci, device: old)
            }
            number = try VernamLinkedDevices.assign(peerAci: peerAci, to: device, sharePercent: share)
        }
    }

    private func deviceActions(_ row: VernamLinkedDeviceRow, name: String) {
        guard let peerAci else { return }
        let sheet = ActionSheetController(title: name)
        if !row.exported {
            sheet.addAction(ActionSheetAction(title: OWSLocalizedString("VERNAM_DEVICES_SEND_COPY", comment: "Action that sends a linked device its pad copy.")) { [weak self] _ in
                self?.chooseCopyMethod(device: row.device)
            })
        }
        sheet.addAction(ActionSheetAction(title: OWSLocalizedString("VERNAM_DEVICES_REVOKE", comment: "Action that revokes the pad share of a linked device."), style: .destructive) { [weak self] _ in
            self?.confirm(
                title: String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_DEVICES_REVOKE_TITLE_FORMAT", comment: "Title of the confirmation before a linked device's pad share is revoked. Embeds the device name."), name),
                message: OWSLocalizedString("VERNAM_DEVICES_REVOKE_MESSAGE", comment: "Message of the confirmation before a linked device's pad share is revoked."),
                action: OWSLocalizedString("VERNAM_DEVICES_REVOKE", comment: "Action that revokes the pad share of a linked device."),
            ) {
                self?.perform(OWSLocalizedString("VERNAM_DEVICES_REVOKING", comment: "Progress title while a linked device's pad share is revoked.")) {
                    try VernamLinkedDevices.revoke(peerAci: peerAci, device: row.device)
                }
            }
        })
        sheet.addAction(OWSActionSheets.cancelAction)
        presentActionSheet(sheet)
    }

    /// The computer shows a QR code or a 10-digit code (SPEC-v0 5); this phone scans or types
    /// it. The copy runs over a local link only (SPEC-v0 5.11): no courier file.
    private func chooseCopyMethod(device: UInt32) {
        let sheet = ActionSheetController(
            title: OWSLocalizedString("VERNAM_DEVICES_COPY_TITLE", comment: "Title of the sheet that chooses how a linked device gets its pad copy."),
            message: OWSLocalizedString("VERNAM_DEVICES_COPY_MESSAGE", comment: "Message of the sheet that chooses how a linked device gets its pad copy."),
        )
        sheet.addAction(ActionSheetAction(title: OWSLocalizedString("VERNAM_DEVICES_COPY_SCAN", comment: "Option: send the pad copy by scanning the computer's QR code.")) { [weak self] _ in
            self?.scan(instructions: OWSLocalizedString("VERNAM_DEVICES_COPY_SCAN_INSTRUCTIONS", comment: "Instructions under the QR scanner when sending a pad copy to a linked device.")) { qr in
                self?.startTransfer(.sendDeviceQR(qrText: qr, device: device))
            }
        })
        sheet.addAction(ActionSheetAction(title: OWSLocalizedString("VERNAM_DEVICES_COPY_CODE", comment: "Option: send the pad copy by typing the computer's code.")) { [weak self] _ in
            self?.typeCode { code, hints in
                self?.startTransfer(.sendDeviceCode(code: code, hints: hints, device: device))
            }
        })
        sheet.addAction(OWSActionSheets.cancelAction)
        presentActionSheet(sheet)
    }

    // MARK: Actions

    private func openCamera() {
        let camera = VernamEntropyViewController { [weak self] in self?.updateTableContents() }
        navigationController?.pushViewController(camera, animated: true)
    }

    private func makeSystemPad() {
        confirm(
            title: OWSLocalizedString("VERNAM_PAD_SYSTEM_TITLE", comment: "Title of the confirmation before pad bytes are made with the system generator."),
            message: OWSLocalizedString("VERNAM_PAD_SYSTEM_MESSAGE", comment: "Message of the confirmation before pad bytes are made with the system generator."),
            action: OWSLocalizedString("VERNAM_PAD_SYSTEM_ACTION", comment: "Button that makes a 16 MiB pad with the system generator."),
        ) { [weak self] in
            self?.perform(OWSLocalizedString("VERNAM_PAD_MAKING", comment: "Progress title while pad bytes are made.")) { try VernamEntropyHub.shared.makeSystemGeneratorPad(byteCount: 16 << 20) }
        }
    }

    private func scan(instructions: String, then: @escaping (String) -> Void) {
        navigationController?.pushViewController(VernamScanViewController(instructions: instructions, onScan: then), animated: true)
    }

    private func typeCode(then: ((String, [String]) -> Void)? = nil) {
        let alert = UIAlertController(
            title: OWSLocalizedString("VERNAM_PAD_CODE_TITLE", comment: "Title of the alert where the code of the receiving phone is typed."),
            message: OWSLocalizedString("VERNAM_PAD_CODE_MESSAGE", comment: "Message of the alert where the code of the receiving phone is typed."),
            preferredStyle: .alert,
        )
        alert.addTextField { field in
            field.placeholder = OWSLocalizedString("VERNAM_PAD_CODE_PLACEHOLDER", comment: "Placeholder of the code field when sending a pad.")
            field.keyboardType = .numberPad
        }
        alert.addTextField { field in
            field.placeholder = OWSLocalizedString("VERNAM_PAD_ADDRESS_PLACEHOLDER", comment: "Placeholder of the address field when sending a pad. Keep the example address.")
            field.keyboardType = .numbersAndPunctuation
            field.autocorrectionType = .no
            field.autocapitalizationType = .none
        }
        alert.addAction(UIAlertAction(title: CommonStrings.cancelButton, style: .cancel))
        alert.addAction(UIAlertAction(title: MessageStrings.sendButton, style: .default) { [weak self, weak alert] _ in
            let code = alert?.textFields?.first?.text ?? ""
            let hints = VernamLocalNetwork.parseHints(alert?.textFields?.last?.text ?? "")
            if let then {
                then(code, hints)
            } else {
                self?.startTransfer(.sendCode(code: code, hints: hints))
            }
        })
        present(alert, animated: true)
    }

    private func startTransfer(_ operation: VernamTransferViewController.Operation) {
        queue.async {
            let parties: VernamPadParties
            do {
                parties = try VernamPadService.parties(for: self.thread)
            } catch {
                DispatchQueue.main.async { self.showError("\(error)") }
                return
            }
            DispatchQueue.main.async {
                let vc = VernamTransferViewController(operation: operation, parties: parties, peerName: self.peerName, onRetryDeviceCopy: { [weak self] device in
                    self?.chooseCopyMethod(device: device)
                }) { [weak self] in
                    self?.reload()
                }
                self.navigationController?.pushViewController(vc, animated: true)
            }
        }
    }

    private func perform(_ progressTitle: String, then: (() -> Void)? = nil, _ body: @escaping () throws -> Void) {
        ModalActivityIndicatorViewController.present(fromViewController: self, title: progressTitle, canCancel: false, backgroundBlock: { modal in
            var failure: String?
            do {
                try body()
            } catch {
                failure = "\(error)"
            }
            DispatchQueue.main.async {
                modal.dismiss {
                    if let failure { self.showError(failure) } else { then?() }
                    self.reload()
                }
            }
        })
    }

    private func confirm(title: String, message: String, action: String, _ go: @escaping () -> Void) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: CommonStrings.cancelButton, style: .cancel))
        alert.addAction(UIAlertAction(title: action, style: .destructive) { _ in go() })
        present(alert, animated: true)
    }

    private func showError(_ message: String) {
        let alert = UIAlertController(title: "Vernam", message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: CommonStrings.okButton, style: .default))
        present(alert, animated: true)
    }

    // MARK: Formatting

    static func bytes(_ n: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: n), countStyle: .binary)
    }

    static func direction(_ d: VernamPadStatus.Direction) -> String {
        String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_PAD_DIRECTION_FORMAT", comment: "Value of a send budget row on the pad screen. Embeds a number of text messages and a byte size."), String(d.textMessagesLeft), bytes(d.bulkBytesLeft))
    }
}
