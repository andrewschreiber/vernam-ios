//
// Copyright 2026 Vernam contributors
// SPDX-License-Identifier: AGPL-3.0-only
//

import CoreImage
import SignalServiceKit
import SignalUI

/// One pad transfer and the verify-code compare (SPEC-v0 5, crates/vernam-ffi Install rule).
///
/// Every way ends the same: both phones show 4 words and 12 digits; only "They match" on this
/// phone makes the pad the chat's pad. "They don't match", Cancel or leaving the screen shreds
/// it. Every byte on the link is authenticated ciphertext (the QR secret or the 10-digit code is
/// the key). The link is local only (SPEC-v0 5.11): the same Wi-Fi, a hotspot or a cable, or no
/// link at all: optical, screen to camera (SPEC-v0 5.13). The courier file is gone from the app
/// (2026-12-09): a share sheet can carry it over the internet. When the chat already has a pad,
/// the transfer is a top-up keyed and authenticated with it (SPEC-v0 5.14,
/// `VernamTransferSession.existingPad`).
final class VernamTransferViewController: OWSViewController {

    enum Operation {
        /// Receiver: QR with this phone's `ip:port` (same Wi-Fi, or a hotspot either phone runs).
        case receiveQR
        /// Receiver: a 10-digit code plus this phone's address, typed on the sender.
        case receiveCode
        /// Sender: the receiver's QR was scanned.
        case sendQR(qrText: String)
        /// Sender: the receiver's code and address were typed.
        case sendCode(code: String, hints: [String])
        /// Party-internal copy (SPEC-v0 2.10): my linked computer's QR was scanned; send it this
        /// phone's pad and pad device `device`'s state over the LAN.
        case sendDeviceQR(qrText: String, device: UInt32)
        /// The same with the computer's 10-digit code and address.
        case sendDeviceCode(code: String, hints: [String], device: UInt32)
        /// Sender, optical (SPEC-v0 5.13): this screen shows the pad frames to the other camera.
        case sendOptical
        /// Receiver, optical: this camera reads the other screen; this screen shows the
        /// acknowledgements.
        case receiveOptical

        var isOpticalSender: Bool {
            if case .sendOptical = self { return true }
            return false
        }

        var isOptical: Bool {
            switch self {
            case .sendOptical, .receiveOptical: return true
            default: return false
            }
        }

        /// The pad device number of a party-internal copy.
        var copyDevice: UInt32? {
            switch self {
            case .sendDeviceQR(_, let device), .sendDeviceCode(_, _, let device): return device
            default: return nil
            }
        }
    }

    private let operation: Operation
    private let transfer: VernamTransferSession
    private let peerName: String
    private let onFinish: () -> Void
    /// A party-internal copy that failed: try again with the new device number.
    private let onRetryDeviceCopy: (UInt32) -> Void
    private var retryDevice: UInt32?
    /// The device number of a failed or abandoned copy is revoked once (here or by the retry).
    private var copySettled = false
    private let queue = DispatchQueue(label: "chat.vernam.transfer", qos: .userInitiated)
    private var joinedSSID: String?
    private var verified = false
    /// A QR or 10-digit code is on screen and still valid (no sender connected yet).
    private var secretShown = false
    /// Why the transfer stopped, when this screen stopped it (a screenshot of the QR).
    private var abortReason: String?
    private var screenshotObserver: NSObjectProtocol?
    /// The optical transfer in progress, and the brightness to restore after it.
    private var opticalDriver: VernamOpticalDriver?
    private var savedBrightness: CGFloat?

