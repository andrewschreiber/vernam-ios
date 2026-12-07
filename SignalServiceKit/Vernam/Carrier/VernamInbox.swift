//
// Copyright 2026 Vernam contributors
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
public import LibSignalClient
import SwiftProtobuf
import VernamFfi

/// The receive side of the SPEC-v0 3 carrier (docs/integration/ios.md 5.4).
///
/// `MessageReceiver` stores every envelope; nothing is decrypted there. A text envelope gets a
/// stub message ("🔒 Vernam message", label `pending`); a control envelope gets no message at
/// all. The main app opens them later in `processPending()`, on its own queue, and replaces the
/// stub body or labels the failure.
///
/// **NSE:** the NSE runs the same receive code and only stores the envelope with its stub row:
/// no FFI call, no pad file, no Keychain read. So the NSE's memory budget is not touched, and a
/// locked phone (pad keys are `WhenUnlockedThisDeviceOnly`) loses nothing. The notification
/// shows the stub, never plaintext (R4).
public enum VernamInbox {
    public enum Carrier: Equatable {
        case none
        /// True for a carrier attachment: it downloads at `.userInitiated` priority, past the
    /// auto-download setting (R1), so the envelope always arrives.
    public var isFile: Bool { self == .file }

    /// A text envelope: store a stub message.
        case text(Data)
        /// A control envelope: no message.
        case control(Data)
        /// One carrier attachment (`B_*`, SPEC-v0 2.9): a pad-protected file or a long text. The
        /// envelope is the attachment; the main app opens it after the download.
        case file
        /// Field 22094 present but unusable (twice, wrong wire type): a stub with the reason.
        case invalid(String)

        public var isVernam: Bool { self != .none }
    }

    public static func carrier(in dataMessage: SSKProtoDataMessage) -> Carrier {
        switch VernamCarrierWire.lookup(unknownFields: dataMessage.unknownFields?.data) {
        case .absent:
            // A carrier attachment is recognized by its content type alone (carrier decision 3).
            let carriers = dataMessage.attachments.filter { $0.contentType == VernamCarrierWire.attachmentContentType }
            if carriers.isEmpty { return .none }
            return dataMessage.attachments.count == 1 ? .file : .invalid("carrier attachment with other attachments")
        case .invalid(let reason):
            return .invalid(reason)
        case .envelope(let envelope):
            return VernamCarrierWire.isControlEnvelope(envelope) ? .control(envelope) : .text(envelope)
        }
    }

    /// A control envelope: kept for the main app; the caller stores no message.
    public static func storeControl(_ envelope: Data, sender: Aci, tx: DBWriteTransaction) {
        VernamMessageStore.addInboxItem(
            VernamInboxItem(messageId: nil, senderAci: sender.serviceIdString, envelope: envelope, received: Date()),
            tx: tx,
        )
        scheduleAfterCommit(tx: tx)
    }

    /// Called once the stub message is inserted (same transaction).
    public static func didInsert(message: TSIncomingMessage, thread: TSThread, sender: Aci, carrier: Carrier, tx: DBWriteTransaction) {
        switch carrier {
        case .none, .control:
            return
        case .invalid(let reason):
            Logger.warn("Vernam: invalid carrier field: \(reason)")
            VernamMessageStore.setLabel(VernamMessageLabel(state: .failed, reason: "malformed envelope"), messageId: message.uniqueId, tx: tx)
        case .text, .file:
            guard thread is TSContactThread else {
                VernamMessageStore.setLabel(VernamMessageLabel(state: .failed, reason: "not supported in groups"), messageId: message.uniqueId, tx: tx)
                return
            }
            let envelope: Data
            if case .text(let textEnvelope) = carrier { envelope = textEnvelope } else { envelope = Data() }
            VernamMessageStore.setLabel(VernamMessageLabel(state: .pending), messageId: message.uniqueId, tx: tx)
            VernamMessageStore.addInboxItem(
                VernamInboxItem(
                    messageId: message.uniqueId,
                    senderAci: sender.serviceIdString,
                    envelope: envelope,
                    isFile: carrier.isFile ? true : nil,
                    received: Date(),
                ),
                tx: tx,
            )
            scheduleAfterCommit(tx: tx)
        }
    }

    private static func scheduleAfterCommit(tx: DBWriteTransaction) {
        guard CurrentAppContext().isMainApp else { return }
        tx.addSyncCompletion { scheduleProcessing() }
    }

