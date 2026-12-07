//
// Copyright 2026 Vernam contributors
// SPDX-License-Identifier: AGPL-3.0-only
//

import CoreImage
import SignalServiceKit
import SignalUI
import UniformTypeIdentifiers

/// One pad transfer and the verify-code compare (SPEC-v0 5, crates/vernam-ffi Install rule).
///
/// Every way ends the same: both phones show 4 words and 12 digits; only "They match" on this
/// phone makes the pad the chat's pad. "They don't match", Cancel or leaving the screen shreds
/// it. Over the network every byte is authenticated ciphertext (the QR secret or the 10-digit
/// code is the key); the courier file is ciphertext too, so AirDrop or Files only carry
/// ciphertext and are treated as untrusted transport.
final class VernamTransferViewController: OWSViewController, UIDocumentPickerDelegate {

    enum Operation {
        /// Receiver: QR with this phone's `ip:port` (same Wi-Fi, or a hotspot either phone runs).
        case receiveQR
        /// Receiver: a 10-digit code plus this phone's address, typed on the sender.
        case receiveCode
        /// Receiver: a QR without addresses for a courier file.
        case showCourierQR
        /// Receiver: read a received `*.vpadx` file (picked from Files).
        case readCourier
        /// Sender: the receiver's QR was scanned.
        case sendQR(qrText: String)
        /// Sender: the receiver's code and address were typed.
        case sendCode(code: String, hints: [String])
        /// Sender: the receiver's courier QR was scanned; write the file and share it.
        case writeCourier(qrText: String)
    }

    private let operation: Operation
    private let transfer: VernamTransferSession
    private let peerName: String
    private let onFinish: () -> Void
    private let queue = DispatchQueue(label: "im.vernam.transfer", qos: .userInitiated)
    private var joinedSSID: String?
    private var verified = false
    private var courierFile: URL?

    private let stack = UIStackView()
    private let infoLabel = UILabel()
    private let qrImageView = UIImageView()
    private let progressView = UIProgressView(progressViewStyle: .default)
    private let statusLabel = UILabel()
    private let wordsLabel = UILabel()
    private let digitsLabel = UILabel()
    private let matchButton = UIButton(type: .system)
    private let mismatchButton = UIButton(type: .system)
    private let actionButton = UIButton(type: .system)

    init(operation: Operation, parties: VernamPadParties, peerName: String, onFinish: @escaping () -> Void) {
        self.operation = operation
        self.transfer = VernamTransferSession(parties: parties)
        self.peerName = peerName
        self.onFinish = onFinish
        super.init()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .Signal.background
        navigationItem.leftBarButtonItem = .cancelButton { [weak self] in self?.cancelAndClose() }
        buildViews()
        start()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isMovingFromParent || isBeingDismissed || navigationController?.isBeingDismissed == true {
            tearDown()
        }
    }

    // MARK: Layout

