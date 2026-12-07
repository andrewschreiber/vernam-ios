//
// Copyright 2026 Vernam contributors
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
import SwiftProtobuf
import VernamFfi

/// What the send hook decided for one outgoing message in a chat with an active pad.
public enum VernamSendDecision: Equatable, Sendable {
    /// The text is sealed in `envelope` (made once, here).
    case padProtected(envelope: Data)
    /// Sent through Signal only, labelled (v0: messages with attachments).
    case signalOnly(reason: String)
    /// Never sent; the message shows the reason and fails.
    case failed(reason: String)

    public var label: VernamMessageLabel {
        switch self {
        case .padProtected(let envelope): return VernamMessageLabel(state: .padProtected, envelope: envelope)
        case .signalOnly(let reason): return VernamMessageLabel(state: .signalOnly, reason: reason)
        case .failed(let reason): return VernamMessageLabel(state: .failed, reason: reason)
        }
    }

    /// A link preview would carry plaintext metadata next to the envelope.
    public var dropsLinkPreview: Bool {
        if case .signalOnly = self { return false }
        return true
    }
}

/// Thrown by the send path instead of sending plaintext in a pad chat. A plain error, not an
/// assertion: a user can tap "resend" on a failed Vernam message.
public struct VernamSendRefused: Error, CustomStringConvertible, IsRetryableProvider {
    public let reason: String
    public var description: String { "Vernam: not sent: \(reason)" }
    /// A retry gives the same answer; the message fails at once.
    public var isRetryableProvider: Bool { false }
}

/// The send side of the SPEC-v0 3 carrier (docs/integration/ios.md 5.2).
///
/// - `prepareSend` (hook S1, `ThreadUtil.enqueueMessage`): encrypts once, before the message is
///   stored. `record` stores the label (and the envelope) in the insert transaction.
/// - `checkSendable` (`TSOutgoingMessage._buildPlaintextData`): refuses a failed Vernam message
///   and any body message in a pad chat that did not come through S1 (forward, notification
///   reply, share extension): those fail closed instead of going out as plaintext.
/// - `finalize` (`-[TSOutgoingMessage buildDataMessage:transaction:]`): stub body, no body
///   ranges, previews or contacts, quote text replaced by the stub, then field 22094. It runs
///   for every send, retry and sent transcript, and always reuses the stored envelope.
public enum VernamOutgoing {
    /// v0 keeps a Vernam text within Signal's inline body (2 KiB of UTF-8). Longer text would go
    /// through the oversize-text attachment, which would upload the plaintext as a Signal
    /// attachment.
    public static let maxTextBytes = 2 * 1024

    /// Blocking (FFI, file I/O): call it off the main thread. Nil when the chat has no pad.
    public static func prepareSend(text: String?, thread: TSThread, hasAttachments: Bool) -> VernamSendDecision? {
        guard let peerAci = peerAci(of: thread) else { return nil }
        let link: VernamPadLink
        do {
            guard let found = try VernamPadRegistry.link(forPeerAci: peerAci) else { return nil }
            link = found
        } catch {
            return .failed(reason: "pad list unreadable")
        }
        if hasAttachments {
            return .signalOnly(reason: "attachments are not pad-protected yet")
        }
        guard let text, !text.isEmpty else { return nil }
        guard text.utf8.count <= maxTextBytes else {
            return .failed(reason: "text over 2 KiB")
        }
        do {
            let pad = try VernamPads.open(link)
            return .padProtected(envelope: try pad.encryptText(text: text))
        } catch let error as PadError {
            Logger.warn("Vernam: encrypt failed: \(error)")
            switch error {
            case .Closed, .Internal: VernamPads.evict(padDirectory: link.padDirectory)
            default: break
            }
            return .failed(reason: VernamPads.sendReason(for: error))
        } catch {
            Logger.warn("Vernam: encrypt failed: \(error)")
            return .failed(reason: "pad unavailable")
        }
    }

    public static func record(_ decision: VernamSendDecision, for prepared: PreparedOutgoingMessage, tx: DBWriteTransaction) {
        // A 1:1 message with a body or attachments is always returned here. If not, no label is
        // stored and `checkSendable` refuses the message: it fails closed.
        guard let message = prepared.messageForIntentDonation(tx: tx) else {
            owsFailDebug("Vernam: no stored message for the decision")
            return
        }
        VernamMessageStore.setLabel(decision.label, messageId: message.uniqueId, tx: tx)
    }

    static func checkSendable(_ message: TSOutgoingMessage, thread: TSThread, tx: DBWriteTransaction) throws {
        // An edit is built from the stored message and skips `finalize` (quote stub, preview
        // drop). `EditManagerImpl.validateCanSendEdit` refuses these first; this is the guard.
        if let edit = message as? OutgoingEditMessage {
            if VernamPlaintextGuard.refusesEdit(target: edit.editedMessage, thread: thread, tx: tx) {
                throw VernamSendRefused(reason: "no edits in a pad chat or of a Vernam message")
            }
            return
        }
        if let label = VernamMessageStore.label(messageId: message.uniqueId, tx: tx) {
            switch label.state {
            case .failed where label.isRetryableFailure:
                try resealForResend(message, thread: thread, tx: tx)
                return
            case .failed:
                throw VernamSendRefused(reason: label.reason ?? "pad failed")
            case .padProtected where label.envelope == nil:
                throw VernamSendRefused(reason: "no envelope")
            case .padProtected, .signalOnly, .pending:
                return
            }
        }
        guard message.body?.isEmpty == false, let peerAci = peerAci(of: thread) else { return }
        let hasPad = chatHasPad(peerAci: peerAci)
        if hasPad {
            throw VernamSendRefused(reason: "pad chat: text must be sent from the chat screen")
        }
    }

