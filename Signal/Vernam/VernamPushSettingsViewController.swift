//
// Copyright 2026 Vernam contributors
// SPDX-License-Identifier: AGPL-3.0-only
//

import SignalServiceKit
import SignalUI

/// Settings > Notifications > Background delivery (SPEC-v0 6, docs/integration/ios.md 4.2).
///
/// Choices: off, the user's own MollySocket (the default when turning push on), or Vernam's
/// hosted MollySocket behind the CONSENT.md screen. "Connect" gets this phone's APNs token,
/// registers it with apns-gateway, creates the MollySocket linked device from the primary and
/// hands both to the chosen MollySocket (`VernamPush`).
/// Strings are English only for now (not in Localizable.strings).
final class VernamPushSettingsViewController: OWSTableViewController2 {

    /// The row in Settings > Notifications (a `// VERNAM:` hook there).
    static func notificationSettingsSection(from viewController: UIViewController) -> OWSTableSection {
        let section = OWSTableSection()
        section.headerTitle = "Vernam"
        section.add(.disclosureItem(
            withText: "Background delivery",
            accessoryText: modeName(VernamPush.shared.currentState().mode),
            actionBlock: { [weak viewController] in
                viewController?.navigationController?.pushViewController(VernamPushSettingsViewController(), animated: true)
            },
        ))
        return section
    }

    static func modeName(_ mode: VernamPushMode) -> String {
        switch mode {
        case .off: return "Off"
        case .selfHosted: return "Own server"
        case .hosted: return "Hosted"
        }
    }

