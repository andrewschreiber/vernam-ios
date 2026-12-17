//
// Copyright 2026 Vernam contributors
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
import VernamFfi

/// Which pad serves which 1:1 chat ("the chat has an active pad").
///
/// File `<App Group container>/Vernam/links.json`, excluded from backups and never copied by
/// device transfer, like the pads it points at. It stays in the App Group container (the pads
/// moved to the main app's container on 2026-12-16, `VernamStorage`): the share extension's
/// fail-closed `chatHasPad` check reads it. Protection is
/// `completeUntilFirstUserAuthentication`, not `.complete`: the send path must know that a chat
/// has a pad even on a locked phone (a notification reply), or it would fail open.
///
/// The pad setup flow (`VernamTransferSession.confirm`) calls `link` after `PendingPad.confirm()`.
public struct VernamPadLink: Codable, Equatable, Sendable {
    /// The peer's ACI service id string.
    public var peerAci: String
    /// The pad directory name under `VernamStorage.padsDirectory` (the pad id in hex, or a
    /// `VernamPadDirs` name).
    public var padDirectory: String
    /// `padTagFor(padId)` in hex: routes an incoming envelope without opening every pad.
    public var padTag: String
    /// This copy burned sending after a rollback (SPEC-v0 2.8). The core says so only while
    /// the pad stays open (`rollbackDetected`), so the registry keeps it. Nil in older files.
    public var sendingStopped: Bool?

    public init(peerAci: String, padDirectory: String, padTag: String) {
        self.peerAci = peerAci
        self.padDirectory = padDirectory
        self.padTag = padTag
    }
}

public enum VernamPadRegistry {
    struct File: Codable {
        var version = 1
        var links: [VernamPadLink] = []
    }

    public enum RegistryError: Error {
        /// The file exists but cannot be read (before first unlock) or decoded.
        case unreadable
    }

    private static let lock = NSLock()

    static var fileURL: URL {
        VernamStorage.rootDirectory.appendingPathComponent("links.json", isDirectory: false)
    }

    /// Every link. No file means no pads. A file that cannot be read throws, so callers fail
    /// closed.
    public static func links() throws -> [VernamPadLink] {
        lock.lock()
        defer { lock.unlock() }
        return try readLocked().links
    }

    public static func link(forPeerAci aci: String) throws -> VernamPadLink? {
        try links().first { $0.peerAci == aci }
    }

    public static func link(forPadTag tag: Data) throws -> VernamPadLink? {
        let hex = tag.vernamHex
        return try links().first { $0.padTag == hex }
    }

    /// Makes `padId`'s pad the active pad of the chat with `peerAci` (one pad per peer).
    /// `padDirectory` is the directory name under `VernamStorage.padsDirectory` (the setup flow uses
    /// `VernamPadDirs` names); nil means the pad id in hex.
    public static func link(peerAci: String, padId: Data, padDirectory: String? = nil) throws {
        let entry = VernamPadLink(
            peerAci: peerAci,
            padDirectory: padDirectory ?? VernamStorage.padDirectory(padId: padId).lastPathComponent,
            padTag: try padTagFor(padId: padId).vernamHex,
        )
        try update { file in
            file.links.removeAll { $0.peerAci == peerAci || $0.padDirectory == entry.padDirectory }
            file.links.append(entry)
        }
    }

    /// Removes the chat's link (a retired or shredded pad).
    public static func unlink(peerAci: String) throws {
        try update { $0.links.removeAll { $0.peerAci == peerAci } }
    }

    /// Records that the pad in `padDirectory` can no longer send (`VernamPads.sendingStopped`).
    static func markSendingStopped(padDirectory: String) throws {
        try update { file in
            for i in file.links.indices where file.links[i].padDirectory == padDirectory {
                file.links[i].sendingStopped = true
            }
        }
    }

    private static func update(_ change: (inout File) -> Void) throws {
        lock.lock()
        defer { lock.unlock() }
        var file = try readLocked()
        change(&file)
        try FileManager.default.createDirectory(at: VernamStorage.rootDirectory, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(file)
        try data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        var url = fileURL
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }

    private static func readLocked() throws -> File {
        let url = fileURL
        guard FileManager.default.fileExists(atPath: url.path) else { return File() }
        guard
            let data = try? Data(contentsOf: url),
            let file = try? JSONDecoder().decode(File.self, from: data)
        else {
            throw RegistryError.unreadable
        }
        return file
    }
}

extension Data {
    var vernamHex: String { map { String(format: "%02x", $0) }.joined() }
}
