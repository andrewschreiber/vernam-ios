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
/// registers it with push-gateway, creates the MollySocket linked device from the primary and
/// hands both to the chosen MollySocket (`VernamPush`, which runs the Rust core's `PushMachine`).
/// The hosted choice stays "not available" while `VernamPushConfig.hostedServersLive` is off.
/// Strings: VERNAM_PUSH_* in en.lproj/Localizable.strings.
final class VernamPushSettingsViewController: OWSTableViewController2 {

    /// The row in Settings > Notifications (a `// VERNAM:` hook there).
    static func notificationSettingsSection(from viewController: UIViewController) -> OWSTableSection {
        let section = OWSTableSection()
        section.headerTitle = "Vernam"
        section.add(.disclosureItem(
            withText: OWSLocalizedString("VERNAM_PUSH_TITLE", comment: "Title of the Vernam push settings screen and of its row in notification settings."),
            accessoryText: modeName(VernamPush.shared.currentStatus().mode),
            actionBlock: { [weak viewController] in
                viewController?.navigationController?.pushViewController(VernamPushSettingsViewController(), animated: true)
            },
        ))
        return section
    }

    static func modeName(_ mode: VernamPushStatus.Mode) -> String {
        switch mode {
        case .off: return OWSLocalizedString("VERNAM_PUSH_MODE_OFF", comment: "Push mode: no push.")
        case .selfHosted: return OWSLocalizedString("VERNAM_PUSH_MODE_SELF_HOSTED", comment: "Push mode: the user runs their own MollySocket server.")
        case .hosted: return OWSLocalizedString("VERNAM_PUSH_MODE_HOSTED", comment: "Push mode: Vernam runs the MollySocket server.")
        }
    }

    /// Typed but not yet connected.
    private var draftMollySocketURL: String?
    private var draftGatewayURL: String?

    override func viewDidLoad() {
        super.viewDidLoad()
        title = OWSLocalizedString("VERNAM_PUSH_TITLE", comment: "Title of the Vernam push settings screen and of its row in notification settings.")
        let state = VernamPush.shared.currentStatus()
        if state.mode == .selfHosted {
            draftMollySocketURL = state.mollySocketURL
            draftGatewayURL = state.gatewayURL == VernamPushConfig.liveDefaultGatewayURL ? nil : state.gatewayURL
        }
        updateTableContents()
    }

