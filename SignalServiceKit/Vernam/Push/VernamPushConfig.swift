//
// Copyright 2026 Vernam contributors
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
import VernamFfi

/// Build-time configuration for iOS push (SPEC-v0 section 6, research 15).
///
/// Topology: Signal server <-ws- MollySocket (a linked device of the account, fetchesMessages)
/// --POST--> push-gateway `/push/<id>` --APNs--> the Vernam NSE, which fetches messages.
/// Signal itself never gets an APNs token from Vernam. The push logic is the Rust core's
/// `PushMachine` (vernam `crates/vernam-push`); `VernamPush` only runs its actions.
public enum VernamPushConfig {
    /// Vernam never uploads an APNs token to Signal (no gRPC `Devices/SetPushToken` or
    /// `ClearPushToken`, no `/v1/accounts/apn`) and always registers with
    /// `fetchesMessages = true`. The `// VERNAM:` hooks in registration, provisioning,
    /// `TSAccountManagerImpl` and `SyncPushTokensJob` read this. It is computed (not a stored
    /// `let`) so the compiler never folds it and flags the upstream code after it unreachable.
    public static var neverUploadPushTokenToSignal: Bool { true }

    /// Off: the hosted servers below do not exist yet. It waits on the server (vernam
    /// `docs/STATUS.md` item 18, the hosted deploy). While it is off, Settings shows the hosted
    /// choice as not available and a self-hosted MollySocket has no default gateway (the user
    /// types one). Turn it on only when both hosts answer.
    public static var hostedServersLive: Bool { false }

    /// The hosted MollySocket (opt-in, behind the `deploy/hosted/CONSENT.md` screen).
    public static let hostedMollySocketURL = "https://molly.vernam.chat"

    /// Vernam's public push-gateway. Used by hosted mode, and as the default gateway for a
    /// self-hosted MollySocket (a self-hoster needs their own gateway only if they build and
    /// sign their own iOS app with their own APNs key; deploy/self-host/README.md "Mode B").
    /// The deployed gateway must list `apnsTopic` in `allowed_topics`.
    public static let defaultGatewayURL = "https://push.vernam.chat"

    /// The hosted MollySocket, or nil while `hostedServersLive` is off.
    public static var liveHostedMollySocketURL: String? { hostedServersLive ? hostedMollySocketURL : nil }

    /// The gateway used when the user types none, or nil while `hostedServersLive` is off.
    public static var liveDefaultGatewayURL: String? { hostedServersLive ? defaultGatewayURL : nil }

    /// SHA-256 of the consent text this build was reviewed against (vernam
    /// `deploy/hosted/CONSENT.md`, the core's `hostedConsentText()`). The consent screen
    /// refuses "turn on hosted push" if the core's text has another hash: a core bump that
    /// changes the text must change this line too (`Scripts/vernam/check-push-contract.sh`).
    public static let hostedConsentSha256 = "9813077bde8fb2c27b81841345716ebc24b4cc7434702cc080277b216942eddf"

    /// The core's consent text (CONSENT.md byte for byte), or nil when its hash is not
    /// `hostedConsentSha256`.
    public static func pinnedHostedConsentText() -> String? {
        guard VernamFfi.hostedConsentSha256() == hostedConsentSha256 else {
            Logger.warn("Vernam push: the core's consent text does not match the pinned hash")
            return nil
        }
        return VernamFfi.hostedConsentText()
    }

    /// The APNs topic the gateway pushes to: the main app's bundle id
    /// (`$(SIGNAL_BUNDLEID_PREFIX).signal`, `chat.vernam.signal`). It must be listed in the
    /// gateway's `allowed_topics`. TODO(andrew): keep in sync with the deployed gateway config.
    public static var apnsTopic: String {
        let prefix = Bundle.main.object(forInfoDictionaryKey: "OWSBundleIDPrefix") as? String ?? "chat.vernam"
        return prefix + ".signal"
    }

    /// `sandbox` or `production`; must match the `aps-environment` the build was signed with
    /// (APNs refuses a mismatch). Set per build configuration by `VERNAM_APNS_ENVIRONMENT` in
    /// `Config/Project.xcconfig` (Debug = sandbox, others = production) through the
    /// `VernamAPNSEnvironment` key of `Signal/Signal-Info.plist`.
    /// TODO(andrew): a development-signed non-Debug build (e.g. Testable Release installed from
    /// Xcode) needs sandbox: override `VERNAM_APNS_ENVIRONMENT` in `Config/User.xcconfig`.
    static var apnsEnvironment: ApnsEnvironment {
        let value = Bundle.main.object(forInfoDictionaryKey: "VernamAPNSEnvironment") as? String
        return value == "sandbox" ? .sandbox : .production
    }

    /// This phone's token source for the core.
    static func provider(apnsToken: String) -> PushProvider {
        .apns(token: apnsToken, topic: apnsTopic, environment: apnsEnvironment)
    }

    /// The device name the MollySocket linked device gets (shown in Linked devices).
    public static let mollySocketDeviceName = "MollySocket"
}
