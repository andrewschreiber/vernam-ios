//
// Copyright 2026 Vernam contributors
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
import Security

/// Which MollySocket wakes this phone.
public enum VernamPushMode: String, Codable, Sendable {
    /// No push: messages arrive when the app opens (and through background refresh).
    case off
    /// The user's own MollySocket (the default choice).
    case selfHosted
    /// Vernam's hosted MollySocket, only after the `CONSENT.md` screen.
    case hosted
}

/// One apns-gateway registration (`POST /v1/register` answer plus what was registered).
public struct VernamGatewayRegistration: Codable, Equatable, Sendable {
    public var gatewayURL: URL
    public var endpoint: URL
    public var deleteToken: String
    public var apnsToken: String
    public var topic: String
    public var environment: String

    /// The `<id>` of `https://<host>/push/<id>`, used by `DELETE /v1/register/<id>`.
    public var id: String { endpoint.lastPathComponent }
}

/// The MollySocket linked device's credentials, and the MollySocket they were given to.
public struct VernamMollySocketDevice: Codable, Equatable, Sendable {
    public var aci: String
    public var deviceId: UInt32
    public var password: String
    public var mollySocketURL: URL
    /// True when this phone (the primary) created the device and may unlink it.
    public var createdHere: Bool
}

public struct VernamPushState: Codable, Equatable, Sendable {
    public var mode: VernamPushMode = .off
    public var selfHostedMollySocketURL: URL?
    public var selfHostedGatewayURL: URL?
    public var hostedConsentDate: Date?
    public var registration: VernamGatewayRegistration?
    public var device: VernamMollySocketDevice?
    /// The last status MollySocket answered (`ok`, `forbidden`, ...), or a local error.
    public var lastStatus: String?
    public var lastCheck: Date?
    /// Old gateway registrations to delete once MollySocket has the new endpoint
    /// (deleting first would make MollySocket see 404 and drop the account).
    public var staleRegistrations: [VernamGatewayRegistration] = []
    /// Linked devices replaced (new MollySocket, or `forbidden`), to unlink after the next success.
    public var staleDevices: [VernamMollySocketDevice] = []

    public init() {}
}

/// Keeps `VernamPushState` in the Keychain (service `vernam.push`), never in the database or
/// `UserDefaults.standard`: device transfer and backups copy those (docs/integration/ios.md 13.4).
///
/// `AfterFirstUnlockThisDeviceOnly`: the token sync can run in the background after a reboot
/// and first unlock; the item never syncs or restores to another device.
enum VernamPushStore {
    static let service = "vernam.push"
    static let account = "state"

    static func load() -> VernamPushState {
        var query = baseQuery()
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else {
            if status != errSecItemNotFound {
                Logger.warn("Vernam push: keychain read failed: \(status)")
            }
            return VernamPushState()
        }
        do {
            return try JSONDecoder().decode(VernamPushState.self, from: data)
        } catch {
            Logger.warn("Vernam push: stored state unreadable: \(error)")
            return VernamPushState()
        }
    }

    static func save(_ state: VernamPushState) throws {
        let data = try JSONEncoder().encode(state)
        let update: [String: Any] = [kSecValueData as String: data]
        var status = SecItemUpdate(baseQuery() as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var add = baseQuery()
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            add[kSecValueData as String] = data
            status = SecItemAdd(add as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw OWSGenericError("Vernam push: keychain write failed: \(status)")
        }
    }

    private static func baseQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
        ]
    }
}
