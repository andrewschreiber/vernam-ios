//
// Copyright 2026 Vernam contributors
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
import Security
import VernamFfi

/// Keeps the core's push state (`PushMachine.stateJson()`) in the Keychain (service
/// `vernam.push`, account `core-state`), never in the database or `UserDefaults.standard`:
/// device transfer and backups copy those (docs/integration/ios.md 13.4). The state holds the
/// MollySocket linked device's password.
///
/// `AfterFirstUnlockThisDeviceOnly`: the token sync can run in the background after a reboot
/// and first unlock; the item never syncs or restores to another device.
///
/// Migration: before the core (2026-12-09) the app kept its own Codable `VernamPushState` under
/// account `state`. No build with it was released and none ran against a MollySocket (no
/// server existed), so normally no such item exists. If one does, `loadJSON` converts it once
/// to the core's JSON, keeping the gateway registrations and the linked device (so "Turn off"
/// can still delete and unlink them), writes `core-state`, then deletes `state`.
enum VernamPushStore {
    static let service = "vernam.push"
    static let account = "core-state"
    static let legacyAccount = "state"

    /// The stored state JSON, or nil when push was never set up.
    static func loadJSON() -> String? {
        if let data = read(account: account) {
            return String(data: data, encoding: .utf8)
        }
        guard let legacy = read(account: legacyAccount) else { return nil }
        guard let json = LegacyPushState.coreJSON(from: legacy), (try? PushMachine(stateJson: json)) != nil else {
            // Keep the old item: it may hold a linked device's password.
            Logger.warn("Vernam push: the pre-core push state could not be converted; push starts off")
            return nil
        }
        do {
            try save(json)
            delete(account: legacyAccount)
            Logger.info("Vernam push: converted the pre-core push state")
        } catch {
            Logger.warn("Vernam push: \(error)")
        }
        return json
    }

    static func save(_ json: String) throws {
        let data = Data(json.utf8)
        let update: [String: Any] = [kSecValueData as String: data]
        var status = SecItemUpdate(baseQuery(account: account) as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var add = baseQuery(account: account)
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            add[kSecValueData as String] = data
            status = SecItemAdd(add as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw OWSGenericError("Vernam push: keychain write failed: \(status)")
        }
    }

    private static func read(account: String) -> Data? {
        var query = baseQuery(account: account)
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else {
            if status != errSecItemNotFound {
                Logger.warn("Vernam push: keychain read failed: \(status)")
            }
            return nil
        }
        return data
    }

    private static func delete(account: String) {
        let status = SecItemDelete(baseQuery(account: account) as CFDictionary)
        if status != errSecSuccess, status != errSecItemNotFound {
            Logger.warn("Vernam push: keychain delete failed: \(status)")
        }
    }

    private static func baseQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
        ]
    }
}

/// The pre-core format (`VernamPushState`, Swift `JSONEncoder` defaults), read once for the
/// migration above. Delete it once no development install can still hold one.
private struct LegacyPushState: Decodable {
    struct Registration: Decodable {
        var gatewayURL: URL
        var endpoint: URL
        var deleteToken: String
        var apnsToken: String
        var topic: String
        var environment: String
    }

    struct Device: Decodable {
        var aci: String
        var deviceId: UInt32
        var password: String
        var mollySocketURL: URL
        var createdHere: Bool
    }

    var mode: String
    var selfHostedMollySocketURL: URL?
    var selfHostedGatewayURL: URL?
    var hostedConsentDate: Date?
    var registration: Registration?
    var device: Device?
    var lastStatus: String?
    var lastCheck: Date?
    var staleRegistrations: [Registration]?
    var staleDevices: [Device]?

    /// The same state as the core's `PushState` JSON (crates/vernam-push `machine.rs`).
    static func coreJSON(from data: Data) -> String? {
        guard let old = try? JSONDecoder().decode(LegacyPushState.self, from: data) else { return nil }
        func provider(_ r: Registration?) -> [String: Any] {
            ["kind": "apns", "token": r?.apnsToken ?? "", "topic": r?.topic ?? VernamPushConfig.apnsTopic,
             "environment": r?.environment == "sandbox" ? "sandbox" : "production"]
        }
        func registration(_ r: Registration) -> [String: Any] {
            ["gateway_url": r.gatewayURL.absoluteString, "endpoint": r.endpoint.absoluteString,
             "delete_token": r.deleteToken, "provider": provider(r)]
        }
        func device(_ d: Device) -> [String: Any] {
            ["aci": d.aci, "device_id": d.deviceId, "password": d.password,
             "mollysocket_url": d.mollySocketURL.absoluteString, "created_here": d.createdHere]
        }
        func seconds(_ date: Date?) -> Any { date.map { UInt64(max(0, $0.timeIntervalSince1970)) } ?? NSNull() }

        // Only self-hosted could ever be on: the hosted URL was nil in every pre-core build. A
        // target with no gateway is dropped (the core needs one for APNs); the user sets it again.
        var target: Any = NSNull()
        if old.mode == "selfHosted", let molly = old.selfHostedMollySocketURL, let gateway = old.selfHostedGatewayURL ?? old.registration?.gatewayURL {
            target = ["hosted": false, "mollysocket_url": molly.absoluteString,
                      "gateway_url": gateway.absoluteString, "provider": provider(old.registration)] as [String: Any]
        }
        let state: [String: Any] = [
            "target": target,
            "hosted_consent_at": seconds(old.hostedConsentDate),
            "registration": old.registration.map(registration) ?? NSNull(),
            "device": old.device.map(device) ?? NSNull(),
            "stale_registrations": (old.staleRegistrations ?? []).map(registration),
            "stale_devices": (old.staleDevices ?? []).map(device),
            "last_status": old.lastStatus ?? NSNull(),
            "last_check": seconds(old.lastCheck),
            "mollysocket_version": NSNull(),
        ]
        guard let json = try? JSONSerialization.data(withJSONObject: state) else { return nil }
        return String(data: json, encoding: .utf8)
    }
}
