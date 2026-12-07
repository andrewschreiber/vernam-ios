//
// Copyright 2026 Vernam contributors
// SPDX-License-Identifier: AGPL-3.0-only
//

import CryptoKit
import Foundation

/// The pad layer's copy of one message: the opened (or typed) text, or the opened file's
/// metadata, and the envelope it came from.
public struct VernamKeptMessage: Codable, Equatable, Sendable {
    public var text: String?
    /// A `B_*` carrier: the file's own type, name and local copy (`Vernam/files/`).
    public var file: VernamFileInfo?
    /// `VernamCarrierWire.envelopeId` of the received envelope; nil for my own messages. A
    /// second open of the same envelope (`Replay` after a kill) finds its copy by it.
    public var envelopeId: String?

    public init(text: String?, file: VernamFileInfo? = nil, envelopeId: String? = nil) {
        self.text = text
        self.file = file
        self.envelopeId = envelopeId
    }
}

/// Pad text outside Signal's database (STATUS gap 2).
///
/// Signal's message table keeps only the stub ("🔒 Vernam message") as the body of every Vernam
/// message, sent or received. The text lives here, one file per message:
/// `Vernam/texts/<message unique id>`, AES-256-GCM under `VernamKeyVault.textStoreKey()` with the
/// message id as associated data (a file moved to another message does not open).
///
/// So every Signal reader of `body` sees the stub: search (the index holds the stub), the chat
/// list, notifications, quotes, BackupArchive (Secure Backups, link-and-sync), exports, and
/// device transfer (which copies the database and skips `Vernam/`). Only the conversation view
/// (`CVComponentBodyText`) asks this store, and shows the text with no body ranges.
///
/// - Protection: `completeUntilFirstUserAuthentication` and the key `AfterFirstUnlockThisDeviceOnly`,
///   like Signal's database: the chat renders and sends work on a locked phone after the first
///   unlock. Excluded from backups with the rest of `Vernam/`.
/// - The NSE never opens a pad, so it never writes here; the App Group container lets it.
/// - Deleting a message deletes its copy after the commit (`InteractionDeleteManager`); the
///   launch sweep removes copies whose message is gone.
public enum VernamTextStore {
    static var directory: URL { VernamStorage.textsDirectory }

    private static let cache = AtomicValue<[String: VernamKeptMessage]>([:], lock: .init())
    private static let key = AtomicValue<SymmetricKey?>(nil, lock: .init())
    private static let didPrepareDirectory = AtomicBool(false, lock: .init())

    /// Message unique ids are UUID strings; anything else is refused (it names a file).
    static func fileURL(messageId: String) -> URL? {
        guard
            !messageId.isEmpty,
            messageId.count <= 64,
            messageId.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") })
        else {
            return nil
        }
        return directory.appendingPathComponent(messageId, isDirectory: false)
    }

    private static func symmetricKey() throws -> SymmetricKey {
        if let cached = key.get() { return cached }
        let loaded = SymmetricKey(data: try VernamKeyVault.shared.textStoreKey())
        key.set(loaded)
        return loaded
    }

    // MARK: Read

    public static func kept(messageId: String) -> VernamKeptMessage? {
        if let hit = cache.get()[messageId] { return hit }
        guard let url = fileURL(messageId: messageId), let sealed = try? Data(contentsOf: url) else {
            return nil
        }
        do {
            let box = try AES.GCM.SealedBox(combined: sealed)
            let plain = try AES.GCM.open(box, using: try symmetricKey(), authenticating: Data(messageId.utf8))
            let value = try JSONDecoder().decode(VernamKeptMessage.self, from: plain)
            cache.update { $0[messageId] = value }
            return value
        } catch {
            Logger.warn("Vernam: kept text not readable: \(error)")
            return nil
        }
    }

    /// The text the conversation view shows in place of the stub.
    public static func text(messageId: String) -> String? {
        kept(messageId: messageId)?.text
    }

    /// Hook: `CVComponentBodyText`. Only a stub body is looked up (no file access for the rest).
    public static func displayText(for message: TSMessage) -> String? {
        guard message.body == VernamCarrierWire.stubBody, let text = text(messageId: message.uniqueId), !text.isEmpty else {
            return nil
        }
        return text
    }

    // MARK: Write

    /// Writes the copy durably (atomic replace, fsync by `Data.write(options: .atomic)`'s
    /// rename). Idempotent: the same id and value give the same result. False on any failure.
    @discardableResult
    public static func put(_ value: VernamKeptMessage, messageId: String) -> Bool {
        guard let url = fileURL(messageId: messageId) else { return false }
        do {
            let plain = try JSONEncoder().encode(value)
            let box = try AES.GCM.seal(plain, using: try symmetricKey(), authenticating: Data(messageId.utf8))
            guard let combined = box.combined else { return false }
            if !didPrepareDirectory.get() {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                OWSFileSystem.protectFileOrFolder(atPath: directory.path, fileProtectionType: .completeUntilFirstUserAuthentication)
                didPrepareDirectory.set(true)
            }
            try combined.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            let handle = try FileHandle(forWritingTo: url)
            try handle.synchronize()
            try handle.close()
            OWSFileSystem.protectFileOrFolder(atPath: url.path, fileProtectionType: .completeUntilFirstUserAuthentication)
            cache.update { $0[messageId] = value }
            return true
        } catch {
            Logger.warn("Vernam: text not kept: \(error)")
            return false
        }
    }

    public static func remove(messageId: String) {
        cache.update { $0[messageId] = nil }
        guard let url = fileURL(messageId: messageId) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// Hook: `InteractionDeleteManager.didRemove`. The copy (and its opened file) goes after the
    /// commit, so a rolled-back delete keeps it.
    public static func didRemove(_ message: TSMessage, tx: DBWriteTransaction) {
        // Every message with a copy has the stub body; skip the rest (bulk deletes).
        guard message.body == VernamCarrierWire.stubBody else { return }
        let messageId = message.uniqueId
        tx.addSyncCompletion {
            if let file = kept(messageId: messageId)?.file, let url = VernamFiles.existingLocalURL(for: file) {
                try? FileManager.default.removeItem(at: url)
            }
            remove(messageId: messageId)
        }
    }

    // MARK: Sweep

    private static let didSweep = AtomicBool(false, lock: .init())

    /// Removes copies whose message is gone (a delete path that skips `InteractionDeleteManager`).
    /// Once per process, from the inbox queue. A copy younger than an hour stays: an outgoing
    /// message's copy is written inside its insert transaction, before the commit.
    static func sweepOrphansOncePerLaunch() {
        guard didSweep.tryToSetFlag() else { return }
        let fm = FileManager.default
        let names = (try? fm.contentsOfDirectory(atPath: directory.path)) ?? []
        let cutoff = Date().addingTimeInterval(-3600)
        let old = names.filter { name in
            guard let url = fileURL(messageId: name) else { return false }
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            return (modified ?? .distantPast) < cutoff
        }
        guard !old.isEmpty else { return }
        let gone: [String] = SSKEnvironment.shared.databaseStorageRef.read { tx in
            old.filter { TSInteraction.anyFetch(uniqueId: $0, transaction: tx) == nil }
        }
        for name in gone {
            remove(messageId: name)
        }
    }
}
