//
// Copyright 2026 Vernam contributors
// SPDX-License-Identifier: AGPL-3.0-only
//

import AVFoundation
import SignalServiceKit
import SignalUI

/// "Make pad bytes with the camera" (SPEC-v0 4, docs/integration/ios.md 8).
///
/// Bayer RAW frames at fixed ISO and exposure go to `vernam-entropy` through the FFI. Two ways
/// to light the sensor (v0 needs a lit sensor; a covered lens is not supported):
/// - **Lit scene:** the back camera, out of focus, on a flat evenly lit surface (a wall, a sheet
///   of paper) in steady light. Calibration asks for 4 brightness levels by hand.
/// - **Face-down:** the phone lies face-down on white paper; this screen turns white and lights
///   the paper, and the front camera sees it. The screen steps its brightness for the 4
///   calibration levels and runs by itself, then vibrates.
/// Frames stay in memory (a centred crop), never on disk. Grade 0 only when the core's report
/// says so (`report.grade`): SP 800-90B alarms at their design rate do not cost it, any other
/// health failure does. Mixing with the system generator (grade 1) is an explicit choice.
/// Strings: VERNAM_ENTROPY_* in en.lproj/Localizable.strings; the numeric report lines are
/// diagnostics and stay as they are.
final class VernamEntropyViewController: OWSViewController {

    enum Mode: Int { case litScene, faceDown }

    /// Crop side in pixels: the calibrator keeps every calibration frame in memory
    /// (4 levels x 6 frames x 4.5 MB at 1536).
    static let cropSide = 1536
    static let framesPerLevel = 6
    static let levels = 4
    static let padSizes: [UInt64] = [16 << 20, 32 << 20, 64 << 20]

    private let camera = VernamRawCamera()
    private let cameraQueue = DispatchQueue(label: "chat.vernam.entropy.ffi", qos: .userInitiated)
    private var mode: Mode = .litScene
    private var iso: Float = 400
    private var exposureSeconds: Double = 1.0 / 30
    private var session: VernamEntropySession?
    private var runTask: Task<Void, Never>?
    private var savedBrightness: CGFloat?
    private var lastEvents: [String] = []
    private let onPadBytesReady: () -> Void

    // Views
    private let stack = UIStackView()
    private let modeControl = UISegmentedControl(items: [
        OWSLocalizedString("VERNAM_ENTROPY_MODE_LIT", comment: "Camera mode for making pad bytes: the back camera sees a lit surface."),
        OWSLocalizedString("VERNAM_ENTROPY_MODE_FACE_DOWN", comment: "Camera mode for making pad bytes: the phone lies face-down on white paper."),
    ])
    private let guidanceLabel = UILabel()
    private let cameraLabel = UILabel()
    private let isoSlider = UISlider()
    private let isoLabel = UILabel()
    private let exposureSlider = UISlider()
    private let exposureLabel = UILabel()
    private let brightnessLabel = UILabel()
    private let calibrationLabel = UILabel()
    private let reportLabel = UILabel()
    private let eventsLabel = UILabel()
    private let sizeControl = UISegmentedControl(items: ["16 MiB", "32 MiB", "64 MiB"])
    private let checkButton = UIButton(type: .system)
    private let calibrateButton = UIButton(type: .system)
    private let collectButton = UIButton(type: .system)
    private let continueButton = UIButton(type: .system)
    private let saveButton = UIButton(type: .system)
    private let mixButton = UIButton(type: .system)
    private let whiteOverlay = UIView()

