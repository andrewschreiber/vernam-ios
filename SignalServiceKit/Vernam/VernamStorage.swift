//
// Copyright 2026 Vernam contributors
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation

/// Where pads live, and how they stay out of every backup.
///
/// Layout: `<App Group container>/Vernam/pads/<pad id hex>/` (one `VernamPad` directory each).
/// The App Group container lets the NSE see the files later; with `FileProtectionType.complete`
/// it cannot read them while the phone is locked, which v0 accepts (no decrypt in the NSE).
///
/// Backups (SPEC-v0 2.3: "State and pad files are excluded from backups"):
/// - iCloud and Finder/iTunes backups: every directory and file here gets
///   `isExcludedFromBackup = true` (through `OWSFileSystem.protectFileOrFolder`). Files the
///   Rust core writes later inside an excluded directory are excluded with it; `prepare()`
///   re-applies the flag on every launch anyway.
/// - Signal's own exports: device transfer copies a fixed folder list
///   (`OutgoingDeviceTransferTask.buildManifest`), which has a `// VERNAM:` filter as a guard.
///   No pad byte, pad state, key or pad text is stored in the database or in
///   `UserDefaults.standard` (device transfer copies standard defaults). The database holds
///   labels, envelopes and message ids (`VernamMessageStore`), and the stub as the body of every
///   Vernam message. The text is in `Vernam/texts/` (`VernamTextStore`, STATUS gap 2).
/// - Message backups (`BackupArchive`: Secure Backups and link-and-sync to a new Desktop) read
///   bodies, so they carry the stub. `BackupArchiveTSMessageContentsArchiver` keeps its
///   `// VERNAM:` hooks (`VernamPlaintextGuard`) for the message and its quotes.
/// - Device transfer copies the database (stubs) and skips `Vernam/`; the text store key is a
///   `ThisDeviceOnly` Keychain item, so the new phone shows the stub.
public struct VernamStorageError: Error {
    public let reason: String
}

public enum VernamStorage {
    public static let directoryName = "Vernam"

    public static var rootDirectory: URL {
        URL(fileURLWithPath: OWSFileSystem.appSharedDataDirectoryPath(), isDirectory: true)
            .appendingPathComponent(directoryName, isDirectory: true)
    }

    public static var padsDirectory: URL {
        rootDirectory.appendingPathComponent("pads", isDirectory: true)
    }

    /// Opened pad-protected files (SPEC-v0 2.9), received and sent: `.complete`, excluded from
    /// backups, never in Signal's attachment store. `VernamFiles` names and sweeps them.
    public static var filesDirectory: URL {
        rootDirectory.appendingPathComponent("files", isDirectory: true)
    }

    /// Opened and sent pad text (`VernamTextStore`): `completeUntilFirstUserAuthentication`.
    static var textsDirectory: URL {
        rootDirectory.appendingPathComponent("texts", isDirectory: true)
    }

    /// Plaintext for a moment: a long text written out before `encryptFile`, removed at once.
    static var outboxDirectory: URL {
        rootDirectory.appendingPathComponent("outbox", isDirectory: true)
    }

    public static func padDirectory(padId: Data) -> URL {
        padsDirectory.appendingPathComponent(padId.map { String(format: "%02x", $0) }.joined(), isDirectory: true)
    }

    /// True for a path inside the Vernam directory. Export code uses it as a filter.
    public static func isVernamPath(_ path: String) -> Bool {
        let root = rootDirectory.standardizedFileURL.path
        let candidate = URL(fileURLWithPath: path).standardizedFileURL.path
        return candidate == root || candidate.hasPrefix(root + "/")
    }

    /// Creates the directories and applies `.complete` protection and backup exclusion to every
    /// item under the root. Safe to call on every launch.
    public static func prepare() throws {
        let fm = FileManager.default
        for dir in [rootDirectory, padsDirectory, filesDirectory, outboxDirectory] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            guard OWSFileSystem.protectFileOrFolder(atPath: dir.path, fileProtectionType: .complete) else {
                throw VernamStorageError(reason: "could not protect \(dir.lastPathComponent)")
            }
        }
        guard let walker = fm.enumerator(at: rootDirectory, includingPropertiesForKeys: nil) else {
            return
        }
        let linksPath = VernamPadRegistry.fileURL.standardizedFileURL.path
        let textsPath = textsDirectory.standardizedFileURL.path
        for case let url as URL in walker {
            // The chat-to-pad links and the text store must stay readable on a locked phone
            // (VernamPadRegistry, VernamTextStore).
            let path = url.standardizedFileURL.path
            let protection: FileProtectionType = path == linksPath || path == textsPath || path.hasPrefix(textsPath + "/")
                ? .completeUntilFirstUserAuthentication
                : .complete
            guard OWSFileSystem.protectFileOrFolder(atPath: url.path, fileProtectionType: protection) else {
                throw VernamStorageError(reason: "could not protect an item")
            }
        }
    }

    /// The directories of every stored pad (confirmed or not; see the FFI install rule).
    public static func padDirectories() -> [URL] {
        let items = (try? FileManager.default.contentsOfDirectory(
            at: padsDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
        )) ?? []
        return items.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
    }
}