    // MARK: - Main app

    private static let queue = DispatchQueue(label: "im.vernam.inbox", qos: .utility)

    /// Opens waiting envelopes and sends due launch ACKs. Main app only; safe to call often.
    public static func scheduleProcessing() {
        guard CurrentAppContext().isMainApp else { return }
        queue.async { processPending() }
    }

    enum Outcome {
        /// Leave the envelope for the next run (Keychain locked, file busy).
        case wait
        /// `file` for a long text that came as a `B_*` file.
        case text(String, file: VernamFileInfo?)
        /// A pad-protected file, opened into `Vernam/files/`.
        case file(VernamFileInfo)
        case control(rollbackDetected: Bool, pad: VernamPad, link: VernamPadLink)
        case failed(String)
    }

    private static func processPending() {
        // `decrypt` commits the pad consumption (the chunk is punctured) before it returns, and
        // the plaintext reaches the database only in the `db.write` after it. A suspension in
        // between, and a kill after it, would lose the text for good (the next run gets
        // `Replay`). The background task keeps the app running until every write is done; the
        // decrypt and its write stay back to back. The same holds for drained controls.
        let backgroundTask = OWSBackgroundTask(label: "VernamInbox.processPending")
        defer { backgroundTask.end() }
        let db = SSKEnvironment.shared.databaseStorageRef
        let items = db.read { VernamMessageStore.inboxItems(tx: $0) }
        for (key, item) in items {
            let outcome = open(item)
            switch outcome {
            case .wait:
                continue
            case .text(let text, let file):
                db.write { tx in
                    finish(key: key, item: item, label: VernamMessageLabel(state: .padProtected, file: file), body: text, tx: tx)
                }
            case .file(let file):
                db.write { tx in
                    finish(key: key, item: item, label: VernamMessageLabel(state: .padProtected, file: file), body: nil, tx: tx)
                }
            case .failed(let reason):
                Logger.warn("Vernam: envelope not opened: \(reason)")
                db.write { tx in
                    finish(key: key, item: item, label: VernamMessageLabel(state: .failed, reason: reason), body: nil, tx: tx)
                }
            case .control(let rollbackDetected, let pad, let link):
                let controls = rollbackDetected ? ((try? pad.takePendingControls()) ?? []) : []
                db.write { tx in
                    VernamMessageStore.removeInboxItem(key: key, tx: tx)
                    VernamControlMessage.send(controls, toPeerAci: link.peerAci, tx: tx)
                }
            }
        }
        sendLaunchAcks()
        VernamFiles.sweepOrphansOncePerLaunch()
    }

    private static func finish(key: String, item: VernamInboxItem, label: VernamMessageLabel, body: String?, tx: DBWriteTransaction) {
        VernamMessageStore.removeInboxItem(key: key, tx: tx)
        guard let messageId = item.messageId else { return }
        VernamMessageStore.setLabel(label, messageId: messageId, tx: tx)
        guard let message = TSInteraction.anyFetch(uniqueId: messageId, transaction: tx) as? TSIncomingMessage else {
            // The stub was deleted before the envelope was opened.
            return
        }
        if let body {
            message.vernamUpdate(body: body, transaction: tx)
        } else {
            // Re-render the footer label.
            SSKEnvironment.shared.databaseStorageRef.touch(interaction: message, shouldReindex: false, tx: tx)
        }
    }

    static func open(_ item: VernamInboxItem) -> Outcome {
        if item.isFile == true {
            return openFile(item)
        }
        guard let tag = envelopePadTag(envelope: item.envelope) else {
            return .failed("malformed envelope")
        }
        let link: VernamPadLink
        do {
            guard let found = try VernamPadRegistry.link(forPadTag: tag) else {
                return .failed("no pad on this device")
            }
            link = found
        } catch {
            return .wait
        }
        guard link.peerAci == item.senderAci else {
            return .failed("pad belongs to another chat")
        }
        do {
            let pad = try VernamPads.open(link)
            switch try pad.decrypt(envelope: item.envelope) {
            case .text(let text):
                return item.messageId == nil ? .failed("text in a control slot") : .text(text, file: nil)
            case .control(_, let rollbackDetected):
                return .control(rollbackDetected: rollbackDetected, pad: pad, link: link)
            case .attachment:
                return .failed("file envelope in a text message")
            }
        } catch let error as PadError {
            if VernamPads.isTemporary(error) {
                if case .Closed = error { VernamPads.evict(padDirectory: link.padDirectory) }
                if case .Internal = error { VernamPads.evict(padDirectory: link.padDirectory) }
                return .wait
            }
            return .failed(VernamPads.receiveReason(for: error))
        } catch {
            return .wait
        }
    }

