//
// Copyright 2026 Vernam contributors
// SPDX-License-Identifier: AGPL-3.0-only
//

import NetworkExtension
import SignalServiceKit
import SignalUI

/// Scans a pad transfer QR code (`vernam-xfer:2:...`, SPEC-v0 5) with Signal's QR scanner.
/// Any other QR code is ignored. The text is a secret: it is never logged.
///
/// Any `vernam-xfer:` version stops the scan: the core refuses a version it does not speak
/// (`BadQr`), so a QR from an older Vernam shows an error instead of an endless scan.
final class VernamScanViewController: OWSViewController, QRCodeScanDelegate {
    /// The version this core speaks (wire version 2, core e195a6c).
    static let prefix = "vernam-xfer:2:"
    /// Any version.
    static let familyPrefix = "vernam-xfer:"

    private let scanner = QRCodeScanViewController(appearance: .framed)
    private let instructions: String
    private let onScan: (String) -> Void

    init(instructions: String, onScan: @escaping (String) -> Void) {
        self.instructions = instructions
        self.onScan = onScan
        super.init()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = OWSLocalizedString("VERNAM_SCAN_TITLE", comment: "Title of the QR scanner for a pad transfer.")
        view.backgroundColor = .Signal.background
        navigationItem.leftBarButtonItem = .cancelButton { [weak self] in
            self?.navigationController?.popViewController(animated: true)
        }
        scanner.delegate = self
        addChild(scanner)
        let qrView = scanner.view!
        view.addSubview(qrView)
        let label = UILabel()
        label.text = instructions
        label.font = .dynamicTypeBody
        label.numberOfLines = 0
        label.textAlignment = .center
        view.addSubview(label)
        qrView.autoPinEdge(toSuperviewSafeArea: .top)
        qrView.autoPinEdge(toSuperviewEdge: .leading)
        qrView.autoPinEdge(toSuperviewEdge: .trailing)
        label.autoPinEdge(.top, to: .bottom, of: qrView, withOffset: 16)
        label.autoPinEdge(toSuperviewMargin: .leading)
        label.autoPinEdge(toSuperviewMargin: .trailing)
        label.autoPinEdge(toSuperviewSafeArea: .bottom, withInset: 16)
        scanner.didMove(toParent: self)
    }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .portrait }

    func qrCodeScanViewDismiss(_ qrCodeScanViewController: QRCodeScanViewController) {
        navigationController?.popViewController(animated: true)
    }

    func qrCodeScanViewScanned(qrCodeData: Data?, qrCodeString: String?) -> QRCodeScanOutcome {
        guard let text = qrCodeString, text.hasPrefix(Self.familyPrefix) else {
            return .continueScanning
        }
        navigationController?.popViewController(animated: true)
        onScan(text)
        return .stopScanning
    }
}

/// Joins the Wi-Fi network named in a QR's Wi-Fi hint (an Android phone's LocalOnlyHotspot,
/// vernam-transfer spec note 16) before the TCP transfer. iOS asks the user once.
/// Needs the Hotspot Configuration capability (`com.apple.developer.networking.HotspotConfiguration`,
/// TODO(andrew): enable it on the App ID when the signing team exists).
enum VernamHotspot {
    static func join(ssid: String, passphrase: String) async throws {
        let configuration = passphrase.isEmpty
            ? NEHotspotConfiguration(ssid: ssid)
            : NEHotspotConfiguration(ssid: ssid, passphrase: passphrase, isWEP: false)
        configuration.joinOnce = true
        do {
            try await NEHotspotConfigurationManager.shared.apply(configuration)
        } catch let error as NSError where error.domain == NEHotspotConfigurationErrorDomain
            && error.code == NEHotspotConfigurationError.alreadyAssociated.rawValue
        {
            return
        }
        // DHCP on the new network takes a moment before the hints are reachable.
        try await Task.sleep(nanoseconds: 2_000_000_000)
    }

    /// Leaves the network again (joinOnce networks are also removed when the app goes away).
    static func leave(ssid: String) {
        NEHotspotConfigurationManager.shared.removeConfiguration(forSSID: ssid)
    }
}