    private let stack = UIStackView()
    private let infoLabel = UILabel()
    private let qrImageView = UIImageView()
    /// The 10-digit code of a code receive (secret until used).
    private let codeLabel = UILabel()
    private let progressView = UIProgressView(progressViewStyle: .default)
    private let statusLabel = UILabel()
    private let wordsLabel = UILabel()
    private let digitsLabel = UILabel()
    private let matchButton = UIButton(type: .system)
    private let mismatchButton = UIButton(type: .system)
    private let actionButton = UIButton(type: .system)
    /// The cable hint before a TCP transfer. No "Wired" label after it: SPEC-v0 5.12 keeps any
    /// wired claim until a test on real devices.
    private let linkLabel = UILabel()
    /// Optical: starts the full-screen part once the phones are in place.
    private let startButton = UIButton(type: .system)
    /// Optical: the frames, full screen on black, scaled by a whole number only.
    private let opticalImageView = UIImageView()
    private var opticalImageWidth: NSLayoutConstraint?
    private var opticalImageHeight: NSLayoutConstraint?
    private let opticalCanvas = UIView()
    private lazy var opticalShield = VernamCaptureShield(content: opticalCanvas)
    private let opticalOverlay = UIView()
    private let opticalStatusLabel = UILabel()
    private let opticalStopButton = UIButton(type: .system)
    /// The QR code and the 10-digit code (research 17 B6).
    private lazy var secretShield = VernamCaptureShield(content: secretStack)
    private let secretStack = UIStackView()
    /// The verify words and digits.
    private lazy var verifyShield = VernamCaptureShield(content: verifyStack)
    private let verifyStack = UIStackView()

    init(
        operation: Operation,
        parties: VernamPadParties,
        peerName: String,
        onRetryDeviceCopy: @escaping (UInt32) -> Void = { _ in },
        onFinish: @escaping () -> Void,
    ) {
        self.operation = operation
        self.transfer = VernamTransferSession(parties: parties)
        self.peerName = peerName
        self.onRetryDeviceCopy = onRetryDeviceCopy
        self.onFinish = onFinish
        super.init()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .Signal.background
        navigationItem.leftBarButtonItem = .cancelButton { [weak self] in self?.cancelAndClose() }
        buildViews()
        screenshotObserver = NotificationCenter.default.addObserver(forName: UIApplication.userDidTakeScreenshotNotification, object: nil, queue: .main) { [weak self] _ in
            self?.didTakeScreenshot()
        }
        start()
    }

