//
// Copyright 2026 Vernam contributors
// SPDX-License-Identifier: AGPL-3.0-only
//

import SignalServiceKit
import SignalUI

/// Keeps a pad secret (the transfer QR code, the 10-digit code, the verify code) out of
/// screenshots, screen recordings, mirroring and the app switcher (research 17 B6). Android sets
/// `FLAG_SECURE`; iOS has no public equivalent, so this uses three layers:
///
/// 1. **Secure layer.** The content sits in the canvas view of a `UITextField` with
///    `isSecureTextEntry`, which iOS leaves out of screenshots and recordings. This is not a
///    public API: if the canvas view is not found, `isSecureLayer` is false and only 2 and 3 apply.
/// 2. **Capture.** While the screen is recorded, mirrored or shared (`sceneCaptureState`, or
///    `UIScreen.isCaptured` before iOS 17), the content is hidden behind a note.
/// 3. **App switcher.** The content is hidden from `willResignActive` to `didBecomeActive`, so the
///    snapshot iOS takes for the app switcher does not hold it.
///
/// A screenshot cannot be stopped by a public API. The screen that owns the shield also treats a
/// screenshot as a leak of a QR or code that is still valid (`VernamTransferViewController`).
final class VernamCaptureShield: UIView {
    /// True when the content is in the secure-entry layer (layer 1).
    private(set) var isSecureLayer = false

    private let content: UIView
    private let cover = UILabel()
    /// Keeps the text field (the owner of the canvas view) alive.
    private var field: UITextField?
    private var inBackground = false
    private var observers: [NSObjectProtocol] = []

    init(content: UIView) {
        self.content = content
        super.init(frame: .zero)
        content.translatesAutoresizingMaskIntoConstraints = false
        if let canvas = Self.secureCanvas() {
            let (field, view) = canvas
            self.field = field
            view.translatesAutoresizingMaskIntoConstraints = false
            view.isUserInteractionEnabled = false
            addSubview(view)
            view.autoPinEdgesToSuperviewEdges()
            view.addSubview(content)
            isSecureLayer = true
        } else {
            addSubview(content)
        }
        content.autoPinEdgesToSuperviewEdges()

        cover.text = OWSLocalizedString("VERNAM_TRANSFER_HIDDEN_WHILE_CAPTURED", comment: "Shown in place of a pad transfer QR code or verify code while the screen is recorded, mirrored or shared.")
        cover.font = .dynamicTypeFootnote
        cover.textColor = .Signal.secondaryLabel
        cover.textAlignment = .center
        cover.numberOfLines = 0
        cover.isHidden = true
        addSubview(cover)
        cover.autoPinEdgesToSuperviewEdges()

        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.inBackground = true
            self?.refresh()
        })
        observers.append(center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.inBackground = false
            self?.refresh()
        })
        if #available(iOS 17.0, *) {
            registerForTraitChanges([UITraitSceneCaptureState.self]) { (shield: VernamCaptureShield, _: UITraitCollection) in
                shield.refresh()
            }
        } else {
            observers.append(center.addObserver(forName: UIScreen.capturedDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
                self?.refresh()
            })
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        refresh()
    }

    /// True while the screen is recorded, mirrored or shared.
    var isCaptured: Bool {
        if #available(iOS 17.0, *) {
            return traitCollection.sceneCaptureState == .active
        }
        return window?.screen.isCaptured ?? false
    }

    private func refresh() {
        let captured = isCaptured
        content.alpha = (captured || inBackground) ? 0 : 1
        cover.isHidden = !captured
    }

    /// The canvas view of a secure text field, or nil when this iOS lays the field out
    /// differently (checked by class name, so another view is never used by mistake).
    private static func secureCanvas() -> (UITextField, UIView)? {
        let field = UITextField()
        field.isSecureTextEntry = true
        field.isUserInteractionEnabled = false
        field.layoutIfNeeded()
        let candidates = field.subviews + [(field.layer.sublayers?.first?.delegate as? UIView)].compactMap { $0 }
        guard let canvas = candidates.first(where: { String(describing: type(of: $0)).contains("CanvasView") }) else {
            Logger.warn("Vernam: no secure canvas view; screenshots are not blocked")
            return nil
        }
        canvas.subviews.forEach { $0.removeFromSuperview() }
        canvas.removeFromSuperview()
        return (field, canvas)
    }
}
