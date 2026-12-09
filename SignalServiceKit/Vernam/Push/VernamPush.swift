//
// Copyright 2026 Vernam contributors
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
import VernamFfi

/// What Settings shows. A view of the core's `PushState`; the state itself stays in the
/// Keychain (`VernamPushStore`).
public struct VernamPushStatus: Sendable {
    public enum Mode: Sendable {
        /// No push: messages arrive when the app opens (and through background refresh).
        case off
        /// The user's own MollySocket (the default choice).
        case selfHosted
        /// Vernam's hosted MollySocket, only after the `CONSENT.md` screen.
        case hosted
    }

    public var mode: Mode = .off
    public var mollySocketURL: String?
    public var gatewayURL: String?
    /// `ok`, or the text of the last error.
    public var lastStatus: String?
    public var lastCheck: Date?
    public var deviceId: UInt32?
    /// A registration or a linked device exists (also while push is off after a failed
    /// "Turn off"), so "Turn off" has something to remove.
    public var hasServerState = false
}

/// iOS push for Vernam (SPEC-v0 section 6, research 15): the shared Rust core's `PushMachine`
/// (vernam `crates/vernam-push`, through `vernam-ffi`) decides every step; this actor only
/// runs them.
///
/// - `PushAction.http`: sent by `VernamPushHTTP` (URLSession), answered with `httpResponse` or
///   `httpFailed`.
/// - `PushAction.linkDevice` / `.unlinkDevice`: the libsignal device link from the primary
///   (`VernamMollySocketLinker`), answered with `deviceLinked` / `deviceLinkFailed` /
///   `deviceUnlinked` / `deviceUnlinkFailed`.
/// - The state (`stateJson()`, it holds the linked device's password) is saved in the
///   Keychain after every `handle` call.
///
/// The run (the core's README "The run"): `GET /discover`, push-gateway registration, the
/// linked device, `POST <MollySocket>/` with `ping: true`; on the first `forbidden` a new
/// registration and a new device; after `ok` only, the replaced registrations are deleted and
/// the replaced devices removed. `Sync` (from `SyncPushTokensJob`) runs when the token
/// changed, something is left over, the last run failed, or 24 h passed; otherwise it idles.
///
/// Runs are serial: the machine allows one at a time, and an outcome fed after another
/// trigger would land in the wrong run. Each call waits for the call before it.
public actor VernamPush {
    public static let shared = VernamPush()

    private var machine: PushMachine?
    private var tail: Task<Void, Never>?

    /// The stored state, for Settings. Safe from any thread.
    public nonisolated func currentStatus() -> VernamPushStatus {
        guard let json = VernamPushStore.loadJSON(), let state = try? PushMachine(stateJson: json).state() else {
            return VernamPushStatus()
        }
        var status = VernamPushStatus()
        if let target = state.target {
            status.mode = target.hosted ? .hosted : .selfHosted
            status.mollySocketURL = target.mollysocketUrl
            status.gatewayURL = target.gatewayUrl
        }
        status.lastStatus = state.lastStatus
        status.lastCheck = state.lastCheck.map { Date(timeIntervalSince1970: TimeInterval($0)) }
        status.deviceId = state.device?.deviceId
        status.hasServerState = state.registration != nil || state.device != nil
            || !state.staleRegistrations.isEmpty || !state.staleDevices.isEmpty
        return status
    }

    // MARK: Settings actions

    /// Turns on push through the user's own MollySocket. `gatewayURL` nil means
    /// `VernamPushConfig.liveDefaultGatewayURL`. Both are already checked with
    /// `pushParseServerUrl`. A MollySocket URL on the hosted host is refused here: Settings
    /// sends it through the consent screen and `enableHosted`. Returns the MollySocket version.
    @discardableResult
    public func enableSelfHosted(mollySocketURL: String, gatewayURL: String?, apnsToken: String) async throws -> String {
        guard !Self.isHosted(mollySocketURL) else {
            throw VernamPushFailure(.NotConfigured(what: "hosted push consent"))
        }
        let target = PushTarget(
            hosted: false,
            mollysocketUrl: mollySocketURL,
            gatewayUrl: gatewayURL ?? VernamPushConfig.liveDefaultGatewayURL,
            provider: VernamPushConfig.provider(apnsToken: apnsToken),
        )
        return try Self.result(of: await perform(.enable(target: target, now: Self.now())))
    }

    /// Turns on hosted push, after the user tapped "I understand, turn on hosted push" on the
    /// consent screen: records the consent, then connects. `mollySocketURL` is the hosted one,
    /// or a typed URL on the hosted host. Refuses when the core's consent text is not the one
    /// this build pins.
    @discardableResult
    public func enableHosted(mollySocketURL: String, apnsToken: String) async throws -> String {
        guard hostedConsentSha256() == VernamPushConfig.hostedConsentSha256 else {
            throw VernamPushFailure("The hosted push consent text in this build does not match; hosted push stays off.")
        }
        guard let gateway = VernamPushConfig.liveDefaultGatewayURL else {
            throw VernamPushFailure(.NotConfigured(what: "hosted push servers"))
        }
        let target = PushTarget(
            hosted: true,
            mollysocketUrl: mollySocketURL,
            gatewayUrl: gateway,
            provider: VernamPushConfig.provider(apnsToken: apnsToken),
        )
        let now = Self.now()
        return try Self.result(of: await perform(.enable(target: target, now: now), consentAt: now))
    }

    /// Turns push off: deletes every gateway registration and removes every MollySocket device
    /// this phone created (CONSENT.md: "If this phone is your primary Signal device, the app
    /// removes it"), then clears the state and the consent. Best effort: a failure moves on.
    public func disable() async {
        let action = await perform(.disable)
        if case .stopped(let error) = action {
            Logger.warn("Vernam push: turn off stopped: \(pushErrorMessage(error: error))")
        }
    }

    // MARK: Token sync (SyncPushTokensJob)

    /// Called by `SyncPushTokensJob` in place of Signal's `setPushToken`, on launch and when the
    /// token changes. The core decides whether anything needs doing.
    public func apnsTokenDidSync(_ apnsToken: String) async {
        let action = await perform(.sync(provider: VernamPushConfig.provider(apnsToken: apnsToken), now: Self.now()))
        switch action {
        case .stopped(let error):
            Logger.warn("Vernam push: token sync stopped: \(pushErrorMessage(error: error))")
        case .connected(let version):
            Logger.info("Vernam push: connected (MollySocket \(version))")
        default:
            break
        }
    }

    // MARK: Driver

    /// Runs `trigger` to its end, after every earlier call.
    private func perform(_ trigger: PushEvent, consentAt: UInt64? = nil) async -> PushAction {
        let previous = tail
        let run = Task<PushAction, Never> {
            await previous?.value
            return await self.drive(trigger, consentAt: consentAt)
        }
        tail = Task { _ = await run.value }
        return await run.value
    }

    private func drive(_ trigger: PushEvent, consentAt: UInt64?) async -> PushAction {
        let machine = loadMachine()
        if let consentAt {
            machine.recordHostedConsent(now: consentAt)
            save(machine)
        }
        var action = machine.handle(event: trigger)
        save(machine)
        while true {
            let outcome: PushEvent
            switch action {
            case .http(let request):
                outcome = await VernamPushHTTP.shared.perform(request)
            case .linkDevice:
                do {
                    outcome = .deviceLinked(device: try await VernamMollySocketLinker.link())
                } catch VernamMollySocketLinker.LinkError.notPrimary {
                    outcome = .deviceLinkFailed(notPrimary: true, reason: "not the primary device")
                } catch {
                    outcome = .deviceLinkFailed(notPrimary: false, reason: "\(error)")
                }
            case .unlinkDevice(let device):
                do {
                    try await VernamMollySocketLinker.unlink(device)
                    outcome = .deviceUnlinked
                } catch {
                    Logger.warn("Vernam push: unlink failed: \(error)")
                    outcome = .deviceUnlinkFailed(reason: "\(error)")
                }
            case .idle, .connected, .disabled, .stopped:
                return action
            }
            action = machine.handle(event: outcome)
            save(machine)
        }
    }

    private func loadMachine() -> PushMachine {
        if let machine { return machine }
        let loaded: PushMachine
        do {
            loaded = try PushMachine(stateJson: VernamPushStore.loadJSON())
        } catch {
            // The stored item is kept until the next save overwrites it.
            Logger.warn("Vernam push: stored state unreadable: \(error)")
            loaded = try! PushMachine(stateJson: nil)
        }
        machine = loaded
        return loaded
    }

    private func save(_ machine: PushMachine) {
        do {
            try VernamPushStore.save(machine.stateJson())
        } catch {
            // The machine in memory keeps the state for this process; the next save retries.
            Logger.warn("Vernam push: \(error)")
        }
    }

    // MARK: Helpers

    /// True when `url` names the hosted MollySocket's host (any spelling). Such a URL needs the
    /// consent screen even when typed as "my own server".
    public static func isHosted(_ url: String) -> Bool {
        pushIsHosted(mollysocketUrl: url, hostedUrl: VernamPushConfig.hostedMollySocketURL)
    }

    /// Checks a typed server URL; nil when it is not usable. http is allowed for localhost in
    /// debug builds only.
    public static func parseServerURL(_ text: String) -> String? {
        #if DEBUG
        let allowInsecureLocalhost = true
        #else
        let allowInsecureLocalhost = false
        #endif
        return try? pushParseServerUrl(text: text, allowInsecureLocalhost: allowInsecureLocalhost)
    }

    private static func now() -> UInt64 {
        UInt64(max(0, Date().timeIntervalSince1970))
    }

    private static func result(of action: PushAction) throws -> String {
        switch action {
        case .connected(let version):
            Logger.info("Vernam push: connected (MollySocket \(version))")
            return version
        case .stopped(let error):
            throw VernamPushFailure(error)
        case .idle, .disabled, .http, .linkDevice, .unlinkDevice:
            throw VernamPushFailure("Push did not finish; try again.")
        }
    }
}
