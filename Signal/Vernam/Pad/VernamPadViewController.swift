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
            withText: "One-time pad",
            accessoryText: hasPad ? "On" : "Off",
            actionBlock: { [weak self] in
                self?.navigationController?.pushViewController(VernamPadViewController(thread: thread), animated: true)
            },
        ))
    }
}

/// Conversation settings > One-time pad (docs/integration/ios.md 7): status, budget, make the
/// pad bytes (camera or system generator), transfer (QR, code, courier file), verify, retire.
/// English strings only for now.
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
        title = "One-time pad"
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
        section.headerTitle = "Status"
        if let statusError {
            section.add(.label(withText: "Pad not readable", accessoryText: nil, accessoryType: .none))
            section.footerTitle = statusError
            return section
        }
        guard let s = status else {
            section.add(.label(withText: "No pad with \(peerName)", accessoryText: nil, accessoryType: .none))
            section.footerTitle = "A pad is a block of random bytes that only your two phones hold. Messages sealed with it "
                + "cannot be read by anyone without it, even with unlimited computing. One phone makes the pad "
                + "bytes and sends them; the other receives. You need to be together, or on the same Wi-Fi, "
                + "or use a courier file."
            return section
        }
        section.add(.label(withText: "Size", accessoryText: Self.bytes(s.totalLen), accessoryType: .none))
        section.add(.label(withText: "Pad", accessoryText: String(s.padTagHex.prefix(8)), accessoryType: .none))
        section.add(.label(withText: "You can send", accessoryText: Self.direction(s.mine), accessoryType: .none))
        section.add(.label(withText: "\(peerName) can send", accessoryText: Self.direction(s.peer), accessoryType: .none))
        if s.reserveBytesLeft > 0 || s.ownedSlabs > 0 {
            section.add(.label(withText: "Reserve", accessoryText: "\(Self.bytes(s.reserveBytesLeft)) (\(s.ownedSlabs) slabs yours)", accessoryType: .none))
        }
        var notes = [s.gradeLabel + ". Role \(s.role)."]
        if s.retired {
            notes.append("This pad is retired: nothing more is sent with it. Shred it below.")
        }
        if s.rollbackDetected {
            notes.append("Warning: this pad's state went back in time (a restored backup?). Used pad ranges were skipped so no byte is used twice.")
        }
        if s.pendingControls > 0 {
            notes.append("\(s.pendingControls) pad notice(s) wait to be sent.")
        }
        section.footerTitle = notes.joined(separator: " ")
        return section
    }

    private func makeSection() -> OWSTableSection {
        let section = OWSTableSection()
        section.headerTitle = "1. Make the pad (sending phone only)"
        if let pending = VernamEntropyHub.shared.pending {
            section.add(.label(withText: "Ready to send", accessoryText: "\(Self.bytes(pending.byteCount)), grade \(pending.grade)", accessoryType: .none))
            section.add(.actionItem(withText: "Throw these bytes away", textColor: .Signal.red) { [weak self] in
                VernamEntropyHub.shared.discard()
                self?.updateTableContents()
            })
            section.footerTitle = VernamPadService.gradeLabel(pending.grade)
                + ". The bytes are only in memory: closing Vernam throws them away."
        } else {
            section.add(.disclosureItem(withText: "With the camera", subtitle: "Camera noise, grade 0: a true one-time pad") { [weak self] in
                self?.openCamera()
            })
            section.add(.disclosureItem(withText: "Without the camera", subtitle: "System generator, grade 2: not a one-time pad") { [weak self] in
                self?.makeSystemPad()
            })
            section.footerTitle = "Only one phone makes the pad. The other phone skips to Receive."
        }
        return section
    }

    private func sendSection() -> OWSTableSection {
        let section = OWSTableSection()
        section.headerTitle = "2. Send it"
        guard VernamEntropyHub.shared.pending != nil else {
            section.add(.label(withText: "Make the pad first", accessoryText: nil, accessoryType: .none))
            return section
        }
        section.add(.disclosureItem(withText: "Scan the other phone's QR code", subtitle: "Same Wi-Fi, or either phone's hotspot") { [weak self] in
            self?.scan(instructions: "Scan the QR code on the other phone (Receive > Show a QR code).") { qr in
                self?.startTransfer(.sendQR(qrText: qr))
            }
        })
        section.add(.disclosureItem(withText: "Type the other phone's code", subtitle: "When the camera cannot scan") { [weak self] in
            self?.typeCode()
        })
        section.add(.disclosureItem(withText: "Courier file", subtitle: "AirDrop, Files or USB: ciphertext only") { [weak self] in
            self?.scan(instructions: "Scan the courier QR code on the other phone (Receive > Courier: show a QR code).") { qr in
                self?.startTransfer(.writeCourier(qrText: qr))
            }
        })
        section.footerTitle = "AirDrop and Files are untrusted transport: the courier file is ciphertext only, sealed to the QR code you scan."
        return section
    }

    private func receiveSection() -> OWSTableSection {
        let section = OWSTableSection()
        section.headerTitle = "Or receive it (the other phone made the pad)"
        section.add(.disclosureItem(withText: "Show a QR code", subtitle: "Same Wi-Fi, or either phone's hotspot") { [weak self] in
            self?.startTransfer(.receiveQR)
        })
        section.add(.disclosureItem(withText: "Show a code", subtitle: "The other phone types it") { [weak self] in
            self?.startTransfer(.receiveCode)
        })
        section.add(.disclosureItem(withText: "Courier: show a QR code", subtitle: "The other phone sends a file") { [weak self] in
            self?.startTransfer(.showCourierQR)
        })
        if let peerAci, VernamTransferSession.hasCourierPairing(peerAci: peerAci) {
            section.add(.disclosureItem(withText: "Courier: open the received file") { [weak self] in
                self?.startTransfer(.readCourier)
            })
            section.add(.actionItem(withText: "Courier: forget the QR code", textColor: .Signal.red) { [weak self] in
                VernamTransferSession.forgetCourierPairing(peerAci: peerAci)
                self?.updateTableContents()
            })
        }
        section.footerTitle = "If the other phone is an Android phone, it can run a hotspot for the transfer: its QR code "
            + "then carries the network, and this iPhone asks to join it. This iPhone cannot start a hotspot by "
            + "itself; turn on Personal Hotspot in Settings if you want the other phone to join this one."
        return section
    }

    private func manageSection() -> OWSTableSection {
        let section = OWSTableSection()
        section.headerTitle = "Manage"
        guard let peerAci else { return section }
        if let s = status, s.pendingControls > 0 {
            section.add(.actionItem(withText: "Send pad notices now") { [weak self] in
                self?.perform("Sending…") { _ = try VernamPadService.sendPendingControls(peerAci: peerAci) }
            })
        }
        if status?.retired == true {
            section.add(.actionItem(withText: "Shred this pad", textColor: .Signal.red) { [weak self] in
                self?.confirm(title: "Shred the pad?", message: "The pad is deleted from this iPhone. Messages already opened stay readable.", action: "Shred") {
                    self?.perform("Shredding…") { try VernamPadService.shred(peerAci: peerAci) }
                }
            })
        } else {
            section.add(.actionItem(withText: "Retire this pad", textColor: .Signal.red) { [weak self] in
                self?.confirm(
                    title: "Retire the pad?",
                    message: "\(self?.peerName ?? "The other phone") is told to stop using it, and it is shredded on this iPhone. "
                        + "Messages already opened stay readable. Messages still on the way can no longer be opened. "
                        + "Make a new pad to keep using pad protection.",
                    action: "Retire",
                ) {
                    self?.perform("Retiring…") { try VernamPadService.retire(peerAci: peerAci) }
                }
            })
        }
        section.footerTitle = "To make a new pad with \(peerName), retire this one first."
        return section
    }

    // MARK: Actions

    private func openCamera() {
        let camera = VernamEntropyViewController { [weak self] in self?.updateTableContents() }
        navigationController?.pushViewController(camera, animated: true)
    }

    private func makeSystemPad() {
        confirm(
            title: "Not a one-time pad",
            message: "Without the camera the pad comes from the system random generator (grade 2). It is strong "
                + "encryption, but it is not a one-time pad: its security rests on the generator. Use the camera "
                + "for a true one-time pad.",
            action: "Make 16 MiB",
        ) { [weak self] in
            self?.perform("Making the pad…") { try VernamEntropyHub.shared.makeSystemGeneratorPad(byteCount: 16 << 20) }
        }
    }

    private func scan(instructions: String, then: @escaping (String) -> Void) {
        navigationController?.pushViewController(VernamScanViewController(instructions: instructions, onScan: then), animated: true)
    }

    private func typeCode() {
        let alert = UIAlertController(
            title: "Type the code",
            message: "On the other phone choose Receive > Show a code. Type its code and address here.",
            preferredStyle: .alert,
        )
        alert.addTextField { field in
            field.placeholder = "Code (10 digits)"
            field.keyboardType = .numberPad
        }
        alert.addTextField { field in
            field.placeholder = "Address, for example 192.168.1.20:40123"
            field.keyboardType = .numbersAndPunctuation
            field.autocorrectionType = .no
            field.autocapitalizationType = .none
        }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Send", style: .default) { [weak self, weak alert] _ in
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
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: action, style: .destructive) { _ in go() })
        present(alert, animated: true)
    }

    private func showError(_ message: String) {
        let alert = UIAlertController(title: "Vernam", message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        present(alert, animated: true)
    }

    // MARK: Formatting

    static func bytes(_ n: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: n), countStyle: .binary)
    }

    static func direction(_ d: VernamPadStatus.Direction) -> String {
        "\(d.textMessagesLeft) texts, \(bytes(d.bulkBytesLeft)) files"
    }
}
