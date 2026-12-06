//
// Copyright 2026 Vernam contributors
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation

/// Build-time configuration for iOS push (SPEC-v0 section 6).
///
/// Topology: Signal server <-ws- MollySocket (a linked device of the account, fetchesMessages)
/// --POST--> apns-gateway `/push/<id>` --APNs--> the Vernam NSE, which fetches messages.
/// Signal itself never gets an APNs token from Vernam.
public enum VernamPushConfig {
    /// Vernam never uploads an APNs token to Signal (no gRPC `Devices/SetPushToken` or
    /// `ClearPushToken`, no `/v1/accounts/apn`) and always registers with
    /// `fetchesMessages = true`. The `// VERNAM:` hooks in registration, provisioning,
    /// `TSAccountManagerImpl` and `SyncPushTokensJob` read this. It is computed (not a stored
    /// `let`) so the compiler never folds it and flags the upstream code after it unreachable.
    public static var neverUploadPushTokenToSignal: Bool { true }

    /// The hosted MollySocket (opt-in, behind the `deploy/hosted/CONSENT.md` screen).
    /// TODO(andrew): set once the hosted MollySocket exists (deploy/hosted). `nil` hides the
    /// hosted option in Settings > Notifications > Background delivery.
    public static let hostedMollySocketURL: URL? = nil

    /// Vernam's public apns-gateway. Used by hosted mode, and as the default gateway for a
    /// self-hosted MollySocket (a self-hoster needs their own gateway only if they build and
    /// sign their own iOS app with their own APNs key; deploy/self-host/README.md "Mode B").
    /// TODO(andrew): set once the gateway is deployed with our APNs .p8 key and
    /// `allowed_topics = [<app bundle id>]`. `nil` makes the user type a gateway URL.
    public static let defaultGatewayURL: URL? = nil

    /// The APNs topic the gateway pushes to: the main app's bundle id
    /// (`$(SIGNAL_BUNDLEID_PREFIX).signal`, `im.vernam.signal`). It must be listed in the
    /// gateway's `allowed_topics`. TODO(andrew): keep in sync with the deployed gateway config.
    public static var apnsTopic: String {
        let prefix = Bundle.main.object(forInfoDictionaryKey: "OWSBundleIDPrefix") as? String ?? "im.vernam"
        return prefix + ".signal"
    }

    /// `sandbox` or `production`; must match the `aps-environment` the build was signed with
    /// (APNs refuses a mismatch). Set per build configuration by `VERNAM_APNS_ENVIRONMENT` in
    /// `Config/Project.xcconfig` (Debug = sandbox, others = production) through the
    /// `VernamAPNSEnvironment` key of `Signal/Signal-Info.plist`.
    /// TODO(andrew): a development-signed non-Debug build (e.g. Testable Release installed from
    /// Xcode) needs sandbox: override `VERNAM_APNS_ENVIRONMENT` in `Config/User.xcconfig`.
    public static var apnsEnvironment: String {
        let value = Bundle.main.object(forInfoDictionaryKey: "VernamAPNSEnvironment") as? String
        return value == "sandbox" ? "sandbox" : "production"
    }

    /// The device name the MollySocket linked device gets (shown in Linked devices).
    public static let mollySocketDeviceName = "MollySocket"

    /// How often the app re-posts its connection to MollySocket to learn whether MollySocket
    /// dropped it (status `forbidden` after the gateway answered 404/410).
    public static let mollySocketCheckInterval: TimeInterval = 24 * 60 * 60
}
