//
// Copyright 2026 Vernam contributors
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation

/// Where the plaintext of a pad-protected message must not go.
///
/// Since STATUS gap 2 the body in Signal's database is the stub and the text is in
/// `VernamTextStore`. These checks stay as a second line for the hooks that must show or send
/// the stub (and for a quote, whose text the sender's client may have copied):
///
/// - BackupArchive (Secure Backups, link-and-sync to a new Desktop): body and quote text.
/// - Notifications that preview a message (a reaction to it), also on a locked phone (R4).
/// - Quotes of a Vernam message in a later Signal-only send, also after the pad is retired.
/// - Edits, which skip `buildDataMessage` (and so `VernamOutgoing.finalize`).
public enum VernamPlaintextGuard {
    /// True when `message` belongs to the pad layer: its body must never leave as plaintext.
    /// A `signalOnly` message went through Signal already, so its body is not hidden.
    public static func hidesBody(_ message: TSMessage, tx: DBReadTransaction) -> Bool {
        guard let label = VernamMessageStore.label(messageId: message.uniqueId, tx: tx) else { return false }
        return label.state != .signalOnly
    }

    /// True when the quote's text must be the stub: the quoted message is a Vernam message (found
    /// by its timestamp and author in the same chat), whatever the pad state is now. With
    /// `padChatThread`, also for every quote in that chat while it has a pad (fail closed).
    ///
    /// A deleted target is still found: `VernamMessageStore` keeps the author and timestamp of
    /// every Vernam message (STATUS gap 3).
    public static func quoteNeedsStub(
        _ quoted: TSQuotedMessage?,
        threadUniqueId: String,
        padChatThread: TSThread?,
        tx: DBReadTransaction,
    ) -> Bool {
        guard let quoted else { return false }
        if
            let padChatThread,
            let peerAci = VernamOutgoing.peerAci(of: padChatThread),
            VernamOutgoing.chatHasPad(peerAci: peerAci)
        {
            return true
        }
        guard let timestamp = quoted.timestampValue?.uint64Value, timestamp > 0 else { return false }
        if
            let authorAci = quoted.authorAddress.aci?.serviceIdString,
            VernamMessageStore.isVernamMessage(authorAci: authorAci, timestamp: timestamp, tx: tx)
        {
            return true
        }
        guard
            SDS.fitsInInt64(timestamp),
            !threadUniqueId.isEmpty,
            quoted.authorAddress.isValid,
            let target = InteractionFinder.findMessage(
                withTimestamp: timestamp,
                threadId: threadUniqueId,
                author: quoted.authorAddress,
                transaction: tx,
            )
        else {
            return false
        }
        return hidesBody(target, tx: tx)
    }

    /// True when an edit of `target` must not be sent. v0 has no Vernam edits, and an edit is
    /// built from the stored message (`OutgoingEditMessage.contentBuilder`), so the quote stub
    /// and the link-preview drop of the normal send never run. Refused: any labelled message
    /// (also `signalOnly`), any edit in a chat with a pad, and any message that quotes a Vernam
    /// message.
    public static func refusesEdit(target: TSMessage, thread: TSThread, tx: DBReadTransaction) -> Bool {
        if VernamMessageStore.label(messageId: target.uniqueId, tx: tx) != nil {
            return true
        }
        if threadHasPad(thread) {
            return true
        }
        return quoteNeedsStub(target.quotedMessage, threadUniqueId: thread.uniqueId, padChatThread: nil, tx: tx)
    }

    /// True when the 1:1 chat has a pad now, and also when the pad list cannot be read (fail
    /// closed). Reads `Vernam/links.json`.
    public static func threadHasPad(_ thread: TSThread) -> Bool {
        guard let peerAci = VernamOutgoing.peerAci(of: thread) else { return false }
        return VernamOutgoing.chatHasPad(peerAci: peerAci)
    }
}
