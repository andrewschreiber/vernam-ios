//
// Copyright 2026 Vernam contributors
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
import Security
import VernamFfi

/// The vernam-ffi install rule on disk (crates/vernam-ffi/README.md, "Install rule").
///
/// Every transfer writes into a fresh `pads/pad-<16 random hex>/` (`VernamStorage.padsDirectory`) directory with a
/// sibling marker file `pad-<hex>.unconfirmed`. Only "They match" (`PendingPad.confirm()`) links
/// the pad to the chat and then removes the marker. A directory whose marker is still there
/// after a crash, a failed transfer or an abandoned verify is shredded by `shredUnconfirmed()`
/// (the pad screen calls it when it opens; nothing runs it while a transfer is live).
///
/// The directory name is not the pad id: the sender picks the pad id inside the transfer, after
/// the directory must exist. `VernamPadRegistry` stores the name.
/// The same layout as the Android fork (`chat.vernam.pad.PadDirs`).
public enum VernamPadDirs {
    static let markerSuffix = ".unconfirmed"

    /// Directories handed out by this process and not yet confirmed or discarded. They are
    /// never shredded by `shredUnconfirmed()` (a transfer may be writing into them).
    private static let live = AtomicValue<Set<String>>([], lock: .init())

    /// A new empty pad directory and its marker.
    public static func makePending() throws -> URL {
        guard CurrentAppContext().isMainApp else {
            throw VernamStorageError(reason: "pads are made only in the main app")
        }
        VernamStorage.migratePadsIfNeeded()
        try VernamStorage.prepare()
        var random = Data(count: 8)
        let status = random.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 8, $0.baseAddress!) }
        guard status == errSecSuccess else {
            throw VernamStorageError(reason: "no random bytes for a pad directory")
        }
        let name = "pad-" + random.vernamHex
        let dir = VernamStorage.padsDirectory.appendingPathComponent(name, isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        try Data().write(to: marker(for: name), options: [.atomic, .completeFileProtection])
        for url in [dir, marker(for: name)] {
            _ = OWSFileSystem.protectFileOrFolder(atPath: url.path, fileProtectionType: .complete)
        }
        live.update { $0.insert(name) }
        return dir
    }

    /// The pad is linked to its chat: drop the marker.
    static func markConfirmed(directoryName: String) {
        do {
            try FileManager.default.removeItem(at: marker(for: directoryName))
        } catch {
            // `shredUnconfirmed` skips a linked directory, so a marker left here is harmless.
            Logger.warn("Vernam: marker of a confirmed pad not removed: \(error)")
        }
        live.update { $0.remove(directoryName) }
    }

    /// The transfer failed or was discarded (the FFI already removed the pad files).
    public static func release(directory: URL) {
        let name = directory.lastPathComponent
        live.update { $0.remove(name) }
        removeDirectoryAndMarker(name: name)
    }

    /// Shreds every pad directory that still has a marker, is not live in this process and is
    /// not named by a `VernamPadRegistry` link. A linked directory is a chat's pad: its marker
    /// is left over (a crash between `link` and `markConfirmed`, or a failed removal) and is
    /// removed instead. If the link list cannot be read, nothing is shredded.
    /// Blocking (FFI, file I/O). Main app only: the pads are in its container, and an
    /// extension must never open one (it does nothing there).
    public static func shredUnconfirmed() {
        guard CurrentAppContext().isMainApp else {
            Logger.warn("Vernam: shredUnconfirmed refused outside the main app")
            return
        }
        VernamStorage.migratePadsIfNeeded()
        let fm = FileManager.default
        let items = (try? fm.contentsOfDirectory(atPath: VernamStorage.padsDirectory.path)) ?? []
        let liveNames = live.get()
        let linkedNames: Set<String>
        do {
            linkedNames = Set(try VernamPadRegistry.links().map(\.padDirectory))
        } catch {
            Logger.warn("Vernam: pad links unreadable, unconfirmed pads kept: \(error)")
            return
        }
        for item in items where item.hasSuffix(markerSuffix) {
            let name = String(item.dropLast(markerSuffix.count))
            guard !liveNames.contains(name) else { continue }
            guard !linkedNames.contains(name) else {
                try? fm.removeItem(at: marker(for: name))
                Logger.info("Vernam: removed the stale marker of a linked pad")
                continue
            }
            let dir = VernamStorage.padsDirectory.appendingPathComponent(name, isDirectory: true)
            if fm.fileExists(atPath: dir.path) {
                do {
                    // Opening and shredding also destroys the pad's wrap keys.
                    try VernamPad.open(dir: dir.path, vault: VernamKeyVault.shared).shred()
                } catch {
                    // No state (the transfer failed before the pad was written): only files.
                    Logger.info("Vernam: unconfirmed pad not opened (\(error)); removing its files")
                }
            }
            removeDirectoryAndMarker(name: name)
            Logger.info("Vernam: shredded an unconfirmed pad directory")
        }
    }

    private static func removeDirectoryAndMarker(name: String) {
        let fm = FileManager.default
        let dir = VernamStorage.padsDirectory.appendingPathComponent(name, isDirectory: true)
        try? fm.removeItem(at: dir)
        try? fm.removeItem(at: marker(for: name))
    }

    private static func marker(for name: String) -> URL {
        VernamStorage.padsDirectory.appendingPathComponent(name + markerSuffix, isDirectory: false)
    }
}