    /// Resend of a text that failed on a temporary pad error: seal it now, in the send's own
    /// write transaction, so `finalize` (same transaction) sends the new envelope. The chat
    /// must still have a pad: with no pad the text is refused, never sent as plaintext.
    private static func resealForResend(_ message: TSOutgoingMessage, thread: TSThread, tx: DBWriteTransaction) throws {
        // A temporary failure happens only after the attachment check (no attachments), so
        // `hasAttachments: false` is the original answer.
        let label = prepareSend(text: message.body, thread: thread, hasAttachments: false)?.label
            ?? VernamMessageLabel(state: .failed, reason: "pad gone, text not sent")
        VernamMessageStore.setLabel(label, messageId: message.uniqueId, tx: tx)
        guard label.state == .padProtected else {
            throw VernamSendRefused(reason: label.reason ?? "pad failed")
        }
    }

    static func finalize(
        _ dataMessage: SSKProtoDataMessage,
        message: TSOutgoingMessage,
        thread: TSThread,
        tx: DBReadTransaction,
    ) -> SSKProtoDataMessage? {
        let label = VernamMessageStore.label(messageId: message.uniqueId, tx: tx)
        switch label?.state {
        case .padProtected:
            guard let envelope = label?.envelope else { return nil }
            do {
                return try wrap(dataMessage, envelope: envelope)
            } catch {
                Logger.error("Vernam: could not wrap the envelope: \(error)")
                return nil
            }
        case .failed:
            return nil
        case .signalOnly, .pending, nil:
            guard dataMessage.quote != nil else { return dataMessage }
            // A quote of a Vernam message (also after the pad is retired or shredded), or any
            // quote in a chat with a pad: never send the quoted plaintext.
            let needsStub = VernamPlaintextGuard.quoteNeedsStub(
                message.quotedMessage,
                threadUniqueId: thread.uniqueId,
                padChatThread: thread,
                tx: tx,
            )
            guard needsStub else { return dataMessage }
            let builder = dataMessage.asBuilder()
            stubQuote(in: builder, dataMessage: dataMessage)
            return try? builder.build()
        }
    }

    /// Stub body and field 22094 (docs/carrier-decision.md 3). SwiftProtobuf cannot add an
    /// unknown field from outside its module, so: serialize, append, parse again.
    static func wrap(_ dataMessage: SSKProtoDataMessage, envelope: Data) throws -> SSKProtoDataMessage {
        guard case .absent = VernamCarrierWire.lookup(unknownFields: dataMessage.unknownFields?.data) else {
            throw VernamSendRefused(reason: "data message already carries field 22094")
        }
        let builder = dataMessage.asBuilder()
        builder.setBody(VernamCarrierWire.stubBody)
        builder.setBodyRanges([])
        builder.setPreview([])
        builder.setContact([])
        builder.setAttachments([])
        stubQuote(in: builder, dataMessage: dataMessage)
        let plain = try builder.buildSerializedData()
        return try SSKProtoDataMessage(serializedData: VernamCarrierWire.appendField(envelope, to: plain))
    }

    private static func stubQuote(in builder: SSKProtoDataMessageBuilder, dataMessage: SSKProtoDataMessage) {
        guard let quote = dataMessage.quote else { return }
        let quoteBuilder = quote.asBuilder()
        quoteBuilder.setText(VernamCarrierWire.stubBody)
        quoteBuilder.setBodyRanges([])
        if let stubbed = try? quoteBuilder.build() {
            builder.setQuote(stubbed)
        }
    }

    /// True for a message the pad layer owns (not editable in v0).
    public static func isVernamMessage(_ message: TSMessage, tx: DBReadTransaction) -> Bool {
        guard let label = VernamMessageStore.label(messageId: message.uniqueId, tx: tx) else { return false }
        return label.state != .signalOnly
    }

    /// True when the chat has a pad, and also when the link list cannot be read (fail closed).
    static func chatHasPad(peerAci: String) -> Bool {
        do {
            return try VernamPadRegistry.link(forPeerAci: peerAci) != nil
        } catch {
            return true
        }
    }

    static func peerAci(of thread: TSThread) -> String? {
        guard let contactThread = thread as? TSContactThread, !contactThread.isNoteToSelf else { return nil }
        return contactThread.contactAddress.aci?.serviceIdString
    }
}

extension TSOutgoingMessage {
    /// Called from `-[TSOutgoingMessage buildDataMessage:transaction:]` (a `// VERNAM:` hook).
    @objc
    func vernam_finalizeDataMessage(
        _ dataMessage: SSKProtoDataMessage,
        thread: TSThread,
        transaction tx: DBReadTransaction,
    ) -> SSKProtoDataMessage? {
        VernamOutgoing.finalize(dataMessage, message: self, thread: thread, tx: tx)
    }
}
