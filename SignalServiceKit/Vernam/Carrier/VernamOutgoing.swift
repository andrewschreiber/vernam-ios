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
    /// A file, or a text over the 16 KiB bucket, sealed in a `B_*` envelope at `carrierFile`
    /// (made once, here). The message's only attachment becomes that file (SPEC-v0 2.9).
    case padFile(carrierFile: URL, file: VernamFileInfo)
    /// Sent through Signal only, labelled (attachments the user chose "Signal only" for).
    case signalOnly(reason: String)
    /// Never sent; the message shows the reason and fails. `file` for a file that was not sealed.
    case failed(reason: String, file: VernamFileInfo? = nil)

    public var label: VernamMessageLabel {
        switch self {
        case .padProtected(let envelope): return VernamMessageLabel(state: .padProtected, envelope: envelope)
        case .padFile(_, let file): return VernamMessageLabel(state: .padProtected, file: file)
        case .signalOnly(let reason): return VernamMessageLabel(state: .signalOnly, reason: reason)
        case .failed(let reason, let file): return VernamMessageLabel(state: .failed, reason: reason, file: file)
        }
    }

    /// The `B_*` envelope file to send as the carrier attachment.
    public var carrierFile: URL? {
        if case .padFile(let url, _) = self { return url }
        return nil
    }

    /// The message's attachments: the carrier alone for a pad file, none for a file that failed
    /// (it is never sent), else the caller's own.
    public func attachments<T>(_ original: [T], carrier: (URL) -> T) -> [T] {
        switch self {
        case .padFile(let url, _): return [carrier(url)]
        case .failed(_, let file?) where !file.isText: return []
        case .failed, .padProtected, .signalOnly: return original
        }
    }

    /// The local body. A file that failed gets a placeholder line, so the failed message is
    /// stored and shows its reason (a message with no body and no attachment is dropped). The
    /// line never names the file: the body is indexed for search and copied by transfers. A
    /// text that belongs to the pad layer is the stub: the text itself goes to `VernamTextStore`
    /// (`VernamOutgoing.record`), never into Signal's message table (STATUS gap 2).
    public func localBody(_ body: MessageBody?) -> MessageBody? {
        if case .failed(_, let file?) = self, !file.isText {
            return MessageBody(text: "📎 file", ranges: .empty)
        }
        guard let body, !body.text.isEmpty, keepsText else { return body }
        return MessageBody(text: VernamCarrierWire.stubBody, ranges: .empty)
    }

    /// True when the typed text is pad text: sealed, or failed and kept for a resend.
    var keepsText: Bool {
        switch self {
        case .padProtected: return true
        case .padFile(_, let file): return file.isText
        case .failed(_, let file): return file?.isText ?? true
        case .signalOnly: return false
        }
    }

    /// Every text in a pad chat (sent or failed) stays inline: no oversize-text attachment, which
    /// Signal would upload as plaintext under Signal-only protection. Nil: Signal's own path.
    public func inlineBody(_ body: MessageBody) -> ValidatedMessageBody? {
        if case .signalOnly = self { return nil }
        let text = body.text.trimToUtf8ByteCount(VernamOutgoing.maxTextBytes)
        return VernamInlineMessageBody(inlinedBody: MessageBody(text: text, ranges: .empty))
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
    /// The longest Vernam text (Signal's own long-text send cap, 64 KiB of UTF-8). Up to the
    /// 16 KiB text bucket (16380 bytes of UTF-8; vernam-otp no longer compresses) it rides inline
    /// in field 22094; above that `encryptText` throws `MessageTooLarge` and it is sealed as a
    /// `B_*` file (`VernamFiles.sealLongText`).
    public static let maxTextBytes = OWSMediaUtils.kMaxOversizeTextMessageSendSizeBytes

    /// Blocking (FFI, file I/O): call it off the main thread. Nil when the chat has no pad and
    /// no `padFile` was asked for. A `padFile` always gets a pad decision (never Signal only).
    public static func prepareSend(
        text: String?,
        thread: TSThread,
        hasAttachments: Bool,
        padFile: VernamPadFileRequest? = nil,
    ) -> VernamSendDecision? {
        let padFileInfo = padFile.map {
            VernamFileInfo(contentType: $0.contentType, fileName: $0.fileName, byteCount: 0, localName: nil)
        }
        guard let peerAci = peerAci(of: thread) else {
            return padFileInfo.map { .failed(reason: "pads are for 1:1 chats", file: $0) }
        }
        let link: VernamPadLink
        do {
            guard let found = try VernamPadRegistry.link(forPeerAci: peerAci) else {
                return padFileInfo.map { .failed(reason: "pad gone, file not sent", file: $0) }
            }
            link = found
        } catch {
            return .failed(reason: "pad list unreadable", file: padFileInfo)
        }
        // A copy that burned sending (SPEC-v0 2.8) says why, not "pad used up".
        if padFile != nil, VernamPads.sendingStopped(link) {
            return .failed(reason: VernamPads.stoppedSendingReason, file: padFileInfo)
        }
        if let padFile {
            do {
                return VernamFiles.seal(padFile, pad: try VernamPads.open(link))
            } catch {
                Logger.warn("Vernam: pad not opened for a file: \(error)")
                if let padError = error as? PadError, case .Closed = padError { VernamPads.evict(padDirectory: link.padDirectory) }
                return .failed(reason: VernamFiles.fileReason(error), file: padFileInfo)
            }
        }
        if hasAttachments {
            return .signalOnly(reason: "files chosen as Signal only")
        }
        guard let text, !text.isEmpty else { return nil }
        guard text.utf8.count <= maxTextBytes else {
            return .failed(reason: "text over 64 KiB")
        }
        if VernamPads.sendingStopped(link) {
            return .failed(reason: VernamPads.stoppedSendingReason)
        }
        do {
            let pad = try VernamPads.open(link)
            do {
                return .padProtected(envelope: try pad.encryptText(text: text))
            } catch PadError.MessageTooLarge {
                // Over the 16 KiB text bucket (16380 bytes, no compression): the B_* file path.
                return VernamFiles.sealLongText(text, pad: pad)
            }
        } catch let error as PadError {
            Logger.warn("Vernam: encrypt failed: \(error)")
            switch error {
            case .Closed, .Internal: VernamPads.evict(padDirectory: link.padDirectory)
            case .PadExhausted where VernamPads.sendingStopped(link):
                return .failed(reason: VernamPads.stoppedSendingReason)
            default: break
            }
            return .failed(reason: VernamPads.sendReason(for: error))
        } catch {
            Logger.warn("Vernam: encrypt failed: \(error)")
            return .failed(reason: "pad unavailable")
        }
    }

    /// Stores the label, the typed text (`VernamTextStore`, keyed by the message id) and the
    /// message id (`VernamMessageStore.messageIds`) in the insert transaction. `text` is the
    /// typed text before `localBody` replaced it with the stub.
    public static func record(
        _ decision: VernamSendDecision,
        text: String?,
        for prepared: PreparedOutgoingMessage,
        tx: DBWriteTransaction,
    ) {
        // A 1:1 message with a body or attachments is always returned here. If not, no label is
        // stored and `checkSendable` refuses the message: it fails closed.
        guard let message = prepared.messageForIntentDonation(tx: tx) else {
            owsFailDebug("Vernam: no stored message for the decision")
            return
        }
        var label = decision.label
        if case .padFile(_, let file) = decision, !file.isText {
            // The file's name and type stay here, not in the label. Without this copy the card
            // shows "Pad file"; the file itself still goes out.
            VernamTextStore.put(VernamKeptMessage(text: nil, file: file), messageId: message.uniqueId)
        }
        if decision.keepsText, let text, !text.isEmpty {
            if !VernamTextStore.put(VernamKeptMessage(text: text), messageId: message.uniqueId) {
                // A sealed text still goes out (the peer gets it); only this phone's copy is
                // missing. A failed text cannot be resent without its copy.
                if label.state == .failed { label = VernamMessageLabel(state: .failed, reason: "text not kept, not sent") }
            }
        }
        VernamMessageStore.setLabel(label, messageId: message.uniqueId, tx: tx)
        if label.state != .signalOnly {
            let localAci = DependenciesBridge.shared.tsAccountManager.localIdentifiers(tx: tx)?.aci.serviceIdString
            VernamMessageStore.rememberVernamMessage(authorAci: localAci, timestamp: message.timestamp, tx: tx)
        }
        if label.state == .padProtected, let peerAci = peerAci(of: message.thread(tx: tx)) {
            tx.addSyncCompletion { VernamControls.schedule(peerAci: peerAci) }
        }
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
            case .padProtected where label.envelope == nil && label.file == nil:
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
        guard let text = VernamTextStore.text(messageId: message.uniqueId) else {
            VernamMessageStore.setLabel(VernamMessageLabel(state: .failed, reason: "text not kept, not sent"), messageId: message.uniqueId, tx: tx)
            throw VernamSendRefused(reason: "text not kept")
        }
        let decision = prepareSend(text: text, thread: thread, hasAttachments: false)
        var label = decision?.label ?? VernamMessageLabel(state: .failed, reason: "pad gone, text not sent")
        if let carrier = decision?.carrierFile {
            // A text over the 16 KiB bucket needs a carrier attachment, which a stored message
            // cannot gain at send time. The pad range just reserved is lost, never reused.
            try? FileManager.default.removeItem(at: carrier)
            label = VernamMessageLabel(state: .failed, reason: "long text: send it again from the chat")
        }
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
            do {
                if let envelope = label?.envelope {
                    return try wrap(dataMessage, envelope: envelope)
                }
                guard label?.file != nil else { return nil }
                return try wrapCarrierAttachment(dataMessage)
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

    /// A `B_*` message: stub body and exactly one carrier attachment pointer with only the
    /// fields needed to fetch it, plus `uploadTimestamp`, which every Signal upload sets
    /// (docs/carrier-decision.md 3, amended 2026-12-06: no blurHash, size hints, caption, flags,
    /// incrementalMac or client id). No field 22094. Anything else fails closed.
    static func wrapCarrierAttachment(_ dataMessage: SSKProtoDataMessage) throws -> SSKProtoDataMessage {
        guard case .absent = VernamCarrierWire.lookup(unknownFields: dataMessage.unknownFields?.data) else {
            throw VernamSendRefused(reason: "data message already carries field 22094")
        }
        guard
            dataMessage.attachments.count == 1,
            let pointer = dataMessage.attachments.first,
            pointer.contentType == VernamCarrierWire.attachmentContentType
        else {
            throw VernamSendRefused(reason: "a pad file needs exactly one carrier attachment")
        }
        let carrier = SSKProtoAttachmentPointer.builder()
        if pointer.hasCdnID { carrier.setCdnID(pointer.cdnID) }
        if let cdnKey = pointer.cdnKey { carrier.setCdnKey(cdnKey) }
        if pointer.hasCdnNumber { carrier.setCdnNumber(pointer.cdnNumber) }
        if let key = pointer.key { carrier.setKey(key) }
        if let digest = pointer.digest { carrier.setDigest(digest) }
        if pointer.hasSize { carrier.setSize(pointer.size) }
        if pointer.hasUploadTimestamp { carrier.setUploadTimestamp(pointer.uploadTimestamp) }
        carrier.setContentType(VernamCarrierWire.attachmentContentType)
        carrier.setFileName(VernamCarrierWire.attachmentFileName)
        let builder = dataMessage.asBuilder()
        builder.setBody(VernamCarrierWire.stubBody)
        builder.setBodyRanges([])
        builder.setPreview([])
        builder.setContact([])
        builder.setAttachments([carrier.buildInfallibly()])
        stubQuote(in: builder, dataMessage: dataMessage)
        return try builder.build()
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

    static func peerAci(of thread: TSThread?) -> String? {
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