    /// Typed but not yet connected.
    private var draftMollySocketURL: URL?
    private var draftGatewayURL: URL?

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Background delivery"
        let state = VernamPush.shared.currentState()
        draftMollySocketURL = state.selfHostedMollySocketURL
        draftGatewayURL = state.selfHostedGatewayURL
        updateTableContents()
    }

    private func updateTableContents() {
        let state = VernamPush.shared.currentState()
        let contents = OWSTableContents()

        let modeSection = OWSTableSection()
        modeSection.headerTitle = "Wake this iPhone when a message arrives"
        modeSection.footerTitle = "Vernam never gives Signal a push token. A MollySocket server stays connected to your "
            + "account as a linked device and wakes this iPhone through the Vernam push gateway. "
            + "With push off, messages arrive when you open Vernam."
        modeSection.add(modeItem("Off", selected: state.mode == .off) { [weak self] in self?.turnOff() })
        modeSection.add(modeItem("My own server", selected: state.mode == .selfHosted) { [weak self] in self?.connectSelfHosted() })
        if VernamPushConfig.hostedMollySocketURL != nil {
            modeSection.add(modeItem("Hosted by Vernam", selected: state.mode == .hosted) { [weak self] in self?.showHostedConsent() })
        } else {
            modeSection.add(.label(withText: "Hosted by Vernam", accessoryText: "Not available yet", accessoryType: .none))
        }
        contents.add(modeSection)

        let serverSection = OWSTableSection()
        serverSection.headerTitle = "My own server"
        serverSection.footerTitle = "Setup guide: deploy/self-host/README.md in the Vernam source code. "
            + "Leave the gateway empty to use the Vernam push gateway."
        serverSection.add(.item(
            name: "MollySocket URL",
            accessoryText: draftMollySocketURL?.absoluteString ?? "Not set",
            accessoryType: .disclosureIndicator,
            actionBlock: { [weak self] in self?.editURL(title: "MollySocket URL", current: self?.draftMollySocketURL) { self?.draftMollySocketURL = $0 } },
        ))
        serverSection.add(.item(
            name: "Push gateway URL",
            accessoryText: draftGatewayURL?.absoluteString ?? (VernamPushConfig.defaultGatewayURL == nil ? "Not set" : "Vernam gateway"),
            accessoryType: .disclosureIndicator,
            actionBlock: { [weak self] in self?.editURL(title: "Push gateway URL", current: self?.draftGatewayURL) { self?.draftGatewayURL = $0 } },
        ))
        serverSection.add(.actionItem(withText: "Connect my server") { [weak self] in self?.connectSelfHosted() })
        contents.add(serverSection)

        let statusSection = OWSTableSection()
        statusSection.headerTitle = "Status"
        statusSection.add(.label(withText: "Mode", accessoryText: Self.modeName(state.mode), accessoryType: .none))
        statusSection.add(.label(withText: "Last result", accessoryText: state.lastStatus ?? "None", accessoryType: .none))
        if let lastCheck = state.lastCheck {
            statusSection.add(.label(
                withText: "Last check",
                accessoryText: DateFormatter.localizedString(from: lastCheck, dateStyle: .short, timeStyle: .short),
                accessoryType: .none,
            ))
        }
        if let device = state.device {
            statusSection.add(.label(withText: "MollySocket device", accessoryText: "#\(device.deviceId)", accessoryType: .none))
        }
        if state.mode != .off || state.device != nil || state.registration != nil {
            statusSection.add(.actionItem(withText: "Turn off and remove the MollySocket device", textColor: UIColor.Signal.red) { [weak self] in
                self?.turnOff()
            })
        }
        contents.add(statusSection)

        self.contents = contents
    }

    private static func modeItemCell(_ text: String, selected: Bool) -> UITableViewCell {
        OWSTableItem.buildCell(itemName: text, accessoryType: selected ? .checkmark : .none)
    }

    private func modeItem(_ text: String, selected: Bool, action: @escaping () -> Void) -> OWSTableItem {
        OWSTableItem(customCellBlock: { Self.modeItemCell(text, selected: selected) }, actionBlock: action)
    }

    // MARK: Actions

    private func editURL(title: String, current: URL?, onSave: @escaping (URL?) -> Void) {
        let alert = UIAlertController(title: title, message: "https://…", preferredStyle: .alert)
        alert.addTextField { field in
            field.text = current?.absoluteString
            field.placeholder = "https://"
            field.keyboardType = .URL
            field.autocapitalizationType = .none
            field.autocorrectionType = .no
        }
        alert.addAction(UIAlertAction(title: CommonStrings.cancelButton, style: .cancel))
        alert.addAction(UIAlertAction(title: CommonStrings.okButton, style: .default) { [weak self, weak alert] _ in
            let text = alert?.textFields?.first?.text ?? ""
            if text.trimmingCharacters(in: .whitespaces).isEmpty {
                onSave(nil)
            } else if let url = VernamPushURL.parse(text) {
                onSave(url)
            } else {
                OWSActionSheets.showErrorAlert(message: "Enter an https:// URL without a query.")
                return
            }
            self?.updateTableContents()
        })
        present(alert, animated: true)
    }

    private func showHostedConsent() {
        let consent = VernamHostedConsentViewController { [weak self] choice in
            guard let self else { return }
            switch choice {
            case .useOwnServer:
                self.updateTableContents()
            case .noPush:
                self.turnOff()
            case .hosted:
                self.connectHosted()
            }
        }
        present(OWSNavigationController(rootViewController: consent), animated: true)
    }

    private func connectSelfHosted() {
        guard let molly = draftMollySocketURL else {
            editURL(title: "MollySocket URL", current: nil) { [weak self] url in
                self?.draftMollySocketURL = url
                if url != nil { self?.connectSelfHosted() }
            }
            return
        }
        let gateway = draftGatewayURL
        run { token in try await VernamPush.shared.enableSelfHosted(mollySocketURL: molly, gatewayURL: gateway, apnsToken: token) }
    }

    private func connectHosted() {
        run { token in
            try await VernamPush.shared.recordHostedConsent()
            return try await VernamPush.shared.enableHosted(apnsToken: token)
        }
    }

    private func turnOff() {
        Task { @MainActor in
            await ModalActivityIndicatorViewController.presentAndPropagateResult(from: self) {
                await VernamPush.shared.disable()
            }
            self.updateTableContents()
        }
    }

    /// Gets the APNs token, runs `body`, and reports the result.
    private func run(_ body: @escaping (String) async throws -> String) {
        Task { @MainActor in
            do {
                let version = try await ModalActivityIndicatorViewController.presentAndPropagateResult(from: self) { () async throws -> String in
                    let token = try await AppEnvironment.shared.pushRegistrationManagerRef
                        .requestPushTokens(forceRotation: false, timeOutEventually: true).apnsToken
                    return try await body(token)
                }
                OWSActionSheets.showActionSheet(title: "Background delivery is on", message: "MollySocket \(version) will wake this iPhone.")
            } catch {
                OWSActionSheets.showErrorAlert(message: "\(error)")
            }
            self.updateTableContents()
        }
    }
}
