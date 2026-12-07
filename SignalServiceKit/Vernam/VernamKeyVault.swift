//
// Copyright 2026 Vernam contributors
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
import Security
public import VernamFfi

/// The iOS `KeyVault` for vernam-ffi (SPEC-v0 2.3): wrap keys and per-pad counters in the
/// Keychain.
///
/// - Every item is `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`: never synced, never in a
///   backup that restores to another device, and unreadable while the phone is locked. The
///   NSE therefore cannot open a pad on a locked phone; v0 decrypts in the main app only.
/// - Items go to the first `keychain-access-groups` entry (no `kSecAttrAccessGroup`), the same
///   group `SSKKeychainStorage` uses, so the app and its extensions share them.
/// - `destroy` is `SecItemDelete`. Crypto-shredding rests on that deletion.
///
/// **Rollback.** iOS has no hardware rollback-resistant counter. The per-pad counter here is a
/// Keychain item, so it rolls back together with the Keychain (a full device restore of an
/// encrypted backup to the same phone). It still catches a rollback of the pad files alone and
/// a crash between the state write and `advanceCounter`. Real rollback detection on iOS rests
/// on the peer's `ACK` (SPEC-v0 2.8); `VernamLaunch` queues ACKs on every launch for that
/// reason. See `docs/integration/ios.md` in the vernam repo.
public final class VernamKeyVault: KeyVault, @unchecked Sendable {
    public static let wrapService = "vernam.wrap"
    public static let counterService = "vernam.counter"
    public static let textStoreService = "vernam.texts"

    public static let shared = VernamKeyVault()

    /// Serializes read-modify-write on counters. Keychain calls are thread-safe on their own.
    private let lock = NSLock()

    public init() {}

    // MARK: KeyVault

    public func newWrapKey() throws -> WrapKey {
        var bytes = [UInt8](repeating: 0, count: 32)
        let rc = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard rc == errSecSuccess else {
            throw VaultError.Failed(reason: "SecRandomCopyBytes failed: \(rc)")
        }
        let key = Data(bytes)
        for i in bytes.indices { bytes[i] = 0 }
        let id = "w-" + UUID().uuidString.lowercased()
        try add(service: Self.wrapService, account: id, value: key)
        return WrapKey(id: id, key: key)
    }

    public func load(id: String) throws -> Data? {
        try read(service: Self.wrapService, account: id)
    }

    public func destroy(id: String) throws {
        try delete(service: Self.wrapService, account: id)
    }

    public func readCounter(padId: Data) throws -> UInt64? {
        lock.lock()
        defer { lock.unlock() }
        return try readCounterLocked(padId: padId)
    }

    public func advanceCounter(padId: Data, value: UInt64) throws {
        lock.lock()
        defer { lock.unlock() }
        let current = try readCounterLocked(padId: padId)
        guard value > current else { return }
        var le = value.littleEndian
        let data = withUnsafeBytes(of: &le) { Data($0) }
        let account = Self.counterAccount(padId)
        if try read(service: Self.counterService, account: account) == nil {
            try add(service: Self.counterService, account: account, value: data)
        } else {
            try update(service: Self.counterService, account: account, value: data)
        }
    }

    /// Removes the counter of a shredded pad. Call it after `VernamPad.destroy()`.
    public func forgetCounter(padId: Data) throws {
        lock.lock()
        defer { lock.unlock() }
        try delete(service: Self.counterService, account: Self.counterAccount(padId))
    }

    // MARK: Text store key

    /// The AES-256 key of `VernamTextStore` (opened and sent pad text, STATUS gap 2), made on
    /// first use. Unlike the pad keys it is `AfterFirstUnlockThisDeviceOnly`: the conversation
    /// view, a notification reply and the send queue run on a locked phone after the first
    /// unlock, like Signal's own database key. Never synced, never restored to another device,
    /// so neither a backup nor a device transfer can open the store.
    public func textStoreKey() throws -> Data {
        lock.lock()
        defer { lock.unlock() }
        let account = "k1"
        if let key = try read(service: Self.textStoreService, account: account) {
            guard key.count == 32 else {
                throw VaultError.Failed(reason: "text store key has \(key.count) bytes")
            }
            return key
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        let rc = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard rc == errSecSuccess else {
            throw VaultError.Failed(reason: "SecRandomCopyBytes failed: \(rc)")
        }
        let key = Data(bytes)
        for i in bytes.indices { bytes[i] = 0 }
        try add(
            service: Self.textStoreService,
            account: account,
            value: key,
            accessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        )
        return key
    }

    // MARK: Counter helpers

    /// A missing entry is 0 (the FFI contract for a platform that keeps counters).
    private func readCounterLocked(padId: Data) throws -> UInt64 {
        guard let data = try read(service: Self.counterService, account: Self.counterAccount(padId)) else {
            return 0
        }
        guard data.count == 8 else {
            throw VaultError.Failed(reason: "counter item has \(data.count) bytes")
        }
        var value: UInt64 = 0
        for (i, byte) in data.enumerated() {
            value |= UInt64(byte) << (8 * UInt64(i))
        }
        return value
    }

    static func counterAccount(_ padId: Data) -> String {
        "c-" + padId.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Keychain primitives

    private func baseQuery(service: String, account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
        ]
    }

    private func add(
        service: String,
        account: String,
        value: Data,
        accessible: CFString = kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
    ) throws {
        var query = baseQuery(service: service, account: account)
        query[kSecAttrAccessible as String] = accessible
        query[kSecValueData as String] = value
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw Self.failure("add", status)
        }
    }

    private func update(service: String, account: String, value: Data) throws {
        let query = baseQuery(service: service, account: account)
        let changes: [String: Any] = [kSecValueData as String: value]
        let status = SecItemUpdate(query as CFDictionary, changes as CFDictionary)
        guard status == errSecSuccess else {
            throw Self.failure("update", status)
        }
    }

    private func read(service: String, account: String) throws -> Data? {
        var query = baseQuery(service: service, account: account)
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            guard let data = item as? Data else {
                throw VaultError.Failed(reason: "keychain item is not data")
            }
            return data
        case errSecItemNotFound:
            return nil
        default:
            throw Self.failure("read", status)
        }
    }

    private func delete(service: String, account: String) throws {
        let status = SecItemDelete(baseQuery(service: service, account: account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw Self.failure("delete", status)
        }
    }

    private static func failure(_ op: String, _ status: OSStatus) -> VaultError {
        if status == errSecInteractionNotAllowed {
            return .Failed(reason: "keychain \(op): locked (errSecInteractionNotAllowed)")
        }
        return .Failed(reason: "keychain \(op): OSStatus \(status)")
    }
}
