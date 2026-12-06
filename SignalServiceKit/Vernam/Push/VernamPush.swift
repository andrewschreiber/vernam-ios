//
// Copyright 2026 Vernam contributors
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation

/// iOS push for Vernam (SPEC-v0 section 6): apns-gateway registration plus the MollySocket
/// linked device, kept in step with the APNs token.
///
/// Flow of `connect`:
/// 1. `GET <MollySocket>/discover` (is it a MollySocket at all?).
/// 2. `POST <gateway>/v1/register {apns_token, topic, environment}` -> `{endpoint, delete_token}`,
///    unless the stored registration already matches the token, topic and environment.
/// 3. The MollySocket linked device: reuse the stored one if it was given to this MollySocket,
///    otherwise create one from the primary (`VernamMollySocketLinker`).
/// 4. `POST <MollySocket>/ {uuid, device_id, password, endpoint, ping: true}`.
/// 5. Only after MollySocket answers `ok`: delete the replaced gateway registrations and unlink
///    a replaced device. Deleting a registration earlier would make MollySocket see 404 and drop
///    the account.
///
/// Dead registrations: when APNs says the token is dead the gateway deletes the row and answers
/// **410** to MollySocket (404 for an unknown id). MollySocket then marks the account
/// `forbidden` for good, and the same credentials registering again get `forbidden` too. The
/// app never sees that 410 directly; it sees `forbidden` when it re-posts the connection (on a
/// token change, and at most once per `mollySocketCheckInterval` at launch). `forbidden`
/// therefore means: new gateway registration, new linked device, register again.
public actor VernamPush {
    public static let shared = VernamPush()

    /// The stored state (Keychain). Safe from any thread.
    public nonisolated func currentState() -> VernamPushState {
        VernamPushStore.load()
    }

    // MARK: Settings actions

    /// Turns on push through the user's own MollySocket. `gatewayURL` defaults to
    /// `VernamPushConfig.defaultGatewayURL`.
    @discardableResult
    public func enableSelfHosted(mollySocketURL: URL, gatewayURL: URL?, apnsToken: String) async throws -> String {
        guard let gateway = gatewayURL ?? VernamPushConfig.defaultGatewayURL else {
            throw VernamPushError.notConfigured("push gateway URL")
        }
        var state = VernamPushStore.load()
        state.selfHostedMollySocketURL = mollySocketURL
        state.selfHostedGatewayURL = gatewayURL
        try VernamPushStore.save(state)
        return try await connect(mode: .selfHosted, mollySocketURL: mollySocketURL, gatewayURL: gateway, apnsToken: apnsToken)
    }

    /// Records that the user tapped "I understand, turn on hosted push" on the consent screen.
    public func recordHostedConsent() throws {
        var state = VernamPushStore.load()
        state.hostedConsentDate = Date()
        try VernamPushStore.save(state)
    }

    /// Turns on hosted push. Refuses unless the consent screen was accepted.
    @discardableResult
    public func enableHosted(apnsToken: String) async throws -> String {
        guard VernamPushStore.load().hostedConsentDate != nil else {
            throw VernamPushError.notConfigured("hosted push consent")
        }
        guard let molly = VernamPushConfig.hostedMollySocketURL, let gateway = VernamPushConfig.defaultGatewayURL else {
            throw VernamPushError.notConfigured("hosted push servers")
        }
        return try await connect(mode: .hosted, mollySocketURL: molly, gatewayURL: gateway, apnsToken: apnsToken)
    }

    /// Turns push off: deletes the gateway registrations and unlinks the MollySocket device if
    /// this phone created it (CONSENT.md: "If this iPhone is your primary Signal device, the app
    /// removes it"). Best effort: a failure is logged, and the local state is cleared anyway.
    public func disable() async {
        var state = VernamPushStore.load()
        for registration in [state.registration].compactMap({ $0 }) + state.staleRegistrations {
            do { try await VernamGatewayClient.delete(registration) } catch { Logger.warn("Vernam push: gateway delete failed: \(error)") }
        }
        for device in [state.device].compactMap({ $0 }) + state.staleDevices {
            do { try await VernamMollySocketLinker.unlink(device) } catch { Logger.warn("Vernam push: unlink failed: \(error)") }
        }
        state.mode = .off
        state.registration = nil
        state.staleRegistrations = []
        state.device = nil
        state.staleDevices = []
        state.hostedConsentDate = nil
        state.lastStatus = nil
        state.lastCheck = nil
        do { try VernamPushStore.save(state) } catch { Logger.warn("Vernam push: \(error)") }
    }

    // MARK: Token sync (SyncPushTokensJob)

    /// Called by `SyncPushTokensJob` in place of Signal's `setPushToken`, on launch and when the
    /// token changes. Re-registers on a new token; otherwise re-checks MollySocket at most once
    /// per `mollySocketCheckInterval`.
    public func apnsTokenDidSync(_ apnsToken: String) async {
        let state = VernamPushStore.load()
        guard state.mode != .off, let servers = servers(for: state) else { return }
        let (molly, gateway) = servers
        do {
            let registration = state.registration
            let tokenChanged = registration?.apnsToken != apnsToken
                || registration?.topic != VernamPushConfig.apnsTopic
                || registration?.environment != VernamPushConfig.apnsEnvironment
            let due = state.lastCheck.map { -$0.timeIntervalSinceNow > VernamPushConfig.mollySocketCheckInterval } ?? true
            if tokenChanged || due || !state.staleRegistrations.isEmpty || !state.staleDevices.isEmpty || state.lastStatus != MollySocketStatus.ok.rawValue {
                try await connect(mode: state.mode, mollySocketURL: molly, gatewayURL: gateway, apnsToken: apnsToken)
            }
        } catch {
            Logger.warn("Vernam push: token sync failed: \(error)")
        }
    }

    // MARK: Core

    private func servers(for state: VernamPushState) -> (URL, URL)? {
        switch state.mode {
        case .off:
            return nil
        case .selfHosted:
            guard let molly = state.selfHostedMollySocketURL, let gateway = state.selfHostedGatewayURL ?? VernamPushConfig.defaultGatewayURL else { return nil }
            return (molly, gateway)
        case .hosted:
            guard state.hostedConsentDate != nil, let molly = VernamPushConfig.hostedMollySocketURL, let gateway = VernamPushConfig.defaultGatewayURL else { return nil }
            return (molly, gateway)
        }
    }

    /// Unlinks replaced MollySocket devices. Done before every new link too, so a MollySocket
    /// that keeps answering `forbidden` (for example an `allowed_uuids` list without this account)
    /// cannot pile up linked devices until the account's device limit.
    private func unlinkStaleDevices(_ state: inout VernamPushState) async {
        var remaining: [VernamMollySocketDevice] = []
        for device in state.staleDevices {
            do { try await VernamMollySocketLinker.unlink(device) } catch {
                Logger.warn("Vernam push: unlink of a replaced device failed: \(error)")
                remaining.append(device)
            }
        }
        state.staleDevices = remaining
        do { try VernamPushStore.save(state) } catch { Logger.warn("Vernam push: \(error)") }
    }

    /// Returns the MollySocket version on success.
    @discardableResult
    private func connect(mode: VernamPushMode, mollySocketURL: URL, gatewayURL: URL, apnsToken: String) async throws -> String {
        let version = try await MollySocketClient.discover(mollySocketURL)
        var state = VernamPushStore.load()

        func record(_ status: String) {
            state.lastStatus = status
            state.lastCheck = Date()
            do { try VernamPushStore.save(state) } catch { Logger.warn("Vernam push: \(error)") }
        }

        do {
            // 2. Gateway registration.
            let topic = VernamPushConfig.apnsTopic
            let environment = VernamPushConfig.apnsEnvironment
            if let current = state.registration,
               current.gatewayURL != gatewayURL || current.apnsToken != apnsToken || current.topic != topic || current.environment != environment {
                state.staleRegistrations.append(current)
                state.registration = nil
            }
            if state.registration == nil {
                state.registration = try await VernamGatewayClient.register(
                    gatewayURL: gatewayURL, apnsToken: apnsToken, topic: topic, environment: environment,
                )
                try VernamPushStore.save(state)
            }

            // 3. Linked device, given to this MollySocket only.
            if let device = state.device, device.mollySocketURL != mollySocketURL {
                state.staleDevices.append(device)
                state.device = nil
                try VernamPushStore.save(state)
            }
            if state.device == nil {
                await unlinkStaleDevices(&state)
                state.device = try await VernamMollySocketLinker.link(mollySocketURL: mollySocketURL)
                try VernamPushStore.save(state)
            }

            // 4. Hand the credentials and endpoint to MollySocket.
            var status = try await MollySocketClient.register(mollySocketURL, device: state.device!, endpoint: state.registration!.endpoint, ping: true)
            if status == .forbidden {
                // MollySocket dropped this connection for good (the gateway answered 404/410:
                // a dead APNs token or a deleted row). Start over with a new registration and a
                // new linked device.
                Logger.warn("Vernam push: MollySocket says forbidden; new registration and device")
                state.staleRegistrations.append(state.registration!)
                state.registration = try await VernamGatewayClient.register(
                    gatewayURL: gatewayURL, apnsToken: apnsToken, topic: topic, environment: environment,
                )
                state.staleDevices.append(state.device!)
                state.device = nil
                try VernamPushStore.save(state)
                await unlinkStaleDevices(&state)
                state.device = try await VernamMollySocketLinker.link(mollySocketURL: mollySocketURL)
                try VernamPushStore.save(state)
                status = try await MollySocketClient.register(mollySocketURL, device: state.device!, endpoint: state.registration!.endpoint, ping: true)
            }
            guard status == .ok else {
                throw VernamPushError.mollySocket(status: status.rawValue)
            }
        } catch {
            // Keep what was created: a retry reuses it. Replaced registrations stay until the next
            // success (or "turn off"); replaced devices go before the next link.
            record("\(error)")
            throw error
        }

        // 5. MollySocket has the new endpoint: clean up what it replaced.
        state.mode = mode
        var remaining: [VernamGatewayRegistration] = []
        for old in state.staleRegistrations {
            do { try await VernamGatewayClient.delete(old) } catch {
                Logger.warn("Vernam push: stale registration not deleted yet: \(error)")
                remaining.append(old)
            }
        }
        state.staleRegistrations = remaining
        await unlinkStaleDevices(&state)
        record(MollySocketStatus.ok.rawValue)
        Logger.info("Vernam push: connected (MollySocket \(version))")
        return version
    }
}
