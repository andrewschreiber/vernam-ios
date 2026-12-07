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
        let hasPad: Bool = {
            guard let peerAci = VernamPadService.peerAci(of: thread) else { return false }
            return (try? VernamPadRegistry.link(forPeerAci: peerAci)) != nil
        }()
        section.add(.disclosureItem(
            icon: .settingsPrivacy,
            withText: OWSLocalizedString("VERNAM_PAD_TITLE", comment: "Title of the one-time pad screen and of its row in conversation settings."),
            accessoryText: hasPad
                ? OWSLocalizedString("VERNAM_PAD_ROW_ON", comment: "Value of the one-time pad row in conversation settings when the chat has a pad.")
                : OWSLocalizedString("VERNAM_PAD_ROW_OFF", comment: "Value of the one-time pad row in conversation settings when the chat has no pad."),
            actionBlock: { [weak self] in
                self?.navigationController?.pushViewController(VernamPadViewController(thread: thread), animated: true)
            },
        ))
    }
}

/// Conversation settings > One-time pad (docs/integration/ios.md 7): status, budget, make the
/// pad bytes (camera or system generator), transfer (QR, code, courier file), verify, retire.
/// Strings: VERNAM_PAD_* in en.lproj/Localizable.strings.
final class VernamPadViewController: OWSTableViewController2 {