    private func updateTableContents() {
        let state = VernamPush.shared.currentStatus()
        let contents = OWSTableContents()

        let modeSection = OWSTableSection()
        modeSection.headerTitle = OWSLocalizedString("VERNAM_PUSH_MODE_HEADER", comment: "Section header in the Vernam push settings.")
        modeSection.footerTitle = OWSLocalizedString("VERNAM_PUSH_MODE_FOOTER", comment: "Footer of the push mode section in the Vernam push settings.")
        modeSection.add(modeItem(OWSLocalizedString("VERNAM_PUSH_MODE_OFF", comment: "Push mode: no push."), selected: state.mode == .off) { [weak self] in self?.turnOff() })
        modeSection.add(modeItem(OWSLocalizedString("VERNAM_PUSH_OWN_SERVER", comment: "Push choice and section header: the user runs their own MollySocket server."), selected: state.mode == .selfHosted) { [weak self] in self?.connectSelfHosted() })
        if VernamPushConfig.liveHostedMollySocketURL != nil {
            modeSection.add(modeItem(OWSLocalizedString("VERNAM_PUSH_HOSTED_BY_VERNAM", comment: "Push choice: Vernam runs the MollySocket server."), selected: state.mode == .hosted) { [weak self] in self?.showHostedConsent() })
        } else {
            modeSection.add(.label(withText: OWSLocalizedString("VERNAM_PUSH_HOSTED_BY_VERNAM", comment: "Push choice: Vernam runs the MollySocket server."), accessoryText: OWSLocalizedString("VERNAM_PUSH_NOT_AVAILABLE", comment: "Value of the hosted push row when this build has no hosted server."), accessoryType: .none))
        }
        contents.add(modeSection)

        let serverSection = OWSTableSection()
        serverSection.headerTitle = OWSLocalizedString("VERNAM_PUSH_OWN_SERVER", comment: "Push choice and section header: the user runs their own MollySocket server.")
        serverSection.footerTitle = OWSLocalizedString("VERNAM_PUSH_SERVER_FOOTER", comment: "Footer of the own server section in the Vernam push settings. Keep the file path. Revisit when VernamPushConfig.hostedServersLive turns on.")
        serverSection.add(.item(
            name: OWSLocalizedString("VERNAM_PUSH_MOLLYSOCKET_URL", comment: "Label of the MollySocket server URL. MollySocket is a product name."),
            accessoryText: draftMollySocketURL ?? OWSLocalizedString("VERNAM_PUSH_NOT_SET", comment: "Value of a push server URL row when no URL is set."),
            accessoryType: .disclosureIndicator,
            actionBlock: { [weak self] in self?.editURL(title: OWSLocalizedString("VERNAM_PUSH_MOLLYSOCKET_URL", comment: "Label of the MollySocket server URL. MollySocket is a product name."), current: self?.draftMollySocketURL) { self?.draftMollySocketURL = $0 } },
        ))
        serverSection.add(.item(
            name: OWSLocalizedString("VERNAM_PUSH_GATEWAY_URL", comment: "Label of the push gateway server URL."),
            accessoryText: draftGatewayURL ?? (VernamPushConfig.liveDefaultGatewayURL == nil ? OWSLocalizedString("VERNAM_PUSH_NOT_SET", comment: "Value of a push server URL row when no URL is set.") : OWSLocalizedString("VERNAM_PUSH_VERNAM_GATEWAY", comment: "Value of the push gateway row when the built-in Vernam gateway is used.")),
            accessoryType: .disclosureIndicator,
            actionBlock: { [weak self] in self?.editURL(title: OWSLocalizedString("VERNAM_PUSH_GATEWAY_URL", comment: "Label of the push gateway server URL."), current: self?.draftGatewayURL) { self?.draftGatewayURL = $0 } },
        ))
        serverSection.add(.actionItem(withText: OWSLocalizedString("VERNAM_PUSH_CONNECT", comment: "Button that connects the own MollySocket server.")) { [weak self] in self?.connectSelfHosted() })
        contents.add(serverSection)

        let statusSection = OWSTableSection()
        statusSection.headerTitle = OWSLocalizedString("VERNAM_PUSH_STATUS_HEADER", comment: "Section header in the Vernam push settings.")
        statusSection.add(.label(withText: OWSLocalizedString("VERNAM_PUSH_MODE", comment: "Status row label in the Vernam push settings: the push mode."), accessoryText: Self.modeName(state.mode), accessoryType: .none))
        statusSection.add(.label(withText: OWSLocalizedString("VERNAM_PUSH_LAST_RESULT", comment: "Status row label in the Vernam push settings."), accessoryText: state.lastStatus ?? OWSLocalizedString("VERNAM_PUSH_NONE", comment: "Value of the last result row when there is no result yet."), accessoryType: .none))
        if let lastCheck = state.lastCheck {
            statusSection.add(.label(
                withText: OWSLocalizedString("VERNAM_PUSH_LAST_CHECK", comment: "Status row label in the Vernam push settings: when push was last checked."),
                accessoryText: DateFormatter.localizedString(from: lastCheck, dateStyle: .short, timeStyle: .short),
                accessoryType: .none,
            ))
        }
        if let deviceId = state.deviceId {
            statusSection.add(.label(withText: OWSLocalizedString("VERNAM_PUSH_DEVICE", comment: "Status row label in the Vernam push settings: the linked device id of MollySocket."), accessoryText: "#\(deviceId)", accessoryType: .none))
        }
        if state.mode != .off || state.hasServerState {
            statusSection.add(.actionItem(withText: OWSLocalizedString("VERNAM_PUSH_TURN_OFF", comment: "Button that turns push off and removes the MollySocket linked device."), textColor: UIColor.Signal.red) { [weak self] in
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

    private func editURL(title: String, current: String?, onSave: @escaping (String?) -> Void) {
        let alert = UIAlertController(title: title, message: "https://…", preferredStyle: .alert)
        alert.addTextField { field in
            field.text = current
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
            } else if let url = VernamPush.parseServerURL(text) {
                onSave(url)
            } else {
                OWSActionSheets.showErrorAlert(message: OWSLocalizedString("VERNAM_PUSH_BAD_URL", comment: "Error when a typed push server URL is not valid."))
                return
            }
            self?.updateTableContents()
        })
        present(alert, animated: true)
    }

    /// `mollySocketURL`: the hosted one, or a URL the user typed that is on the hosted host.
    private func showHostedConsent(mollySocketURL: String = VernamPushConfig.hostedMollySocketURL) {
        let consent = VernamHostedConsentViewController { [weak self] choice in
            guard let self else { return }
            switch choice {
            case .useOwnServer:
                self.updateTableContents()
            case .noPush:
                self.turnOff()
            case .hosted:
                self.connectHosted(mollySocketURL: mollySocketURL)
            }
        }
        present(OWSNavigationController(rootViewController: consent), animated: true)
    }

    private func connectSelfHosted() {
        guard let molly = draftMollySocketURL else {
            editURL(title: OWSLocalizedString("VERNAM_PUSH_MOLLYSOCKET_URL", comment: "Label of the MollySocket server URL. MollySocket is a product name."), current: nil) { [weak self] url in
                self?.draftMollySocketURL = url
                if url != nil { self?.connectSelfHosted() }
            }
            return
        }
        // The hosted host typed as "my own server" still needs the consent screen.
        if VernamPush.isHosted(molly) {
            showHostedConsent(mollySocketURL: molly)
            return
        }
        let gateway = draftGatewayURL
        run { token in try await VernamPush.shared.enableSelfHosted(mollySocketURL: molly, gatewayURL: gateway, apnsToken: token) }
    }

    private func connectHosted(mollySocketURL: String) {
        run { token in try await VernamPush.shared.enableHosted(mollySocketURL: mollySocketURL, apnsToken: token) }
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
                OWSActionSheets.showActionSheet(
                    title: OWSLocalizedString("VERNAM_PUSH_ON_TITLE", comment: "Title of the sheet after push was turned on."),
                    message: String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_PUSH_ON_MESSAGE_FORMAT", comment: "Message of the sheet after push was turned on. Embeds the MollySocket version."), version),
                )
            } catch {
                OWSActionSheets.showErrorAlert(message: "\(error)")
            }
            self.updateTableContents()
        }
    }
}