    deinit {
        if let screenshotObserver { NotificationCenter.default.removeObserver(screenshotObserver) }
        opticalDriver?.stop()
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

        for label in [infoLabel, statusLabel, wordsLabel, digitsLabel, codeLabel, linkLabel] {
            label.numberOfLines = 0
            label.textAlignment = .center
            label.textColor = .Signal.label
        }
        infoLabel.font = .dynamicTypeBody
        statusLabel.font = .dynamicTypeFootnote
        statusLabel.textColor = .Signal.secondaryLabel
        wordsLabel.font = .systemFont(ofSize: 26, weight: .semibold)
        digitsLabel.font = .monospacedDigitSystemFont(ofSize: 22, weight: .regular)
        codeLabel.font = .monospacedDigitSystemFont(ofSize: 30, weight: .semibold)
        codeLabel.isHidden = true
        linkLabel.font = .dynamicTypeFootnote
        linkLabel.textColor = .Signal.secondaryLabel
        linkLabel.text = OWSLocalizedString("VERNAM_TRANSFER_CABLE_HINT", comment: "Note on the pad transfer screen: how to send the pad over a cable.")
        linkLabel.isHidden = operation.isOptical
        startButton.setTitle(OWSLocalizedString("VERNAM_TRANSFER_OPTICAL_START", comment: "Button that starts an optical pad transfer once both phones face each other."), for: .normal)
        startButton.titleLabel?.font = .dynamicTypeHeadline
        startButton.addTarget(self, action: #selector(didTapStartOptical), for: .touchUpInside)
        startButton.isHidden = true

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
        for (inner, views) in [(secretStack, [qrImageView, codeLabel]), (verifyStack, [wordsLabel, digitsLabel])] {
            inner.axis = .vertical
            inner.spacing = 14
            views.forEach { inner.addArrangedSubview($0) }
        }
        for v in [infoLabel, secretShield, progressView, statusLabel, linkLabel, startButton, actionButton, verifyShield, matchButton, mismatchButton] {
            stack.addArrangedSubview(v)
        }
        if operation.isOptical { buildOpticalOverlay() }
        refreshShields()
    }

    /// Full screen, black, above everything (the navigation bar is hidden while it shows).
    /// The frames sit behind the same capture shield as the QR code: the pairing frame carries
    /// the pairing secret, and a recording of the frames weakens the pad (SPEC-v0 5.13).
    private func buildOpticalOverlay() {
        opticalOverlay.backgroundColor = .black
        opticalOverlay.isHidden = true
        view.addSubview(opticalOverlay)
        opticalOverlay.autoPinEdgesToSuperviewEdges()
        opticalCanvas.backgroundColor = .black
        opticalOverlay.addSubview(opticalShield)
        opticalShield.autoPinEdgesToSuperviewEdges()
        opticalImageView.contentMode = .scaleToFill
        opticalImageView.layer.magnificationFilter = .nearest
        opticalImageView.layer.minificationFilter = .nearest
        opticalImageView.translatesAutoresizingMaskIntoConstraints = false
        opticalCanvas.addSubview(opticalImageView)
        opticalImageView.autoCenterInSuperview()
        opticalImageWidth = opticalImageView.autoSetDimension(.width, toSize: 0)
        opticalImageHeight = opticalImageView.autoSetDimension(.height, toSize: 0)
        opticalStatusLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        opticalStatusLabel.textColor = UIColor(white: 0.5, alpha: 1)
        opticalStatusLabel.textAlignment = .center
        opticalStatusLabel.numberOfLines = 0
        opticalOverlay.addSubview(opticalStatusLabel)
        opticalStatusLabel.autoPinEdge(toSuperviewSafeArea: .bottom, withInset: 4)
        opticalStatusLabel.autoPinEdge(toSuperviewSafeArea: .leading, withInset: 12)
        opticalStatusLabel.autoPinEdge(toSuperviewSafeArea: .trailing, withInset: 12)
        opticalStopButton.setTitle(CommonStrings.cancelButton, for: .normal)
        opticalStopButton.setTitleColor(UIColor(white: 0.6, alpha: 1), for: .normal)
        opticalStopButton.addTarget(self, action: #selector(didTapStopOptical), for: .touchUpInside)
        opticalOverlay.addSubview(opticalStopButton)
        opticalStopButton.autoPinEdge(toSuperviewSafeArea: .top, withInset: 4)
        opticalStopButton.autoPinEdge(toSuperviewSafeArea: .leading, withInset: 12)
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
            }, describe: { _, hints in
                String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_TRANSFER_CODE_INFO_FORMAT", comment: "Instructions when receiving a pad by code; the code is shown above. Embeds an address and an optional line of other addresses."), hints.first ?? "-", hints.count > 1 ? String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_TRANSFER_CODE_MORE_FORMAT", comment: "Extra line of other addresses when receiving a pad by code. Embeds a list of addresses."), hints.dropFirst().joined(separator: ", ")) : "")
            }, showQR: false, transfer: { t, progress in try t.receive(progress: progress) })
        case .sendQR(let qrText):
            title = OWSLocalizedString("VERNAM_TRANSFER_SEND_TITLE", comment: "Title of the screen that sends a pad.")
            infoLabel.text = String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_TRANSFER_SENDING_FORMAT", comment: "Status while a pad is sent. Embeds the contact name."), self.peerName)
            sendJoiningHotspot(qrText: qrText)
        case .sendCode(let code, let hints):
            title = OWSLocalizedString("VERNAM_TRANSFER_SEND_TITLE", comment: "Title of the screen that sends a pad.")
            infoLabel.text = String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_TRANSFER_SENDING_FORMAT", comment: "Status while a pad is sent. Embeds the contact name."), self.peerName)
            runTransfer { t, progress in try t.sendCode(code: code, hints: hints, progress: progress) }
        case .sendDeviceQR(let qrText, let device):
            title = OWSLocalizedString("VERNAM_DEVICES_COPY_SCREEN_TITLE", comment: "Title of the screen that sends a pad copy to a linked device.")
            infoLabel.text = OWSLocalizedString("VERNAM_DEVICES_COPY_SENDING", comment: "Status while a pad copy is sent to a linked device.")
            runTransfer { t, progress in try t.sendDeviceQR(qrText: qrText, device: device, progress: progress) }
        case .sendDeviceCode(let code, let hints, let device):
            title = OWSLocalizedString("VERNAM_DEVICES_COPY_SCREEN_TITLE", comment: "Title of the screen that sends a pad copy to a linked device.")
            infoLabel.text = OWSLocalizedString("VERNAM_DEVICES_COPY_SENDING", comment: "Status while a pad copy is sent to a linked device.")
            runTransfer { t, progress in try t.sendDeviceCode(code: code, hints: hints, device: device, progress: progress) }
        case .sendOptical:
            title = OWSLocalizedString("VERNAM_TRANSFER_SEND_TITLE", comment: "Title of the screen that sends a pad.")
            prepareOptical()
        case .receiveOptical:
            title = OWSLocalizedString("VERNAM_TRANSFER_RECEIVE_TITLE", comment: "Title of the screen that receives a pad.")
            prepareOptical()
        }
    }

    // MARK: Optical (SPEC-v0 5.13)

    /// Looks up the existing pad (a top-up or not) and shows the instructions and Start.
    private func prepareOptical() {
        let t = transfer
        let sending = operation.isOpticalSender
        let peerName = self.peerName
        queue.async {
            let topUp: Bool
            var frames: UInt64?
            do {
                topUp = try t.isTopUp()
                if sending {
                    let have = VernamEntropyHub.shared.pending?.byteCount ?? 0
                    frames = VernamTransferSession.opticalFrames(sourceBytes: have)
                    guard frames != nil else {
                        throw VernamTransferFailure.opticalTooSmall(have: have, need: VernamTransferSession.opticalMinSourceBytes)
                    }
                }
            } catch {
                DispatchQueue.main.async { self.fail(error) }
                return
            }
            DispatchQueue.main.async {
                var lines = [String]()
                if sending, let frames {
                    let padBytes = VernamTransferSession.opticalPadBytes(frames: frames)
                    let minutes = max(1, Int((VernamOpticalPlan.estimatedSeconds(frames: frames, framesPerSecond: 1 / VernamOpticalDriver.frameInterval) / 60).rounded(.up)))
                    lines.append(String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_TRANSFER_OPTICAL_SEND_INFO_FORMAT", comment: "Instructions before an optical pad transfer on the sending phone. Embeds a byte size and a number of minutes."), Self.bytes(padBytes), String(minutes)))
                } else {
                    lines.append(OWSLocalizedString("VERNAM_TRANSFER_OPTICAL_RECEIVE_INFO", comment: "Instructions before an optical pad transfer on the receiving phone."))
                }
                lines.append(OWSLocalizedString("VERNAM_TRANSFER_OPTICAL_BOX", comment: "Security note before an optical pad transfer (SPEC-v0 5.13): the box, and what a recording of the screen means."))
                if topUp {
                    lines.append(String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_TRANSFER_OPTICAL_TOPUP_FORMAT", comment: "Note before an optical pad transfer that tops up an existing pad (SPEC-v0 5.14). Embeds the contact name."), peerName))
                }
                self.infoLabel.text = lines.joined(separator: "\n\n")
                self.startButton.isHidden = false
            }
        }
    }

    @objc
    private func didTapStartOptical() {
        startButton.isHidden = true
        let t = transfer
        let sending = operation.isOpticalSender
        let screen = view.window?.screen ?? UIScreen.main
        let sidePoints = min(view.bounds.width, view.bounds.height)
        let sidePx = UInt32(max(1, (sidePoints * screen.scale).rounded(.down)))
        statusLabel.text = OWSLocalizedString("VERNAM_TRANSFER_OPTICAL_STARTING", comment: "Status while an optical pad transfer starts the camera.")
        queue.async {
            let driver: VernamOpticalDriver
            do {
                driver = try t.makeOpticalDriver(sending: sending, sidePx: sidePx)
            } catch {
                DispatchQueue.main.async { self.fail(error) }
                return
            }
            DispatchQueue.main.async {
                guard self.abortReason == nil else { return }
                self.runOptical(driver, screen: screen)
            }
        }
    }

    private func runOptical(_ driver: VernamOpticalDriver, screen: UIScreen) {
        opticalDriver = driver
        // The frames are pad material (and the first one carries the pairing secret): a
        // screenshot from here on stops the transfer.
        secretShown = true
        enterOpticalScreen(screen)
        driver.onImage = { [weak self] frame in self?.showOpticalImage(frame, screen: screen) }
        driver.onProgress = { [weak self] progress in self?.showOpticalProgress(progress) }
        driver.onFailure = { [weak self] error in self?.fail(error) }
        driver.onComplete = { [weak self, weak driver] in
            guard let driver else { return }
            self?.finishOptical(driver)
        }
        driver.start()
    }

    private func finishOptical(_ driver: VernamOpticalDriver) {
        leaveOpticalScreen()
        let t = transfer
        queue.async {
            do {
                let code = try t.finishOptical(driver)
                DispatchQueue.main.async { self.showVerify(code) }
            } catch {
                DispatchQueue.main.async { self.fail(error) }
            }
        }
    }

    private func enterOpticalScreen(_ screen: UIScreen) {
        navigationController?.setNavigationBarHidden(true, animated: false)
        opticalOverlay.isHidden = false
        view.bringSubviewToFront(opticalOverlay)
        if savedBrightness == nil { savedBrightness = screen.brightness }
        screen.brightness = 1
        UIApplication.shared.isIdleTimerDisabled = true
    }

    private func leaveOpticalScreen() {
        opticalDriver?.stop()
        opticalOverlay.isHidden = true
        opticalImageView.image = nil
        navigationController?.setNavigationBarHidden(false, animated: false)
        if let savedBrightness {
            (view.window?.screen ?? UIScreen.main).brightness = savedBrightness
            self.savedBrightness = nil
        }
        UIApplication.shared.isIdleTimerDisabled = false
    }

    /// Shown at a whole-number multiple of the frame's pixels, nearest-neighbour.
    private func showOpticalImage(_ frame: VernamOpticalDriver.Frame, screen: UIScreen) {
        let scale = screen.scale
        let available = Int((min(view.bounds.width, view.bounds.height) * scale).rounded(.down))
        let factor = CGFloat(VernamOpticalPlan.integerScale(imagePixels: frame.width, screenPixels: available))
        opticalImageWidth?.constant = CGFloat(frame.width) * factor / scale
        opticalImageHeight?.constant = CGFloat(frame.height) * factor / scale
        opticalImageView.image = UIImage(cgImage: frame.image, scale: 1, orientation: .up)
    }

    private func showOpticalProgress(_ progress: VernamOpticalDriver.Progress) {
        opticalStatusLabel.text = progress.pairing
            ? OWSLocalizedString("VERNAM_TRANSFER_OPTICAL_PAIRING", comment: "Optical pad transfer status: the two phones look for each other.")
            : String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_TRANSFER_OPTICAL_PROGRESS_FORMAT", comment: "Optical pad transfer progress. Embeds frames confirmed, frames in the pad and frames missed."), String(progress.framesConfirmed), String(progress.targetFrames), String(progress.framesLost))
    }

    @objc
    private func didTapStopOptical() {
        cancelAndClose()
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
                    guard self.abortReason == nil else { return }
                    if showQR {
                        self.showQR(secret)
                    } else {
                        self.codeLabel.text = Self.groupDigits(secret)
                        self.codeLabel.isHidden = false
                        self.refreshShields()
                    }
                    self.secretShown = true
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
        _ body: @escaping (VernamTransferSession, @escaping (UInt64, UInt64) -> Void) throws -> VernamVerifyCode,
    ) {
        let t = transfer
        progressView.isHidden = false
        progressView.progress = 0
        queue.async {
            do {
                let code = try body(t) { done, total in
                    DispatchQueue.main.async {
                        // A sender connected: the QR or code is used up.
                        self.secretShown = false
                        self.progressView.progress = total == 0 ? 0 : Float(Double(done) / Double(total))
                        self.statusLabel.text = String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_TRANSFER_PROGRESS_FORMAT", comment: "Transfer progress. Embeds two byte sizes."), Self.bytes(done), Self.bytes(total))
                    }
                }
                DispatchQueue.main.async {
                    self.showVerify(code)
                }
            } catch {
                DispatchQueue.main.async { self.fail(error) }
            }
        }
    }

    private func showVerify(_ code: VernamVerifyCode) {
        leaveHotspot()
        secretShown = false
        qrImageView.isHidden = true
        codeLabel.isHidden = true
        progressView.isHidden = true
        actionButton.isHidden = true
        if operation.copyDevice != nil {
            infoLabel.text = OWSLocalizedString("VERNAM_DEVICES_COPY_VERIFY", comment: "Instructions after a pad copy was sent to a linked device: compare the code with the computer.")
        } else {
            infoLabel.text = String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_TRANSFER_VERIFY_FORMAT", comment: "Instructions after a pad transfer. Embeds a byte size, the grade description and the contact name."), Self.bytes(code.padBytes), VernamPadService.gradeLabel(code.grade), peerName)
        }
        statusLabel.text = code.authenticatedByExistingPad
            ? String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_TRANSFER_TOPUP_VERIFIED_FORMAT", comment: "Note after a pad top-up (SPEC-v0 5.14): the new pad was authenticated with the pad already shared with the contact. Embeds the contact name."), peerName)
            : nil
        wordsLabel.text = code.words.joined(separator: " ")
        digitsLabel.text = Self.groupDigits(code.digits)
        for v in [wordsLabel, digitsLabel, matchButton, mismatchButton] {
            v.isHidden = false
        }
        linkLabel.isHidden = true
        refreshShields()
    }

    // MARK: Actions

    @objc
    private func didTapMatch() {
        if operation.copyDevice != nil {
            // Nothing to install here: the computer confirms its copy on its own screen.
            verified = true
            onFinish()
            close()
            return
        }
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
        if let device = operation.copyDevice {
            mismatchAfterCopy(device)
            return
        }
        let alert = UIAlertController(
            title: OWSLocalizedString("VERNAM_TRANSFER_DIFFER_TITLE", comment: "Title of the alert after the user taps They don't match."),
            message: OWSLocalizedString("VERNAM_TRANSFER_DIFFER_MESSAGE", comment: "Message of the alert after the user taps They don't match."),
            preferredStyle: .alert,
        )
        alert.addAction(UIAlertAction(title: CommonStrings.okButton, style: .default) { _ in
            self.cancelAndClose()
        })
        present(alert, animated: true)
    }

    /// A copy whose codes differ: the whole pad (every unused byte, both parties) and the
    /// snapshot already left this phone, to a receiver that is not my computer. Revoking the
    /// device number stops only that number from sending; the live pad stays readable to the
    /// receiver. So the pad is always retired, the same as on Android (2026-12-07): keeping an
    /// exposed pad would let the receiver read every later message. The alert only explains.
    private func mismatchAfterCopy(_ device: UInt32) {
        // Retire at once, before any tap: a kill while the alert is up must not leave the pad live.
        revokeCopy(device, thenRetire: true)
        let alert = UIAlertController(
            title: OWSLocalizedString("VERNAM_TRANSFER_DIFFER_TITLE", comment: "Title of the alert after the user taps They don't match."),
            message: String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_DEVICES_COPY_DIFFER_MESSAGE_FORMAT", comment: "Message of the alert after a pad copy to a linked device shows different codes. Embeds the contact name."), peerName),
            preferredStyle: .alert,
        )
        alert.addAction(UIAlertAction(title: CommonStrings.okButton, style: .default) { _ in
            self.cancelAndClose()
        })
        present(alert, animated: true)
    }

    /// Revokes a party-internal copy that failed or did not match, and sends the `REVOKE`s.
    /// `thenRetire`: the copy went to someone else, so the pad is retired too (`RETIRE` queued
    /// to the peer and my devices, then shredded here).
    private func revokeCopy(_ device: UInt32, thenRetire: Bool = false) {
        guard !copySettled else { return }
        copySettled = true
        let peerAci = transfer.parties.peerAci
        let finish = onFinish
        queue.async {
            do {
                try VernamLinkedDevices.revoke(peerAci: peerAci, device: device)
            } catch {
                Logger.warn("Vernam: linked device \(device) not revoked: \(error)")
            }
            if thenRetire {
                do {
                    try VernamPadService.retire(peerAci: peerAci)
                } catch {
                    Logger.warn("Vernam: exposed pad not retired: \(error)")
                    DispatchQueue.main.async {
                        OWSActionSheets.showActionSheet(
                            title: OWSLocalizedString("VERNAM_DEVICES_COPY_DIFFER_NOT_RETIRED", comment: "Error after a pad copy showed different codes and the exposed pad could not be retired: retire it on the pad screen."),
                            message: "\(error)",
                        )
                    }
                }
            }
            DispatchQueue.main.async { finish() }
        }
    }

    @objc
    private func didTapAction() {
        if let device = retryDevice {
            // A failed copy: a new device number with the same share, then choose the way again.
            retryDevice = nil
            // Settled while the retry runs, so a teardown does not revoke it a second time.
            copySettled = true
            let peerAci = transfer.parties.peerAci
            let retry = onRetryDeviceCopy
            let finish = onFinish
            queue.async {
                do {
                    let next = try VernamLinkedDevices.reassignAfterFailedCopy(peerAci: peerAci, failedDevice: device)
                    DispatchQueue.main.async {
                        finish()
                        self.close()
                        retry(next)
                    }
                } catch {
                    DispatchQueue.main.async {
                        // Not settled: Try Again stays, and leaving revokes the failed number.
                        self.copySettled = false
                        self.fail(error)
                    }
                }
            }
            return
        }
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
        if operation.isOptical { leaveOpticalScreen() }
        queue.async {
            if !confirmed { t.discard() }
        }
        if let device = operation.copyDevice, !confirmed {
            // A copy left without "They match": its device number is never used (SPEC-v0 2.10).
            revokeCopy(device)
        }
        leaveHotspot()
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
        if operation.isOptical {
            leaveOpticalScreen()
            startButton.isHidden = true
            // The receiver may have stored frames already, the sender spent its bytes: shred.
            let t = transfer
            queue.async { t.discard() }
        }
        secretShown = false
        progressView.isHidden = true
        qrImageView.isHidden = true
        codeLabel.isHidden = true
        wordsLabel.isHidden = true
        digitsLabel.isHidden = true
        matchButton.isHidden = true
        mismatchButton.isHidden = true
        linkLabel.isHidden = true
        refreshShields()
        infoLabel.text = String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_TRANSFER_FAILED_FORMAT", comment: "Shown when a pad transfer fails. Embeds the reason."), abortReason ?? "\(error)")
        statusLabel.text = nil
        if let device = operation.copyDevice, !verified, !copySettled {
            // A party-internal copy runs once per device number (SPEC-v0 2.10): the retry takes
            // a new number, and the failed one is revoked.
            retryDevice = device
            statusLabel.text = OWSLocalizedString("VERNAM_DEVICES_COPY_FAILED_NOTE", comment: "Note after a failed pad copy to a linked device: a retry uses a new device number.")
            showAction(OWSLocalizedString("VERNAM_DEVICES_COPY_RETRY", comment: "Button that retries a failed pad copy to a linked device with a new device number."))
            return
        }
        showAction(OWSLocalizedString("VERNAM_TRANSFER_CLOSE", comment: "Button that closes the pad transfer screen after a failure."))
    }

    private func showAction(_ title: String) {
        actionButton.setTitle(title, for: .normal)
        actionButton.isHidden = false
    }

    private func showQR(_ text: String) {
        qrImageView.image = Self.qrImage(text)
        qrImageView.isHidden = qrImageView.image == nil
        refreshShields()
    }

    // MARK: Capture (research 17 B6)

    /// An empty shield is hidden, so the stack keeps no gap for it.
    private func refreshShields() {
        secretShield.isHidden = qrImageView.isHidden && codeLabel.isHidden
        verifyShield.isHidden = wordsLabel.isHidden && digitsLabel.isHidden
    }

    /// A screenshot while a QR or code is valid may hold the secret (the secure layer is not a
    /// public API and may fail): stop the transfer, so that QR or code is never used. The user
    /// starts again with a new one.
    private func didTakeScreenshot() {
        guard secretShown, abortReason == nil else { return }
        abortReason = OWSLocalizedString("VERNAM_TRANSFER_SCREENSHOT_ABORT", comment: "Shown when a screenshot was taken while a pad transfer QR code or code was on screen; the transfer stopped.")
        transfer.cancel()
        opticalDriver?.stop()
        fail(VernamTransferFailure.transfer(abortReason ?? ""))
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