    private let thread: TSThread
    private let peerAci: String?
    private let peerName: String
    private var status: VernamPadStatus?
    private var statusError: String?
    private let queue = DispatchQueue(label: "im.vernam.padscreen", qos: .userInitiated)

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
            var failure: String?
            do {
                status = try VernamPadService.status(peerAci: peerAci)
            } catch {
                failure = "\(error)"
            }
            DispatchQueue.main.async {
                self.status = status
                self.statusError = failure
                self.updateTableContents()
            }
        }
    }

    private func updateTableContents() {
        let contents = OWSTableContents()
        contents.add(statusSection())
        if status == nil {
            contents.add(makeSection())
            contents.add(sendSection())
            contents.add(receiveSection())
        } else {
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
        section.add(.label(withText: OWSLocalizedString("VERNAM_PAD_SIZE", comment: "Status row label on the pad screen: the pad size."), accessoryText: Self.bytes(s.totalLen), accessoryType: .none))
        section.add(.label(withText: OWSLocalizedString("VERNAM_PAD_ID", comment: "Status row label on the pad screen; the value is the first 8 hex digits of the pad tag."), accessoryText: String(s.padTagHex.prefix(8)), accessoryType: .none))
        section.add(.label(withText: OWSLocalizedString("VERNAM_PAD_YOU_CAN_SEND", comment: "Status row label on the pad screen; the value is how much you can still send."), accessoryText: Self.direction(s.mine), accessoryType: .none))
        section.add(.label(withText: String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_PAD_PEER_CAN_SEND_FORMAT", comment: "Status row label on the pad screen. Embeds the contact name."), peerName), accessoryText: Self.direction(s.peer), accessoryType: .none))
        if s.reserveBytesLeft > 0 || s.ownedSlabs > 0 {
            section.add(.label(withText: OWSLocalizedString("VERNAM_PAD_RESERVE", comment: "Status row label on the pad screen: the shared reserve."), accessoryText: String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_PAD_RESERVE_DETAIL_FORMAT", comment: "Value of the reserve row. Embeds a byte size and a number of slabs."), Self.bytes(s.reserveBytesLeft), String(s.ownedSlabs)), accessoryType: .none))
        }
        var notes = [String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_PAD_GRADE_ROLE_FORMAT", comment: "Footer on the pad screen. Embeds the grade description and the role letter of this phone."), s.gradeLabel, "\(s.role)")]
        if s.retired {
            notes.append(OWSLocalizedString("VERNAM_PAD_RETIRED_NOTE", comment: "Footer note on the pad screen for a retired pad."))
        }
        if s.rollbackDetected {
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

    private func sendSection() -> OWSTableSection {
        let section = OWSTableSection()
        section.headerTitle = OWSLocalizedString("VERNAM_PAD_SEND_HEADER", comment: "Section header on the pad screen.")
        guard VernamEntropyHub.shared.pending != nil else {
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
        section.add(.disclosureItem(withText: OWSLocalizedString("VERNAM_PAD_SEND_COURIER", comment: "Option on the pad screen: send the pad as a courier file."), subtitle: OWSLocalizedString("VERNAM_PAD_SEND_COURIER_SUBTITLE", comment: "Subtitle of the courier file option on the pad screen.")) { [weak self] in
            self?.scan(instructions: OWSLocalizedString("VERNAM_PAD_SEND_COURIER_INSTRUCTIONS", comment: "Instructions under the QR scanner when writing a courier file.")) { qr in
                self?.startTransfer(.writeCourier(qrText: qr))
            }
        })
        section.footerTitle = OWSLocalizedString("VERNAM_PAD_SEND_FOOTER", comment: "Footer of the send section on the pad screen.")
        return section
    }

    private func receiveSection() -> OWSTableSection {
        let section = OWSTableSection()
        section.headerTitle = OWSLocalizedString("VERNAM_PAD_RECEIVE_HEADER", comment: "Section header on the pad screen.")
        section.add(.disclosureItem(withText: OWSLocalizedString("VERNAM_PAD_RECEIVE_QR", comment: "Option on the pad screen: receive the pad by showing a QR code."), subtitle: OWSLocalizedString("VERNAM_PAD_SAME_WIFI_SUBTITLE", comment: "Subtitle of a pad transfer option that needs both phones on one network.")) { [weak self] in
            self?.startTransfer(.receiveQR)
        })
        section.add(.disclosureItem(withText: OWSLocalizedString("VERNAM_PAD_RECEIVE_CODE", comment: "Option on the pad screen: receive the pad by showing a code."), subtitle: OWSLocalizedString("VERNAM_PAD_RECEIVE_CODE_SUBTITLE", comment: "Subtitle of the show-a-code option on the pad screen.")) { [weak self] in
            self?.startTransfer(.receiveCode)
        })
        section.add(.disclosureItem(withText: OWSLocalizedString("VERNAM_PAD_RECEIVE_COURIER", comment: "Option on the pad screen: receive the pad as a courier file."), subtitle: OWSLocalizedString("VERNAM_PAD_RECEIVE_COURIER_SUBTITLE", comment: "Subtitle of the courier receive option on the pad screen.")) { [weak self] in
            self?.startTransfer(.showCourierQR)
        })
        if let peerAci, VernamTransferSession.hasCourierPairing(peerAci: peerAci) {
            section.add(.disclosureItem(withText: OWSLocalizedString("VERNAM_PAD_RECEIVE_COURIER_OPEN", comment: "Option on the pad screen: open a received courier file.")) { [weak self] in
                self?.startTransfer(.readCourier)
            })
            section.add(.actionItem(withText: OWSLocalizedString("VERNAM_PAD_RECEIVE_COURIER_FORGET", comment: "Button on the pad screen that forgets the courier pairing."), textColor: .Signal.red) { [weak self] in
                VernamTransferSession.forgetCourierPairing(peerAci: peerAci)
                self?.updateTableContents()
            })
        }
        section.footerTitle = OWSLocalizedString("VERNAM_PAD_RECEIVE_FOOTER", comment: "Footer of the receive section on the pad screen.")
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
        if status?.retired == true {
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
        section.footerTitle = String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_PAD_MANAGE_FOOTER_FORMAT", comment: "Footer of the manage section on the pad screen. Embeds the contact name."), peerName)
        return section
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

    private func typeCode() {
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
            self?.startTransfer(.sendCode(code: code, hints: hints))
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
                let vc = VernamTransferViewController(operation: operation, parties: parties, peerName: self.peerName) { [weak self] in
                    self?.reload()
                }
                self.navigationController?.pushViewController(vc, animated: true)
            }
        }
    }

    private func perform(_ progressTitle: String, _ body: @escaping () throws -> Void) {
        ModalActivityIndicatorViewController.present(fromViewController: self, title: progressTitle, canCancel: false, backgroundBlock: { modal in
            var failure: String?
            do {
                try body()
            } catch {
                failure = "\(error)"
            }
            DispatchQueue.main.async {
                modal.dismiss {
                    if let failure { self.showError(failure) }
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
