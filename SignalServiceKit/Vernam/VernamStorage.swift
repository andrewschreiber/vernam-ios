//
// Copyright 2026 Vernam contributors
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation

/// Where pads live, and how they stay out of every backup.
///
/// Layout: `<main app container>/Library/Application Support/Vernam/pads/<name>/` (one
/// `VernamPad` directory each, `FileProtectionType.complete`). The pads are in the main app's
/// own container, not the App Group container, so no extension can see or open them: two
/// processes holding one pad would spend the same keystream twice. vernam-otp also locks each
/// open pad directory (`pad.lock`), and `VernamPads.open` refuses outside the main app.
/// Builds before 2026-12-16 kept the pads in `<App Group container>/Vernam/pads/`;
/// `migratePadsIfNeeded()` moves them once, at main-app launch.
///
/// Everything else (`links.json`, texts, files, calibration, ledger) stays in
/// `<App Group container>/Vernam/`: the share extension's fail-closed `chatHasPad` check reads
/// `links.json`.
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

    /// `<main app container>/Library/Application Support/Vernam/`: the pads only.
    static var padsRootDirectory: URL {
        URL(fileURLWithPath: OWSFileSystem.appLibraryDirectoryPath(), isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)
            .appendingPathComponent(directoryName, isDirectory: true)
    }

    /// The pad directories. Main app only (an extension's container has its own Library).
    public static var padsDirectory: URL {
        padsRootDirectory.appendingPathComponent("pads", isDirectory: true)
    }

    /// Where builds before 2026-12-16 kept the pads (`migratePadsIfNeeded`).
    static var legacyPadsDirectory: URL {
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
        let candidate = URL(fileURLWithPath: path).standardizedFileURL.path
        return [rootDirectory, padsRootDirectory].contains { dir in
            let root = dir.standardizedFileURL.path
            return candidate == root || candidate.hasPrefix(root + "/")
        }
    }

    /// Creates the directories and applies `.complete` protection and backup exclusion to every
    /// item under both roots. Safe to call on every launch. The pads root only in the main app.
    public static func prepare() throws {
        let fm = FileManager.default
        let isMainApp = CurrentAppContext().isMainApp
        var dirs = [rootDirectory, filesDirectory, outboxDirectory]
        if isMainApp {
            dirs += [padsRootDirectory, padsDirectory]
        }
        for dir in dirs {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            guard OWSFileSystem.protectFileOrFolder(atPath: dir.path, fileProtectionType: .complete) else {
                throw VernamStorageError(reason: "could not protect \(dir.lastPathComponent)")
            }
        }
        let linksPath = VernamPadRegistry.fileURL.standardizedFileURL.path
        let textsPath = textsDirectory.standardizedFileURL.path
        let roots = isMainApp ? [rootDirectory, padsRootDirectory] : [rootDirectory]
        let items = roots.flatMap { root -> [URL] in
            guard let walker = fm.enumerator(at: root, includingPropertiesForKeys: nil) else { return [] }
            return walker.compactMap { $0 as? URL }
        }
        for url in items {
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
        migratePadsIfNeeded()
        let items = (try? FileManager.default.contentsOfDirectory(
            at: padsDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
        )) ?? []
        return items.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
    }

    // MARK: - Migration out of the App Group container

    private static let migration = AtomicValue<Bool>(false, lock: .init())

    /// Moves every item of `legacyPadsDirectory` into `padsDirectory`, once per process, in the
    /// main app only. `VernamLaunch` calls it at launch; `VernamPads.open`, `VernamPadDirs` and
    /// `padDirectories()` callers call it before they touch a pad, so no pad is opened at its old
    /// path. Returns true when no legacy item is left.
    ///
    /// Crash-safe and idempotent: each item moves with one `renamex_np(RENAME_EXCL)`, which is
    /// atomic on one volume and never replaces an existing item. A pad directory is therefore in
    /// one place or the other, never in both. A crash leaves the rest for the next launch.
    /// Markers (`.unconfirmed`) move first, so an unconfirmed pad never arrives without its
    /// marker. An item that cannot move (a name already taken, another volume) stays where it is,
    /// is logged, and is never opened there: only `padsDirectory` is read.
    @discardableResult
    public static func migratePadsIfNeeded() -> Bool {
        guard CurrentAppContext().isMainApp else { return false }
        return migration.update { done in
            if done { return true }
            done = migrateLocked()
            return done
        }
    }

    private static func migrateLocked() -> Bool {
        let fm = FileManager.default
        let legacy = legacyPadsDirectory
        guard fm.fileExists(atPath: legacy.path) else { return true }
        let names: [String]
        do {
            try fm.createDirectory(at: padsDirectory, withIntermediateDirectories: true)
            for dir in [padsRootDirectory, padsDirectory] {
                guard OWSFileSystem.protectFileOrFolder(atPath: dir.path, fileProtectionType: .complete) else {
                    throw VernamStorageError(reason: "could not protect \(dir.lastPathComponent)")
                }
            }
            names = try fm.contentsOfDirectory(atPath: legacy.path)
        } catch {
            Logger.warn("Vernam: pads not migrated: \(error)")
            return false
        }
        let markerSuffix = VernamPadDirs.markerSuffix
        let ordered = names.filter { $0.hasSuffix(markerSuffix) } + names.filter { !$0.hasSuffix(markerSuffix) }
        var left = 0
        for name in ordered {
            let source = legacy.appendingPathComponent(name)
            let target = padsDirectory.appendingPathComponent(name)
            if renamex_np(source.path, target.path, UInt32(RENAME_EXCL)) == 0 {
                continue
            }
            let code = errno
            if code == EEXIST, name.hasSuffix(markerSuffix) {
                // An empty marker that is already there: the old one adds nothing.
                try? fm.removeItem(at: source)
                continue
            }
            left += 1
            Logger.error("Vernam: a pad item was not migrated (errno \(code)); it stays unused at its old path")
        }
        if left == 0 {
            // `rmdir` removes only an empty directory: nothing is deleted with it.
            _ = rmdir(legacy.path)
            Logger.info("Vernam: \(ordered.count) pad item(s) migrated out of the App Group container")
        }
        return left == 0
    }
}
