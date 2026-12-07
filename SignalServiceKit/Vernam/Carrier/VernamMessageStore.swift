//
// Copyright 2026 Vernam contributors
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation

/// The protection label of one message (SPEC-v0 3, "the UI labels each item").
public struct VernamMessageLabel: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable {
        /// Sent in a VENV1 envelope, or received and opened with the pad.
        case padProtected
        /// Received; the envelope waits for the main app (the NSE never opens a pad).
        case pending
        /// The pad layer failed. Outgoing: never sent. Incoming: the stub stays.
        case failed
        /// In a chat with an active pad, but sent through Signal only (attachments in v0).
        case signalOnly
    }

    public var state: State
    /// A short reason for `failed` and `signalOnly`, shown to the user.
    public var reason: String?
    /// Outgoing `padProtected` only: the envelope, made once at enqueue time. Every retry,
    /// resend and sent transcript reuses it, so a retry never spends new pad.
    public var envelope: Data?
    /// A message carried as a `B_*` file (SPEC-v0 2.9): a pad-protected file, or a text too long
    /// for the 16 KiB text bucket. The envelope is the message's one carrier attachment. Stored
    /// without name and type (`setLabel`); read those from `VernamTextStore`.
    public var file: VernamFileInfo?

    public init(state: State, reason: String? = nil, envelope: Data? = nil, file: VernamFileInfo? = nil) {
        self.state = state
        self.reason = reason
        self.envelope = envelope
        self.file = file
    }

    /// An outgoing `failed` text label whose cause may pass (a locked Keychain, a busy file):
    /// Resend runs the pad again. Every other failed label is final, every file label too (its
    /// body is a placeholder, never the file).
    var isRetryableFailure: Bool {
        state == .failed && envelope == nil && file == nil && reason == VernamPads.temporarySendReason
    }

    /// The text appended to the message footer. A pad-protected message also shows the lock
    /// icon (`CVComponentFooter`), so its text carries no lock.
    public var footerText: String {
        switch state {
        case .padProtected: return OWSLocalizedString("VERNAM_PROTECTION_PAD", comment: "Protection label for a file or message sealed with the one-time pad.")
        case .pending: return "🔒 " + OWSLocalizedString("VERNAM_FILE_OPENING", comment: "State of a received pad-protected message or file while it is being opened.")
        case .failed:
            // The reason is stored with the message, so it stays in English.
            return "⚠︎ " + String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_LABEL_FAILED_FORMAT", comment: "Message footer when the pad failed for this message. Embeds a short reason in English."), reason ?? OWSLocalizedString("VERNAM_LABEL_FAILED", comment: "Short reason in a message footer when no other reason is known."))
        case .signalOnly: return OWSLocalizedString("VERNAM_PROTECTION_SIGNAL_ONLY", comment: "Protection label for a file or message sent with Signal encryption only, not the one-time pad.")
        }
    }
}

/// One received envelope the main app has not opened yet.
struct VernamInboxItem: Codable, Equatable {
    /// The stub message to update; nil for a control envelope (no message is stored for it).
    /// For a sent transcript of my own linked device, the outgoing message.
    var messageId: String?
    /// The chat's peer: the sender of an incoming envelope, the destination of a sent transcript.
    var senderAci: String
    /// Empty for a file item: its envelope is the message's carrier attachment, opened once the
    /// main app has downloaded it.
    var envelope: Data
    /// True for a carrier attachment (`B_*`); nil in items stored before files existed.
    var isFile: Bool?
    var received: Date
    /// True for a sent transcript from my own linked device (SPEC-v0 2.10, `decryptFrom`);
    /// nil or false for the peer. Nil in items stored before linked devices existed.
    var fromOwnDevice: Bool?
}

/// Labels, waiting envelopes and the ids of Vernam messages, in Signal's `keyvalue` table.
///
/// Why the database, not a file under `Vernam/`: the NSE stores an envelope on a locked phone
/// in the same transaction as the stub message, and the conversation view reads labels inside
/// its read transaction. Neither works with a `.complete` file. Only labels, ciphertext
/// envelopes and message ids live here, never pad bytes, pad state, keys, pad text or a pad
/// file's name or type (both are in `VernamTextStore`). A file label keeps the size and the
/// generated local name, whose extension (".pdf") QuickLook needs; a device transfer that copies
/// the database carries those, and no secret (the new phone has no pad and shows the stub).
public enum VernamMessageStore {
    static let labels = NewKeyValueStore(collection: "VernamMessageLabel")
    static let inbox = NewKeyValueStore(collection: "VernamInbox")
    /// Every Vernam message ever stored here, by author ACI and timestamp (STATUS gap 3). Kept
    /// when the message is deleted and when its pad is retired or shredded, so a later quote of
    /// it is still found and stubbed. Never removed (a few dozen bytes per message).
    static let messageIds = NewKeyValueStore(collection: "VernamMessageIds")

    static func messageIdKey(authorAci: String, timestamp: UInt64) -> String? {
        guard !authorAci.isEmpty, timestamp > 0 else { return nil }
        return "\(authorAci.lowercased())|\(timestamp)"
    }

    /// Records a message that hides its body (any label but `signalOnly`).
    static func rememberVernamMessage(authorAci: String?, timestamp: UInt64, tx: DBWriteTransaction) {
        guard let authorAci, let key = messageIdKey(authorAci: authorAci, timestamp: timestamp) else { return }
        messageIds.writeValue(true, forKey: key, tx: tx)
    }

    static func isVernamMessage(authorAci: String, timestamp: UInt64, tx: DBReadTransaction) -> Bool {
        guard let key = messageIdKey(authorAci: authorAci, timestamp: timestamp) else { return false }
        return messageIds.fetchValue(Bool.self, forKey: key, tx: tx) == true
    }

    public static func label(messageId: String, tx: DBReadTransaction) -> VernamMessageLabel? {
        guard !messageId.isEmpty else { return nil }
        return try? labels.fetchJSONAsValue(VernamMessageLabel.self, forKey: messageId, tx: tx)
    }

    /// The label's file keeps no name and no type (`VernamFileInfo.forLabel`): those stay in
    /// `VernamTextStore`.
    public static func setLabel(_ label: VernamMessageLabel?, messageId: String, tx: DBWriteTransaction) {
        var stored = label
        stored?.file = label?.file?.forLabel
        labels.writeValueAsJSON(stored, forKey: messageId, tx: tx)
    }

    static func removeLabel(messageId: String, tx: DBWriteTransaction) {
        guard !messageId.isEmpty else { return }
        labels.removeValue(forKey: messageId, tx: tx)
    }

    static func addInboxItem(_ item: VernamInboxItem, tx: DBWriteTransaction) {
        inbox.writeValueAsJSON(item, forKey: UUID().uuidString, tx: tx)
    }

    static func inboxItems(tx: DBReadTransaction) -> [(key: String, item: VernamInboxItem)] {
        inbox.fetchKeys(tx: tx).compactMap { key in
            guard let item = try? inbox.fetchJSONAsValue(VernamInboxItem.self, forKey: key, tx: tx) else {
                return nil
            }
            return (key, item)
        }
    }

    static func removeInboxItem(key: String, tx: DBWriteTransaction) {
        inbox.removeValue(forKey: key, tx: tx)
    }
}