    /// A carrier attachment (main app only, never the NSE): waits until Signal downloaded it,
    /// then opens a plaintext copy of the attachment (the envelope) with the pad. The opened file
    /// goes to `Vernam/files/`; Signal's store keeps only the envelope, which the punctured pad
    /// can no longer open.
    private static func openFile(_ item: VernamInboxItem) -> Outcome {
        guard let messageId = item.messageId else { return .failed("file in a control slot") }
        let db = SSKEnvironment.shared.databaseStorageRef
        enum Found { case gone, waiting, stream(AttachmentStream) }
        let found: Found = db.read { tx in
            guard
                let message = TSInteraction.anyFetch(uniqueId: messageId, transaction: tx) as? TSMessage,
                let rowId = message.sqliteRowId
            else {
                return .gone
            }
            let attachments = DependenciesBridge.shared.attachmentStore.fetchReferencedAttachments(
                for: .messageBodyAttachment(messageRowId: rowId),
                tx: tx,
            )
            guard let carrier = attachments.first(where: { $0.attachment.mimeType == VernamCarrierWire.attachmentContentType }) else {
                return .gone
            }
            return carrier.attachment.asStream().map { .stream($0) } ?? .waiting
        }
        let stream: AttachmentStream
        switch found {
        case .gone: return .failed("file message gone")
        case .waiting: return .wait
        case .stream(let found): stream = found
        }
        let envelopeFile: URL
        do {
            envelopeFile = try stream.makeDecryptedCopy(filename: nil)
        } catch {
            Logger.warn("Vernam: carrier attachment not readable: \(error)")
            return .wait
        }
        defer { try? FileManager.default.removeItem(at: envelopeFile) }
        guard let header = try? VernamFiles.envelopeHeader(envelopeFile), let tag = envelopePadTag(envelope: header) else {
            return .failed("malformed envelope")
        }
        let link: VernamPadLink
        do {
            guard let found = try VernamPadRegistry.link(forPadTag: tag) else {
                return .failed("no pad on this device")
            }
            link = found
        } catch {
            return .wait
        }
        guard link.peerAci == item.senderAci else {
            return .failed("pad belongs to another chat")
        }
        do {
            switch try VernamFiles.open(envelopeFile: envelopeFile, pad: try VernamPads.open(link)) {
            case .text(let text, let file): return .text(text, file: file)
            case .file(let file): return .file(file)
            }
        } catch let error as PadError {
            if VernamPads.isTemporary(error) {
                if case .Closed = error { VernamPads.evict(padDirectory: link.padDirectory) }
                if case .Internal = error { VernamPads.evict(padDirectory: link.padDirectory) }
                return .wait
            }
            return .failed(VernamPads.receiveReason(for: error))
        } catch {
            Logger.warn("Vernam: carrier not opened: \(error)")
            return .wait
        }
    }

    /// One `ACK` per peer region for each pad due since launch (`VernamLaunch`), plus queued
    /// controls. Only for linked pads and only when registered (else they stay due).
    private static func sendLaunchAcks() {
        let due = VernamLaunch.padsDueForLaunchAck()
        guard !due.isEmpty, let links = try? VernamPadRegistry.links() else { return }
        let db = SSKEnvironment.shared.databaseStorageRef
        let isRegistered = db.read { DependenciesBridge.shared.tsAccountManager.registrationState(tx: $0).isRegistered }
        guard isRegistered else { return }
        for link in links where due.contains(link.padDirectory) {
            do {
                let pad = try VernamPads.open(link)
                let envelopes = try VernamLaunch.launchAcks(for: pad)
                db.write { tx in
                    _ = VernamControlMessage.send(envelopes, toPeerAci: link.peerAci, tx: tx)
                }
                VernamLaunch.markAcked(padDirectoryName: link.padDirectory)
            } catch {
                Logger.warn("Vernam: launch ACKs not sent: \(error)")
            }
        }
    }
}