    private func buildViews() {
        let scroll = UIScrollView()
        view.addSubview(scroll)
        scroll.autoPinEdgesToSuperviewEdges()
        stack.axis = .vertical
        stack.spacing = 14
        stack.isLayoutMarginsRelativeArrangement = true
        stack.layoutMargins = UIEdgeInsets(top: 20, left: 20, bottom: 32, right: 20)
        scroll.addSubview(stack)
        stack.autoPinEdgesToSuperviewEdges()
        stack.autoMatch(.width, to: .width, of: scroll)

        for label in [infoLabel, statusLabel, wordsLabel, digitsLabel] {
            label.numberOfLines = 0
            label.textAlignment = .center
            label.textColor = .Signal.label
        }
        infoLabel.font = .dynamicTypeBody
        statusLabel.font = .dynamicTypeFootnote
        statusLabel.textColor = .Signal.secondaryLabel
        wordsLabel.font = .systemFont(ofSize: 26, weight: .semibold)
        digitsLabel.font = .monospacedDigitSystemFont(ofSize: 22, weight: .regular)

        qrImageView.contentMode = .scaleAspectFit
        qrImageView.layer.magnificationFilter = .nearest
        qrImageView.autoSetDimension(.height, toSize: 280)
        qrImageView.isHidden = true
        progressView.isHidden = true

        matchButton.setTitle(OWSLocalizedString("VERNAM_TRANSFER_MATCH", comment: "Button after a pad transfer: the verify codes on both phones are the same."), for: .normal)
        matchButton.titleLabel?.font = .dynamicTypeHeadline
        matchButton.addTarget(self, action: #selector(didTapMatch), for: .touchUpInside)
        mismatchButton.setTitle(OWSLocalizedString("VERNAM_TRANSFER_MISMATCH", comment: "Button after a pad transfer: the verify codes differ."), for: .normal)
        mismatchButton.setTitleColor(.Signal.red, for: .normal)
        mismatchButton.addTarget(self, action: #selector(didTapMismatch), for: .touchUpInside)
        actionButton.addTarget(self, action: #selector(didTapAction), for: .touchUpInside)
        for v in [wordsLabel, digitsLabel, matchButton, mismatchButton, actionButton] {
            v.isHidden = true
        }
        for v in [infoLabel, qrImageView, progressView, statusLabel, actionButton, wordsLabel, digitsLabel, matchButton, mismatchButton] {
            stack.addArrangedSubview(v)
        }
    }

    // MARK: Flow

    private func start() {
        switch operation {
        case .receiveQR:
            title = OWSLocalizedString("VERNAM_TRANSFER_RECEIVE_TITLE", comment: "Title of the screen that receives a pad.")
            run(prepare: { t in
                let r = try t.prepareQRReceive()
                return (r.qrText, r.hints)
            }, describe: { _, hints in
                String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_TRANSFER_QR_FORMAT", comment: "Instructions under the QR code when receiving a pad. Embeds a list of network addresses."), hints.joined(separator: ", "))
            }, transfer: { t, progress in try t.receive(progress: progress) })
        case .receiveCode:
            title = OWSLocalizedString("VERNAM_TRANSFER_RECEIVE_TITLE", comment: "Title of the screen that receives a pad.")
            run(prepare: { t in
                let r = try t.prepareCodeReceive()
                return (r.code, r.hints)
            }, describe: { code, hints in
                String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_TRANSFER_CODE_FORMAT", comment: "Instructions when receiving a pad by code. Embeds the code, an address and an optional line of other addresses."), code, hints.first ?? "-", hints.count > 1 ? String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_TRANSFER_CODE_MORE_FORMAT", comment: "Extra line of other addresses when receiving a pad by code. Embeds a list of addresses."), hints.dropFirst().joined(separator: ", ")) : "")
            }, showQR: false, transfer: { t, progress in try t.receive(progress: progress) })
        case .showCourierQR:
            title = OWSLocalizedString("VERNAM_TRANSFER_COURIER_TITLE", comment: "Title of the screen for a pad sent as a courier file.")
            do {
                let qr = try transfer.prepareCourierReceive()
                showQR(qr)
                infoLabel.text = OWSLocalizedString("VERNAM_TRANSFER_COURIER_QR_INFO", comment: "Instructions under the courier QR code when receiving a pad.")
                showAction(CommonStrings.doneButton)
            } catch {
                fail(error)
            }
        case .readCourier:
            title = OWSLocalizedString("VERNAM_TRANSFER_OPEN_COURIER_TITLE", comment: "Title of the screen that reads a received courier file.")
            infoLabel.text = OWSLocalizedString("VERNAM_TRANSFER_PICK_COURIER", comment: "Instructions before the file picker for a courier file.")
            let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.data], asCopy: true)
            picker.delegate = self
            picker.allowsMultipleSelection = false
            DispatchQueue.main.async { self.present(picker, animated: true) }
        case .sendQR(let qrText):
            title = OWSLocalizedString("VERNAM_TRANSFER_SEND_TITLE", comment: "Title of the screen that sends a pad.")
            infoLabel.text = String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_TRANSFER_SENDING_FORMAT", comment: "Status while a pad is sent. Embeds the contact name."), self.peerName)
            sendJoiningHotspot(qrText: qrText)
        case .sendCode(let code, let hints):
            title = OWSLocalizedString("VERNAM_TRANSFER_SEND_TITLE", comment: "Title of the screen that sends a pad.")
            infoLabel.text = String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_TRANSFER_SENDING_FORMAT", comment: "Status while a pad is sent. Embeds the contact name."), self.peerName)
            runTransfer { t, progress in try t.sendCode(code: code, hints: hints, progress: progress) }
        case .writeCourier(let qrText):
            title = OWSLocalizedString("VERNAM_TRANSFER_COURIER_TITLE", comment: "Title of the screen for a pad sent as a courier file.")
            infoLabel.text = OWSLocalizedString("VERNAM_TRANSFER_WRITING_COURIER", comment: "Status while a courier file is written.")
            let file = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
                .appendingPathComponent("vernam-\(UUID().uuidString.prefix(8)).vpadx")
            courierFile = file
            runTransfer(after: { [weak self] in self?.shareCourierFile(file) }) { t, progress in
                try t.writeCourier(qrText: qrText, to: file, progress: progress)
            }
        }
    }

    /// Receiver flows: prepare (QR or code), then wait for the sender.
    private func run(
        prepare: @escaping (VernamTransferSession) throws -> (String, [String]),
        describe: @escaping (String, [String]) -> String,
        showQR: Bool = true,
        transfer run: @escaping (VernamTransferSession, @escaping (UInt64, UInt64) -> Void) throws -> VernamVerifyCode,
    ) {
        let t = transfer
        queue.async {
            do {
                let (secret, hints) = try prepare(t)
                DispatchQueue.main.async {
                    if showQR { self.showQR(secret) }
                    self.infoLabel.text = describe(secret, hints)
                    self.statusLabel.text = OWSLocalizedString("VERNAM_TRANSFER_WAITING", comment: "Status while the receiving phone waits for the sender.")
                    self.runTransfer(run)
                }
            } catch {
                DispatchQueue.main.async { self.fail(error) }
            }
        }
    }

    private func sendJoiningHotspot(qrText: String) {
        Task {
            do {
                if let hint = try VernamTransferSession.wifiHint(inQR: qrText) {
                    statusLabel.text = String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_TRANSFER_JOINING_FORMAT", comment: "Status while joining the Wi-Fi hotspot of the other phone. Embeds the network name."), hint.ssid)
                    try await VernamHotspot.join(ssid: hint.ssid, passphrase: hint.passphrase)
                    joinedSSID = hint.ssid
                }
            } catch {
                fail(error)
                return
            }
            runTransfer { t, progress in try t.sendQR(qrText: qrText, progress: progress) }
        }
    }

    private func runTransfer(
        after: (() -> Void)? = nil,
        _ body: @escaping (VernamTransferSession, @escaping (UInt64, UInt64) -> Void) throws -> VernamVerifyCode,
    ) {
        let t = transfer
        progressView.isHidden = false
        progressView.progress = 0
        queue.async {
            do {
                let code = try body(t) { done, total in
                    DispatchQueue.main.async {
                        self.progressView.progress = total == 0 ? 0 : Float(Double(done) / Double(total))
                        self.statusLabel.text = String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_TRANSFER_PROGRESS_FORMAT", comment: "Transfer progress. Embeds two byte sizes."), Self.bytes(done), Self.bytes(total))
                    }
                }
                DispatchQueue.main.async {
                    self.showVerify(code)
                    after?()
                }
            } catch {
                DispatchQueue.main.async { self.fail(error) }
            }
        }
    }

    private func showVerify(_ code: VernamVerifyCode) {
        leaveHotspot()
        qrImageView.isHidden = true
        progressView.isHidden = true
        actionButton.isHidden = true
        infoLabel.text = String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_TRANSFER_VERIFY_FORMAT", comment: "Instructions after a pad transfer. Embeds a byte size, the grade description and the contact name."), Self.bytes(code.padBytes), VernamPadService.gradeLabel(code.grade), peerName)
        statusLabel.text = nil
        wordsLabel.text = code.words.joined(separator: " ")
        digitsLabel.text = Self.groupDigits(code.digits)
        for v in [wordsLabel, digitsLabel, matchButton, mismatchButton] {
            v.isHidden = false
        }
    }

    // MARK: Actions

    @objc
    private func didTapMatch() {
        let t = transfer
        queue.async {
            do {
                try t.confirm()
                DispatchQueue.main.async {
                    self.verified = true
                    self.onFinish()
                    self.close()
                }
            } catch {
                DispatchQueue.main.async { self.fail(error) }
            }
        }
    }

    @objc
    private func didTapMismatch() {
        let alert = UIAlertController(
            title: OWSLocalizedString("VERNAM_TRANSFER_DIFFER_TITLE", comment: "Title of the alert after the user taps They don't match."),
            message: OWSLocalizedString("VERNAM_TRANSFER_DIFFER_MESSAGE", comment: "Message of the alert after the user taps They don't match."),
            preferredStyle: .alert,
        )
        alert.addAction(UIAlertAction(title: CommonStrings.okButton, style: .default) { _ in self.cancelAndClose() })
        present(alert, animated: true)
    }

    @objc
    private func didTapAction() {
        close()
    }

    private func cancelAndClose() {
        tearDown()
        close()
    }

    /// Stops a running transfer and shreds an unconfirmed pad. Safe to call twice.
    private func tearDown() {
        let t = transfer
        let confirmed = verified
        t.cancel()
        queue.async {
            if !confirmed { t.discard() }
        }
        leaveHotspot()
        if let courierFile { try? FileManager.default.removeItem(at: courierFile) }
    }

    private func leaveHotspot() {
        if let joinedSSID {
            VernamHotspot.leave(ssid: joinedSSID)
            self.joinedSSID = nil
        }
    }

    private func close() {
        if let nav = navigationController, nav.viewControllers.first !== self {
            nav.popViewController(animated: true)
        } else {
            dismiss(animated: true)
        }
    }

    private func fail(_ error: Error) {
        leaveHotspot()
        progressView.isHidden = true
        qrImageView.isHidden = true
        wordsLabel.isHidden = true
        digitsLabel.isHidden = true
        matchButton.isHidden = true
        mismatchButton.isHidden = true
        infoLabel.text = String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_TRANSFER_FAILED_FORMAT", comment: "Shown when a pad transfer fails. Embeds the reason."), "\(error)")
        statusLabel.text = nil
        showAction(OWSLocalizedString("VERNAM_TRANSFER_CLOSE", comment: "Button that closes the pad transfer screen after a failure."))
    }

    private func showAction(_ title: String) {
        actionButton.setTitle(title, for: .normal)
        actionButton.isHidden = false
    }

    private func showQR(_ text: String) {
        qrImageView.image = Self.qrImage(text)
        qrImageView.isHidden = qrImageView.image == nil
    }

    // MARK: Courier

    private func shareCourierFile(_ file: URL) {
        let share = UIActivityViewController(activityItems: [file], applicationActivities: nil)
        share.popoverPresentationController?.sourceView = view
        present(share, animated: true)
        statusLabel.text = String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_TRANSFER_SHARE_COURIER_FORMAT", comment: "Status after a courier file is written. Embeds the contact name."), peerName)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let file = urls.first else { return }
        infoLabel.text = OWSLocalizedString("VERNAM_TRANSFER_READING_COURIER", comment: "Status while a courier file is read.")
        runTransfer(after: { try? FileManager.default.removeItem(at: file) }) { t, progress in
            try t.readCourier(file: file, progress: progress)
        }
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        close()
    }

    // MARK: Formatting

    static func bytes(_ n: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: n), countStyle: .binary)
    }

    static func groupDigits(_ digits: String) -> String {
        var out = ""
        for (i, c) in digits.enumerated() {
            if i > 0 && i % 4 == 0 { out.append(" ") }
            out.append(c)
        }
        return out
    }

    static func qrImage(_ text: String) -> UIImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(text.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 10, y: 10)) else { return nil }
        guard let cg = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}
