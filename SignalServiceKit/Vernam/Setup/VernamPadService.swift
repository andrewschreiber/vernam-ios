//
// Copyright 2026 Vernam contributors
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
import LibSignalClient
import VernamFfi

/// What the pad screen shows for one chat. Plain values, so the UI target needs no FFI types.
public struct VernamPadStatus: Sendable {
    public struct Direction: Sendable {
        /// Pad bytes left in this direction's text, bulk and control regions (no reserve).
        public var bytesLeft: UInt64
        public var bytesTotal: UInt64
        /// 256-byte text messages left (text region; for my side, own reserve slabs too).
        public var textMessagesLeft: UInt64
        public var bulkBytesLeft: UInt64
    }

    public var padIdHex: String
    public var padTagHex: String
    public var directoryName: String
    public var totalLen: UInt64
    /// "I" or "R" (SPEC-v0 2.1).
    public var role: String
    /// 0, 1 or 2 (SPEC-v0 4). 2 is never a one-time pad.
    public var grade: Int
    public var rollbackDetected: Bool
    public var retired: Bool
    public var pendingControls: UInt32
    public var mine: Direction
    public var peer: Direction
    /// Reserve slabs (1 MiB each) not yet given to either side, and my own.
    public var reserveBytesLeft: UInt64
    public var ownedSlabs: UInt32

    public var gradeLabel: String { VernamPadService.gradeLabel(grade) }
}

public enum VernamPadServiceError: Error, CustomStringConvertible {
    case notAPadChat
    case noIdentity(String)
    case noPad
    case pad(String)

    public var description: String {
        switch self {
        case .notAPadChat: return "Pads are for 1:1 chats only."
        case .noIdentity(let who): return "No identity key for \(who). Open the chat and send a message first."
        case .noPad: return "This chat has no pad."
        case .pad(let reason): return reason
        }
    }
}

/// The identities a pad is bound to (SPEC-v0 2.1, 33-byte `0x05 || key`).
public struct VernamPadParties: Sendable {
    public var peerAci: String
    public var myIdentity: Data
    public var peerIdentity: Data
}

/// Pad screen operations (docs/integration/ios.md 7). Every call that touches the FFI blocks:
/// call it off the main thread.
public enum VernamPadService {

    public static func gradeLabel(_ grade: Int) -> String {
        switch grade {
        case 0: return "Grade 0: camera noise only (one-time pad)"
        case 1: return "Grade 1: camera noise mixed with the system generator"
        default: return "Grade 2: system generator only (not a one-time pad)"
        }
    }

    static func gradeNumber(_ grade: EntropyGrade) -> Int {
        switch grade {
        case .physicalTrng: return 0
        case .trngXorCsprng: return 1
        case .csprngOnly: return 2
        }
    }

    /// The peer ACI of a 1:1 chat that can hold a pad, else nil.
    public static func peerAci(of thread: TSThread) -> String? {
        VernamOutgoing.peerAci(of: thread)
    }

    /// Both identity keys for a pad with the chat's peer. The peer's key is the one Signal
    /// has now; the pad is bound to it, so a safety-number change needs a new pad.
    public static func parties(for thread: TSThread) throws -> VernamPadParties {
        guard
            let contactThread = thread as? TSContactThread,
            !contactThread.isNoteToSelf,
            let peer = contactThread.contactAddress.aci
        else {
            throw VernamPadServiceError.notAPadChat
        }
        let bridge = DependenciesBridge.shared
        return try bridge.db.read { tx in
            guard let mine = bridge.identityManager.identityKeyPair(for: .aci, tx: tx) else {
                throw VernamPadServiceError.noIdentity("this device")
            }
            guard let peerKey = try? bridge.identityManager.identityKey(for: peer, tx: tx) else {
                throw VernamPadServiceError.noIdentity("the other person")
            }
            return VernamPadParties(
                peerAci: peer.serviceIdString,
                myIdentity: mine.identityKeyPair.identityKey.serialize(),
                peerIdentity: peerKey.serialize(),
            )
        }
    }

    /// The chat's pad status, nil when the chat has no pad. Throws when the pad cannot be read.
    public static func status(peerAci: String) throws -> VernamPadStatus? {
        guard let link = try VernamPadRegistry.link(forPeerAci: peerAci) else { return nil }
        do {
            let pad = try VernamPads.open(link)
            return try status(of: pad, directoryName: link.padDirectory)
        } catch let error as PadError {
            if case .Closed = error { VernamPads.evict(padDirectory: link.padDirectory) }
            throw VernamPadServiceError.pad("Pad not readable: \(VernamPads.receiveReason(for: error)). Unlock the phone and try again.")
        }
    }