    init(onPadBytesReady: @escaping () -> Void) {
        self.onPadBytesReady = onPadBytesReady
        super.init()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = OWSLocalizedString("VERNAM_ENTROPY_TITLE", comment: "Title of the screen that makes pad bytes with the camera.")
        view.backgroundColor = .Signal.background
        navigationItem.leftBarButtonItem = .cancelButton { [weak self] in self?.close() }
        buildViews()
        selectMode(.litScene)
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        stopRun()
        camera.stop()
        restoreScreen()
    }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .portrait }

    // MARK: Layout

    private func buildViews() {
        let scroll = UIScrollView()
        view.addSubview(scroll)
        scroll.autoPinEdgesToSuperviewEdges()
        stack.axis = .vertical
        stack.spacing = 12
        stack.isLayoutMarginsRelativeArrangement = true
        stack.layoutMargins = UIEdgeInsets(top: 16, left: 16, bottom: 32, right: 16)
        scroll.addSubview(stack)
        stack.autoPinEdgesToSuperviewEdges()
        stack.autoMatch(.width, to: .width, of: scroll)

        modeControl.addTarget(self, action: #selector(modeChanged), for: .valueChanged)
        stack.addArrangedSubview(modeControl)
        for label in [guidanceLabel, cameraLabel, isoLabel, exposureLabel, brightnessLabel, calibrationLabel, reportLabel, eventsLabel] {
            label.numberOfLines = 0
            label.font = .dynamicTypeFootnote
            label.textColor = .Signal.label
        }
        guidanceLabel.font = .dynamicTypeBody
        reportLabel.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        eventsLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        eventsLabel.textColor = .Signal.secondaryLabel

        stack.addArrangedSubview(guidanceLabel)
        stack.addArrangedSubview(cameraLabel)
        stack.addArrangedSubview(isoLabel)
        isoSlider.addTarget(self, action: #selector(settingsChanged), for: .valueChanged)
        stack.addArrangedSubview(isoSlider)
        stack.addArrangedSubview(exposureLabel)
        exposureSlider.addTarget(self, action: #selector(settingsChanged), for: .valueChanged)
        stack.addArrangedSubview(exposureSlider)

        configure(checkButton, OWSLocalizedString("VERNAM_ENTROPY_CHECK", comment: "Button that measures the brightness of one camera frame."), #selector(checkBrightness))
        configure(calibrateButton, OWSLocalizedString("VERNAM_ENTROPY_CALIBRATE", comment: "Button that calibrates the camera at 4 brightness levels."), #selector(calibrate))
        stack.addArrangedSubview(checkButton)
        stack.addArrangedSubview(brightnessLabel)
        stack.addArrangedSubview(calibrateButton)
        stack.addArrangedSubview(calibrationLabel)

        let sizeLabel = UILabel()
        sizeLabel.text = OWSLocalizedString("VERNAM_ENTROPY_PAD_SIZE", comment: "Label above the pad size choice.")
        sizeLabel.font = .dynamicTypeFootnote
        stack.addArrangedSubview(sizeLabel)
        sizeControl.selectedSegmentIndex = 0
        sizeControl.addTarget(self, action: #selector(refreshButtons), for: .valueChanged)
        stack.addArrangedSubview(sizeControl)

        configure(collectButton, OWSLocalizedString("VERNAM_ENTROPY_START", comment: "Button that starts collecting camera noise for pad bytes."), #selector(toggleCollect))
        configure(continueButton, OWSLocalizedString("VERNAM_ENTROPY_CONTINUE", comment: "Button that continues collecting after health failures stopped it."), #selector(continueAfterHalt))
        configure(saveButton, OWSLocalizedString("VERNAM_ENTROPY_KEEP", comment: "Button that keeps the collected bytes as a grade 0 pad."), #selector(saveGradeZero))
        configure(mixButton, OWSLocalizedString("VERNAM_ENTROPY_MIX", comment: "Button that mixes the collected bytes with the system generator and keeps them."), #selector(saveMixed))
        stack.addArrangedSubview(collectButton)
        stack.addArrangedSubview(reportLabel)
        stack.addArrangedSubview(continueButton)
        stack.addArrangedSubview(saveButton)
        stack.addArrangedSubview(mixButton)
        stack.addArrangedSubview(eventsLabel)

        whiteOverlay.backgroundColor = .white
        whiteOverlay.isHidden = true
        let overlayLabel = UILabel()
        overlayLabel.text = OWSLocalizedString("VERNAM_ENTROPY_OVERLAY", comment: "Text on the white screen in face-down mode.")
        overlayLabel.textColor = .lightGray
        overlayLabel.numberOfLines = 0
        overlayLabel.textAlignment = .center
        whiteOverlay.addSubview(overlayLabel)
        overlayLabel.autoCenterInSuperview()
        overlayLabel.autoSetDimension(.width, toSize: 260)
        whiteOverlay.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(overlayTapped)))
        view.addSubview(whiteOverlay)
        whiteOverlay.autoPinEdgesToSuperviewEdges()
    }

    private func configure(_ button: UIButton, _ title: String, _ action: Selector) {
        button.setTitle(title, for: .normal)
        button.titleLabel?.numberOfLines = 0
        button.contentHorizontalAlignment = .leading
        button.addTarget(self, action: action, for: .touchUpInside)
    }

    // MARK: Mode and settings

    @objc
    private func modeChanged() {
        selectMode(Mode(rawValue: modeControl.selectedSegmentIndex) ?? .litScene)
    }

    private func selectMode(_ new: Mode) {
        stopRun()
        mode = new
        modeControl.selectedSegmentIndex = new.rawValue
        closeSession()
        switch new {
        case .litScene:
            guidanceLabel.text = OWSLocalizedString("VERNAM_ENTROPY_GUIDE_LIT", comment: "Guidance for the lit scene camera mode.")
        case .faceDown:
            guidanceLabel.text = OWSLocalizedString("VERNAM_ENTROPY_GUIDE_FACE_DOWN", comment: "Guidance for the face-down camera mode.")
        }
        guard let device = VernamRawCamera.wideCamera(front: new == .faceDown) else {
            cameraLabel.text = OWSLocalizedString("VERNAM_ENTROPY_NO_CAMERA", comment: "Shown when the camera for the chosen mode is missing.")
            setControlsEnabled(false)
            return
        }
        do {
            try camera.configure(device)
            cameraLabel.text = "\(device.localizedName): Bayer RAW \(camera.cfa.rawValue.uppercased()), crop \(Self.cropSide) x \(Self.cropSide)"
            setControlsEnabled(true)
        } catch {
            cameraLabel.text = "\(error)"
            setControlsEnabled(false)
            return
        }
        let isoRange = camera.isoRange
        isoSlider.minimumValue = isoRange.lowerBound
        isoSlider.maximumValue = isoRange.upperBound
        iso = min(max(iso, isoRange.lowerBound), isoRange.upperBound)
        isoSlider.value = iso
        let er = camera.exposureRange
        exposureSlider.minimumValue = Float(log10(max(er.lowerBound, 0.001)))
        exposureSlider.maximumValue = Float(log10(min(er.upperBound, 0.1)))
        exposureSeconds = min(max(exposureSeconds, er.lowerBound), min(er.upperBound, 0.1))
        exposureSlider.value = Float(log10(exposureSeconds))
        settingsChanged()
    }

    @objc
    private func settingsChanged() {
        iso = isoSlider.value.rounded()
        exposureSeconds = pow(10, Double(exposureSlider.value))
        isoLabel.text = String(format: "ISO %.0f", iso)
        exposureLabel.text = String(format: OWSLocalizedString("VERNAM_ENTROPY_EXPOSURE_FORMAT", comment: "Camera exposure time label. Embeds milliseconds."), exposureSeconds * 1000)
        closeSession()
        refreshCalibration()
    }

    private var calibrationKey: String {
        let id = camera.device?.uniqueID ?? "none"
        return "\(id)-iso\(Int(iso))-exp\(Int((exposureSeconds * 1e6).rounded()))us-crop\(Self.cropSide)"
    }

    private func refreshCalibration() {
        if let info = VernamCalibrationStore.info(key: calibrationKey) {
            calibrationLabel.text = String(
                format: OWSLocalizedString("VERNAM_ENTROPY_CALIBRATED_FORMAT", comment: "Calibration summary. Keep every format specifier in order."),
                info.cleanPhases.map { $0 ? "1" : "0" }.joined(),
                info.gainStep,
                info.readNoiseE,
                info.signalMin,
                info.signalMax,
                info.hBound,
                info.maskedPixels,
            )
        } else if VernamCalibrationStore.isStale(key: calibrationKey) {
            calibrationLabel.text = OWSLocalizedString("VERNAM_ENTROPY_RECALIBRATE", comment: "Shown when the stored calibration was made by an older build and must be made again.")
        } else {
            calibrationLabel.text = OWSLocalizedString("VERNAM_ENTROPY_NOT_CALIBRATED", comment: "Shown when the camera setting has no calibration.")
        }
        refreshButtons()
    }

    private func setControlsEnabled(_ enabled: Bool) {
        for control in [isoSlider, exposureSlider, checkButton, calibrateButton, collectButton] as [UIControl] {
            control.isEnabled = enabled
        }
        refreshButtons()
    }

    @objc
    private func refreshButtons() {
        let calibrated = VernamCalibrationStore.info(key: calibrationKey) != nil
        let running = runTask != nil
        collectButton.isEnabled = calibrated && camera.device != nil
        collectButton.setTitle(
            running ? OWSLocalizedString("VERNAM_ENTROPY_STOP", comment: "Button that stops collecting camera noise.") : OWSLocalizedString("VERNAM_ENTROPY_START", comment: "Button that starts collecting camera noise for pad bytes."),
            for: .normal,
        )
        calibrateButton.isEnabled = !running && camera.device != nil
        checkButton.isEnabled = !running && camera.device != nil
        isoSlider.isEnabled = !running
        exposureSlider.isEnabled = !running
        modeControl.isEnabled = !running
        let report = try? session?.report()
        let target = Self.padSizes[max(0, sizeControl.selectedSegmentIndex)]
        let enough = (report?.bytesAvailable ?? 0) >= target
        saveButton.isEnabled = enough && report?.grade == 0
        mixButton.isEnabled = enough
        continueButton.isHidden = report?.halted != true
    }

    // MARK: Capture

    private func captureFrame() async throws -> VernamRawFrame {
        let requested = try await camera.lockExposure(seconds: exposureSeconds, iso: iso)
        let photo = try await camera.capture()
        return try camera.frame(from: photo, cropSide: Self.cropSide, requested: requested)
    }

    @objc
    private func checkBrightness() {
        runTask = Task { [weak self] in
            guard let self else { return }
            defer { self.runTask = nil; self.refreshButtons() }
            do {
                let frame = try await self.captureFrame()
                let b = VernamRawCamera.brightness(of: frame)
                self.brightnessLabel.text = String(
                    format: OWSLocalizedString("VERNAM_ENTROPY_BRIGHTNESS_FORMAT", comment: "Brightness check result. Keep every format specifier in order; the last one is a verdict sentence."),
                    b.meanAboveBlack, frame.blackLevel, frame.whiteLevel, b.clipped * 100,
                    b.clipped > 0.01
                        ? OWSLocalizedString("VERNAM_ENTROPY_TOO_BRIGHT", comment: "Brightness verdict.")
                        : (b.meanAboveBlack < 200
                            ? OWSLocalizedString("VERNAM_ENTROPY_TOO_DARK", comment: "Brightness verdict.")
                            : OWSLocalizedString("VERNAM_ENTROPY_BRIGHTNESS_OK", comment: "Brightness verdict: the brightness is good.")),
                )
            } catch {
                self.brightnessLabel.text = "\(error)"
            }
        }
        refreshButtons()
    }

    @objc
    private func calibrate() {
        let key = calibrationKey
        let device = "\(UIDevice.current.model) \(camera.device?.localizedName ?? "")"
        runTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.runTask = nil
                self.restoreScreen()
                self.refreshCalibration()
            }
            let run = VernamCalibrationRun(key: key, device: device)
            do {
                for level in 0..<Self.levels {
                    try await self.prepareLevel(level)
                    for i in 0..<Self.framesPerLevel {
                        try Task.checkCancellation()
                        self.calibrationLabel.text = String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_ENTROPY_CALIBRATING_FORMAT", comment: "Calibration progress. Embeds four numbers."), String(level + 1), String(Self.levels), String(i + 1), String(Self.framesPerLevel))
                        let frame = try await self.captureFrame()
                        try await self.onFFI { try run.addFrame(level: UInt32(level), frame: frame) }
                    }
                }
                self.calibrationLabel.text = OWSLocalizedString("VERNAM_ENTROPY_FITTING", comment: "Calibration progress after the last frame.")
                _ = try await self.onFFI { try run.finish() }
                self.closeSession()
                self.vibrate()
            } catch is CancellationError {
                self.calibrationLabel.text = OWSLocalizedString("VERNAM_ENTROPY_CALIBRATION_STOPPED", comment: "Shown when the user stopped the calibration.")
            } catch {
                self.vibrate()
                self.presentAlert(title: OWSLocalizedString("VERNAM_ENTROPY_CALIBRATION_FAILED", comment: "Alert title when the calibration failed."), message: "\(error)")
            }
        }
        refreshButtons()
    }

    /// Sets up brightness level `level` (0-based): the screen steps by itself in face-down
    /// mode; in lit-scene mode the user changes the light.
    private func prepareLevel(_ level: Int) async throws {
        switch mode {
        case .faceDown:
            lightScreen(brightness: CGFloat(level + 1) / CGFloat(Self.levels))
            try await Task.sleep(nanoseconds: 1_500_000_000)
        case .litScene:
            guard level > 0 else { return }
            vibrate()
            let go = await askToContinue(
                title: String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_ENTROPY_LEVEL_FORMAT", comment: "Title of the alert between calibration levels. Embeds two numbers."), String(level + 1), String(Self.levels)),
                message: OWSLocalizedString("VERNAM_ENTROPY_LEVEL_MESSAGE", comment: "Message of the alert between calibration levels."),
            )
            if !go { throw CancellationError() }
        }
    }

    @objc
    private func toggleCollect() {
        if runTask != nil {
            stopRun()
            return
        }
        if session == nil {
            do {
                session = try VernamEntropySession(calibrationKey: calibrationKey)
                lastEvents = []
            } catch {
                refreshCalibration()
                presentAlert(title: OWSLocalizedString("VERNAM_ENTROPY_CANNOT_COLLECT", comment: "Alert title when collecting cannot start."), message: "\(error)")
                return
            }
        }
        guard let session else { return }
        if mode == .faceDown { lightScreen(brightness: 1) }
        UIApplication.shared.isIdleTimerDisabled = true
        let target = Self.padSizes[max(0, sizeControl.selectedSegmentIndex)]
        runTask = Task { [weak self] in
            guard let self else { return }
            defer {
                UIApplication.shared.isIdleTimerDisabled = false
                self.restoreScreen()
                self.runTask = nil
                self.refreshButtons()
            }
            while !Task.isCancelled {
                do {
                    let frame = try await self.captureFrame()
                    _ = try await self.onFFI { try session.feed(frame) }
                } catch let failure as VernamEntropyFailure where failure.isLedgerOrBufferFull {
                    // The frame ledger failed (the collector refuses every later call), or the
                    // unread bytes reached the cap before the target: stop and say why.
                    self.lastEvents.insert("error: \(failure)", at: 0)
                    self.vibrate()
                    self.updateReport()
                    self.presentAlert(title: OWSLocalizedString("VERNAM_ENTROPY_CANNOT_COLLECT", comment: "Alert title when collecting cannot start."), message: "\(failure)")
                    break
                } catch {
                    self.lastEvents.insert("error: \(error)", at: 0)
                    if (try? session.report().halted) == true {
                        self.vibrate()
                        self.updateReport()
                        break
                    }
                }
                self.updateReport()
                if let available = try? session.report().bytesAvailable, available >= target {
                    self.vibrate()
                    break
                }
            }
        }
        refreshButtons()
    }

    @objc
    private func continueAfterHalt() {
        do {
            try session?.resetHalt()
        } catch {
            presentAlert(title: OWSLocalizedString("VERNAM_ENTROPY_CANNOT_CONTINUE", comment: "Alert title when collecting cannot continue after a stop."), message: "\(error)")
        }
        refreshButtons()
    }

    private func updateReport() {
        guard let session, let r = try? session.report() else { return }
        for event in session.events() {
            lastEvents.insert("\(event.title): \(event.detail)", at: 0)
        }
        lastEvents = Array(lastEvents.prefix(8))
        let grade: String
        switch r.grade {
        case 0?: grade = "0 (camera only)"
        case 1?: grade = "1 (mixed)"
        case let g?: grade = "\(g)"
        case nil: grade = "-"
        }
        var lines = [
            String(format: "Ready  %.2f MiB  (target %.0f MiB)", Double(r.bytesAvailable) / 1_048_576, Double(Self.padSizes[max(0, sizeControl.selectedSegmentIndex)]) / 1_048_576),
            "Frames \(r.frames)  pairs \(r.pairs)",
            "Blocks passed \(r.blocksPassed)  dropped \(r.blocksDropped)",
            "Dropped: \(r.droppedFailed) failed, \(r.droppedRolledBack) rolled back, \(r.droppedPartial) partial, \(r.droppedExtract) extract",
            String(format: "90B alarms %llu (bound %.1f)", r.alarms90b, r.alarms90bExpected),
            String(format: "Model alarms %llu (bound %.1f)  reuse alarms %llu (bound %.1f)", r.modelAlarms, r.modelAlarmsExpected, r.reuseAlarms, r.reuseAlarmsExpected),
            "Health failures \(r.failures)\(r.halted ? "  STOPPED" : "")",
            "Grade \(grade)",
        ]
        if let n = r.lastN, let k = r.lastK, let m = r.lastM {
            lines.append(String(format: "Last block n=%llu k=%.0f m=%llu eps=2^-%u", n, k, m, r.epsLog2))
        }
        lines.append(String(format: "min k %.0f  union eps 2^%.1f  delta 2^-%u  seed %@", r.minK, r.unionEpsLog2, r.deltaLog2, r.seedId))
        reportLabel.text = lines.joined(separator: "\n")
        eventsLabel.text = lastEvents.isEmpty ? nil : "Health events (newest first):\n" + lastEvents.joined(separator: "\n")
        refreshButtons()
    }

    // MARK: Keep the bytes

    @objc
    private func saveGradeZero() { keep(mix: false) }

    @objc
    private func saveMixed() { keep(mix: true) }

    private func keep(mix: Bool) {
        guard let session else { return }
        stopRun()
        let target = Self.padSizes[max(0, sizeControl.selectedSegmentIndex)]
        Task {
            do {
                try await onFFI { try session.moveToHub(byteCount: target, mixWithSystemGenerator: mix) }
                self.onPadBytesReady()
                self.close()
            } catch {
                self.presentAlert(title: OWSLocalizedString("VERNAM_ENTROPY_NOT_KEPT", comment: "Alert title when the collected bytes could not be kept."), message: "\(error)")
            }
        }
    }

    // MARK: Helpers

    private func onFFI<T>(_ body: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            cameraQueue.async {
                continuation.resume(with: Result { try body() })
            }
        }
    }

    /// Drops the session and releases its collector, which holds the frame ledger. A new session
    /// cannot open the ledger until this has run, so it runs here and not later. `close()` waits for
    /// a feed in flight (a few milliseconds); a cancelled run task that still holds the object then
    /// finds it closed. No reference to the collector outlives this call.
    private func closeSession() {
        session?.close()
        session = nil
    }

    private func stopRun() {
        runTask?.cancel()
        runTask = nil
    }

    private func lightScreen(brightness: CGFloat) {
        if savedBrightness == nil { savedBrightness = UIScreen.main.brightness }
        whiteOverlay.isHidden = false
        view.bringSubviewToFront(whiteOverlay)
        UIScreen.main.brightness = brightness
    }

    private func restoreScreen() {
        whiteOverlay.isHidden = true
        if let savedBrightness {
            UIScreen.main.brightness = savedBrightness
            self.savedBrightness = nil
        }
    }

    @objc
    private func overlayTapped() {
        stopRun()
        restoreScreen()
        refreshButtons()
    }

    private func vibrate() {
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }

    private func askToContinue(title: String, message: String) async -> Bool {
        await withCheckedContinuation { continuation in
            let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: OWSLocalizedString("VERNAM_ENTROPY_STOP_CALIBRATION", comment: "Button that stops the calibration between levels."), style: .cancel) { _ in continuation.resume(returning: false) })
            alert.addAction(UIAlertAction(title: CommonStrings.continueButton, style: .default) { _ in continuation.resume(returning: true) })
            present(alert, animated: true)
        }
    }

    private func presentAlert(title: String, message: String) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: CommonStrings.okButton, style: .default))
        present(alert, animated: true)
    }

    private func close() {
        stopRun()
        closeSession()
        if let nav = navigationController, nav.viewControllers.first !== self {
            nav.popViewController(animated: true)
        } else {
            dismiss(animated: true)
        }
    }
}