    static func status(of pad: VernamPad, directoryName: String) throws -> VernamPadStatus {
        let info = try pad.info()
        let budget = try pad.budget()
        var mine = VernamPadStatus.Direction(bytesLeft: 0, bytesTotal: 0, textMessagesLeft: budget.textMessagesLeft, bulkBytesLeft: budget.bulkBytesRemaining)
        var peer = VernamPadStatus.Direction(bytesLeft: 0, bytesTotal: 0, textMessagesLeft: 0, bulkBytesLeft: 0)
        var reserve: UInt64 = 0
        for region in budget.regions {
            if region.region == .reserve {
                reserve += region.remaining
                continue
            }
            if region.mine {
                mine.bytesLeft += region.remaining
                mine.bytesTotal += region.len
            } else {
                peer.bytesLeft += region.remaining
                peer.bytesTotal += region.len
                switch region.region {
                case .textIr, .textRi: peer.textMessagesLeft += region.messagesLeft
                case .bulkIr, .bulkRi: peer.bulkBytesLeft += region.remaining
                default: break
                }
            }
        }
        return VernamPadStatus(
            padIdHex: info.padId.vernamHex,
            padTagHex: info.padTag.vernamHex,
            directoryName: directoryName,
            totalLen: info.totalLen,
            role: info.role == .i ? "I" : "R",
            grade: gradeNumber(info.entropyGrade),
            rollbackDetected: info.rollbackDetected,
            retired: info.retired,
            pendingControls: info.pendingControls,
            mine: mine,
            peer: peer,
            reserveBytesLeft: reserve,
            ownedSlabs: budget.ownedSlabs,
        )
    }

    /// Retires the chat's pad: the `RETIRE` envelope is queued to the peer (the durable send
    /// job keeps the envelope, so the pad itself is not needed to deliver it), then the pad is
    /// shredded here and the chat is unlinked. Deviation from the FFI note "shred after it is
    /// delivered": the job queue holds the envelope, so shredding at once loses nothing.
    public static func retire(peerAci: String) throws {
        guard let link = try VernamPadRegistry.link(forPeerAci: peerAci) else { throw VernamPadServiceError.noPad }
        let pad = try VernamPads.open(link)
        let info = try pad.info()
        var envelopes = (try? pad.takePendingControls()) ?? []
        if !info.retired {
            envelopes.append(try pad.retire())
        }
        let queued = SSKEnvironment.shared.databaseStorageRef.write { tx in
            VernamControlMessage.send(envelopes, toPeerAci: peerAci, tx: tx)
        }
        guard queued || envelopes.isEmpty else {
            throw VernamPadServiceError.pad("Not registered: the retire notice could not be queued. Nothing was changed.")
        }
        try shredLinked(link, pad: pad, padId: info.padId)
    }

    /// Shreds the chat's pad without telling the peer (the peer retired it, or it is damaged).
    public static func shred(peerAci: String) throws {
        guard let link = try VernamPadRegistry.link(forPeerAci: peerAci) else { throw VernamPadServiceError.noPad }
        let pad = try? VernamPads.open(link)
        let padId = try? pad?.info().padId
        try shredLinked(link, pad: pad, padId: padId)
    }

    private static func shredLinked(_ link: VernamPadLink, pad: VernamPad?, padId: Data?) throws {
        try VernamPadRegistry.unlink(peerAci: link.peerAci)
        VernamPads.evict(padDirectory: link.padDirectory)
        if let pad {
            try? pad.shred()
        }
        try? FileManager.default.removeItem(
            at: VernamStorage.padsDirectory.appendingPathComponent(link.padDirectory, isDirectory: true),
        )
        if let padId {
            try? VernamKeyVault.shared.forgetCounter(padId: padId)
        }
    }

    /// Sends queued control envelopes (ACK, LOW, GIFT, EPOCH) now.
    public static func sendPendingControls(peerAci: String) throws -> Int {
        guard let link = try VernamPadRegistry.link(forPeerAci: peerAci) else { throw VernamPadServiceError.noPad }
        let envelopes = try VernamPads.open(link).takePendingControls()
        guard !envelopes.isEmpty else { return 0 }
        let queued = SSKEnvironment.shared.databaseStorageRef.write { tx in
            VernamControlMessage.send(envelopes, toPeerAci: peerAci, tx: tx)
        }
        guard queued else { throw VernamPadServiceError.pad("Not registered.") }
        return envelopes.count
    }

    /// The SPEC-v0 2.9 default for one file: pad-protected only up to 16 MiB and only if the
    /// pad has room. Nil when the chat has no pad.
    public static func attachmentCanBePadProtected(peerAci: String, byteCount: UInt64) -> Bool {
        guard let link = try? VernamPadRegistry.link(forPeerAci: peerAci), let pad = try? VernamPads.open(link) else {
            return false
        }
        return (try? pad.recommendAttachmentMode(len: byteCount)) == .padProtected
    }
}
