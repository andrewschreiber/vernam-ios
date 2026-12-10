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
/// all. The main app opens them later in `processPending()`, on its own queue. The opened text
/// goes to `VernamTextStore`, never into the message row: the body stays the stub (STATUS gap 2).
///
/// **NSE:** the NSE runs the same receive code and only stores the envelope with its stub row:
/// no FFI call, no pad file, no Keychain read. So the NSE's memory budget is not touched, and a
/// locked phone (pad keys are `WhenUnlockedThisDeviceOnly`) loses nothing. The notification
/// shows the stub, never plaintext (R4).
public enum VernamInbox {
    public enum Carrier: Equatable {
        case none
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
        /// True for a carrier attachment: it downloads at `.userInitiated` priority, past the
        /// auto-download setting (R1), so the envelope always arrives.
        public var isFile: Bool { self == .file }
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

    // MARK: Sent transcripts of my own linked devices (SPEC-v0 2.10)

    /// A sent transcript's data message with the stub body when it carries a pad envelope, so
    /// that Signal's table never holds pad text (STATUS gap 2), whatever the other device sent.
    /// Called from `MessageReceiver` (a `// VERNAM:` hook) before Signal parses the transcript.
    public static func stubbedTranscript(_ sent: SSKProtoSyncMessageSent) -> SSKProtoSyncMessageSent {
        guard let dataMessage = sent.message else { return sent }
        switch carrier(in: dataMessage) {
        case .none, .control:
            return sent
        case .text, .file, .invalid:
            let message = dataMessage.asBuilder()
            message.setBody(VernamCarrierWire.stubBody)
            message.setBodyRanges([])
            message.setPreview([])
            message.setContact([])
            guard let stubbed = try? message.build() else { return sent }
            let builder = sent.asBuilder()
            builder.setMessage(stubbed)
            return (try? builder.build()) ?? sent
        }
    }

    /// The chat peer of a sent transcript (its destination), if it is a 1:1 chat.
    static func destinationAci(of sent: SSKProtoSyncMessageSent) -> Aci? {
        if let binary = sent.destinationServiceIDBinary, let aci = try? Aci.parseFrom(serviceIdBinary: binary) {
            return aci
        }
        return sent.destinationServiceID.flatMap { Aci.parseFrom(aciString: $0) }
    }

    /// A control envelope in a sent transcript from my own linked device (`RELEASE`, or a
    /// `SUBEPOCH`, `RETIRE`, `LOW` of its entries): kept for the main app, no message stored.
    /// True when the transcript was a control (the caller then stops).
    public static func storeTranscriptControl(_ sent: SSKProtoSyncMessageSent, tx: DBWriteTransaction) -> Bool {
        guard let dataMessage = sent.message, case .control(let envelope) = carrier(in: dataMessage) else {
            return false
        }
        guard let peer = destinationAci(of: sent) else {
            Logger.warn("Vernam: control in a sent transcript without a 1:1 destination, dropped")
            return true
        }
        VernamMessageStore.addInboxItem(
            VernamInboxItem(messageId: nil, senderAci: peer.serviceIdString, envelope: envelope, received: Date(), fromOwnDevice: true),
            tx: tx,
        )
        scheduleAfterCommit(tx: tx)
        return true
    }

    /// Called once Signal stored the outgoing message of a sent transcript (same transaction).
    /// A pad text or file of my own linked device: the row is mine (`TSOutgoingMessage`) and
    /// shows the stub until the main app opens the envelope with `fromOwnDevice = true`.
    public static func didInsertSentTranscript(
        _ result: Result<TSOutgoingMessage?, Error>,
        sent: SSKProtoSyncMessageSent,
        tx: DBWriteTransaction,
    ) {
        guard case .success(let message?) = result, let dataMessage = sent.message else { return }
        let found = carrier(in: dataMessage)
        guard found.isVernam else { return }
        let localAci = DependenciesBridge.shared.tsAccountManager.localIdentifiers(tx: tx)?.aci.serviceIdString
        VernamMessageStore.rememberVernamMessage(authorAci: localAci, timestamp: message.timestamp, tx: tx)
        let fail = { (reason: String) in
            VernamMessageStore.setLabel(VernamMessageLabel(state: .failed, reason: reason), messageId: message.uniqueId, tx: tx)
        }
        if case .invalid(let reason) = found {
            Logger.warn("Vernam: invalid carrier field in a sent transcript: \(reason)")
            return fail("malformed envelope")
        }
        guard let peer = destinationAci(of: sent), message.thread(tx: tx) is TSContactThread else {
            return fail("not supported in groups")
        }
        let envelope: Data
        if case .text(let textEnvelope) = found { envelope = textEnvelope } else { envelope = Data() }
        VernamMessageStore.setLabel(VernamMessageLabel(state: .pending), messageId: message.uniqueId, tx: tx)
        VernamMessageStore.addInboxItem(
            VernamInboxItem(
                messageId: message.uniqueId,
                senderAci: peer.serviceIdString,
                envelope: envelope,
                isFile: found.isFile ? true : nil,
                received: Date(),
                fromOwnDevice: true,
            ),
            tx: tx,
        )
        if found.isFile {
            // The carrier always downloads, past the auto-download setting (as for R1).
            DependenciesBridge.shared.attachmentDownloadManager.enqueueDownloadOfAttachmentsForMessage(message, priority: .userInitiated, useThumbnails: false, tx: tx)
        }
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
            VernamMessageStore.rememberVernamMessage(authorAci: sender.serviceIdString, timestamp: message.timestamp, tx: tx)
        case .text, .file:
            VernamMessageStore.rememberVernamMessage(authorAci: sender.serviceIdString, timestamp: message.timestamp, tx: tx)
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

    static let queue: DispatchQueue = {
        let q = DispatchQueue(label: "chat.vernam.inbox", qos: .utility)
        q.setSpecific(key: queueKey, value: ())
        return q
    }()
    private static let queueKey = DispatchSpecificKey<Void>()

    /// Opens waiting envelopes and sends due launch ACKs. Main app only; safe to call often.
    public static func scheduleProcessing() {
        guard CurrentAppContext().isMainApp else { return }
        queue.async { processPending() }
    }

    /// Opens every envelope already delivered to this phone, then runs `body` on the inbox
    /// queue, so no open runs in between. For a revoke (SPEC-v0 2.10): the final cursor is what
    /// this phone has opened, so a sent transcript it holds but has not opened would otherwise
    /// fall past the cursor and be refused as "sent from an unlinked device". A carrier file
    /// that is not downloaded yet stays unopened and is lost (open issue). Blocks: call it off
    /// the main thread.
    static func afterOpeningDelivered<T>(_ body: () throws -> T) throws -> T {
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            if CurrentAppContext().isMainApp { processPending() }
            return try body()
        }
        return try queue.sync(execute: { () throws -> T in
            if CurrentAppContext().isMainApp { processPending() }
            return try body()
        })
    }

    enum Outcome {
        /// Leave the envelope for the next run (Keychain locked, file busy).
        case wait
        /// `file` for a long text that came as a `B_*` file.
        case text(String, file: VernamFileInfo?)
        /// A pad-protected file, opened into `Vernam/files/`.
        case file(VernamFileInfo)
        /// Applied by the core. Due controls (`EPOCH` after a rollback, `LOW`) go out in the
        /// flush after the run (`VernamControls`).
        case control(link: VernamPadLink)
        case failed(String)
    }

    private static func processPending() {
        // Crash safety (STATUS gap 4): `decryptKept` / `decryptFileKept` hand the opened text or
        // file to a keeper that writes `VernamTextStore` *before* the core marks the pad range
        // consumed. A kill at any point leaves either an unconsumed envelope (opened again on the
        // next run) or a kept copy that the next run finds by the envelope id when the core
        // answers `Replay`. The background task only spares a re-run after a suspension.
        let backgroundTask = OWSBackgroundTask(label: "VernamInbox.processPending")
        defer { backgroundTask.end() }
        let db = SSKEnvironment.shared.databaseStorageRef
        let items = db.read { VernamMessageStore.inboxItems(tx: $0) }
        var touched = [String: VernamPadLink]()
        for (key, item) in items {
            // Deleted for everyone before it was opened: never decrypt what the sender retracted.
            let isRetracted = item.messageId.map { messageId in
                db.read { tx in VernamTextStore.isGoneOrRemotelyDeleted(messageId: messageId, tx: tx) }
            } ?? false
            if isRetracted {
                db.write { tx in VernamMessageStore.removeInboxItem(key: key, tx: tx) }
                continue
            }
            let outcome = open(item)
            if case .wait = outcome {} else if let link = try? VernamPadRegistry.link(forPeerAci: item.senderAci) {
                touched[link.padDirectory] = link
            }
            switch outcome {
            case .wait:
                continue
            case .text(_, let file):
                db.write { tx in
                    finish(key: key, item: item, label: VernamMessageLabel(state: .padProtected, file: file), tx: tx)
                }
            case .file(let file):
                db.write { tx in
                    finish(key: key, item: item, label: VernamMessageLabel(state: .padProtected, file: file), tx: tx)
                }
            case .failed(let reason):
                Logger.warn("Vernam: envelope not opened: \(reason)")
                db.write { tx in
                    finish(key: key, item: item, label: VernamMessageLabel(state: .failed, reason: reason), tx: tx)
                }
            case .control:
                db.write { tx in
                    VernamMessageStore.removeInboxItem(key: key, tx: tx)
                }
            }
        }
        for link in touched.values {
            // A peer `ACK` may have burned sending (SPEC-v0 2.8); the core reports it only
            // while this pad object stays open, so record it before the process can end.
            _ = VernamPads.sendingStopped(link)
            VernamControls.flush(link)
        }
        sendLaunchAcks()
        VernamFiles.sweepOrphansOncePerLaunch()
        VernamTextStore.sweepOrphansOncePerLaunch()
    }

    private static func finish(key: String, item: VernamInboxItem, label: VernamMessageLabel, tx: DBWriteTransaction) {
        VernamMessageStore.removeInboxItem(key: key, tx: tx)
        guard let messageId = item.messageId else { return }
        // Incoming, or outgoing for a sent transcript of my own linked device.
        guard
            let message = TSInteraction.anyFetch(uniqueId: messageId, transaction: tx) as? TSMessage,
            !message.wasRemotelyDeleted
        else {
            // The stub was deleted (or deleted for everyone) while the envelope was opened: drop
            // the kept copy too. No label: a deleted message has none, a remotely deleted one
            // keeps the one `didRemoveContent` wrote.
            tx.addSyncCompletion {
                if let file = label.file, let url = VernamFiles.existingLocalURL(for: file) {
                    try? FileManager.default.removeItem(at: url)
                }
                VernamTextStore.remove(messageId: messageId)
            }
            return
        }
        VernamMessageStore.setLabel(label, messageId: messageId, tx: tx)
        // The body stays the stub; the conversation view reads the text from `VernamTextStore`.
        // Re-render the bubble and its footer label (no re-index: the index holds the stub).
        SSKEnvironment.shared.databaseStorageRef.touch(interaction: message, shouldReindex: false, tx: tx)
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
        let envelopeId = VernamCarrierWire.envelopeId(item.envelope)
        let fromOwnDevice = item.fromOwnDevice == true
        do {
            let pad = try VernamPads.open(link)
            if let refusal = try routeRefusal(pad: pad, header: item.envelope, item: item) {
                return refusal
            }
            let keeper = TextKeeper(messageId: item.messageId, envelopeId: envelopeId)
            let opened = try pad.decryptFromKept(envelope: item.envelope, fromOwnDevice: fromOwnDevice, keeper: keeper)
            switch opened.message {
            case .text(let text):
                return item.messageId == nil ? .failed("text in a control slot") : .text(text, file: nil)
            case .control(let control, _):
                if case .release = control, opened.ownParty {
                    // SPEC-v0 2.10 Unlink: the core queued the `REVOKE`s (reclaim = 1); the
                    // flush after this run sends them to the peer and to my own devices.
                    Logger.info("Vernam: my linked device \(opened.senderDevice) released its pad share")
                }
                return .control(link: link)
            case .attachment:
                return .failed("file envelope in a text message")
            }
        } catch let error as PadError {
            if case .Replay = error, let kept = keptCopy(of: item, envelopeId: envelopeId) {
                // Opened before, and kept, but the run ended before the label was written.
                return kept
            }
            return outcome(for: error, link: link)
        } catch {
            return .wait
        }
    }

    /// Routes a sent transcript's envelope before it is opened (`envelopeSender`: the header
    /// checks of `decryptFrom`, no state change, SPEC-v0 2.10 Origin). An envelope of my own
    /// party must come from another of my devices' entries; one that names this phone's own
    /// lane is an echo of my own send and is never opened as a new message. A peer envelope
    /// needs no routing: Signal says which account sent it. Throws the pad's refusal.
    ///
    /// The core's `locate` refuses an own-party envelope in this phone's own entry or in an
    /// unsplit lane of mine with `NotPeerRegion` before `envelopeSender` returns, so that error
    /// is the "sent from this phone" case here. (It also covers an own-party envelope in the
    /// peer's region, which no device of mine sends.)
    private static func routeRefusal(pad: VernamPad, header: Data, item: VernamInboxItem) throws -> Outcome? {
        guard item.fromOwnDevice == true else { return nil }
        let sender: EnvelopeSender
        do {
            sender = try pad.envelopeSender(envelope: header, fromOwnDevice: true)
        } catch PadError.NotPeerRegion {
            return .failed("sent from this phone")
        }
        let thisDevice = try pad.info().device
        guard sender.ownParty, sender.device != thisDevice else {
            return .failed("sent from this phone")
        }
        Logger.info("Vernam: envelope from my linked device \(sender.device)")
        return nil
    }

    /// The copy a keeper wrote for this message and this envelope (STATUS gap 4). A replay of
    /// the same envelope as a new message has another message id and finds nothing.
    private static func keptCopy(of item: VernamInboxItem, envelopeId: String?) -> Outcome? {
        guard
            let messageId = item.messageId,
            let envelopeId,
            let kept = VernamTextStore.kept(messageId: messageId),
            kept.envelopeId == envelopeId
        else {
            return nil
        }
        Logger.info("Vernam: recovered a message opened before an interruption")
        if let text = kept.text { return .text(text, file: kept.file) }
        if let file = kept.file { return .file(file) }
        return nil
    }

    private static func outcome(for error: PadError, link: VernamPadLink) -> Outcome {
        if VernamPads.isTemporary(error) {
            if case .Closed = error { VernamPads.evict(padDirectory: link.padDirectory) }
            if case .Internal = error { VernamPads.evict(padDirectory: link.padDirectory) }
            return .wait
        }
        return .failed(VernamPads.receiveReason(for: error))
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
        let envelopeId = VernamCarrierWire.envelopeId(header)
        do {
            let pad = try VernamPads.open(link)
            if let refusal = try routeRefusal(pad: pad, header: header, item: item) {
                return refusal
            }
            switch try VernamFiles.open(
                envelopeFile: envelopeFile,
                pad: pad,
                messageId: messageId,
                envelopeId: envelopeId,
                fromOwnDevice: item.fromOwnDevice == true,
            ) {
            case .text(let text, let file): return .text(text, file: file)
            case .file(let file): return .file(file)
            }
        } catch let error as PadError {
            if case .Replay = error, let kept = keptCopy(of: item, envelopeId: envelopeId) {
                return kept
            }
            return outcome(for: error, link: link)
        } catch {
            Logger.warn("Vernam: carrier not opened: \(error)")
            return .wait
        }
    }

    /// One `ACK` per peer lane for each pad due since launch (`VernamLaunch`), plus queued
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
                let launch = try VernamLaunch.launchAcks(for: pad)
                let toOwnDevices = VernamControlMessage.reachesOwnDevices(pad)
                db.write { tx in
                    _ = VernamControlMessage.send(launch.controls, toPeerAci: link.peerAci, toOwnDevices: toOwnDevices, tx: tx)
                    _ = VernamControlMessage.send(launch.acks, toPeerAci: link.peerAci, toOwnDevices: false, tx: tx)
                }
                VernamLaunch.markAcked(padDirectoryName: link.padDirectory)
            } catch {
                Logger.warn("Vernam: launch ACKs not sent: \(error)")
            }
        }
    }
}

/// Writes an opened text to `VernamTextStore` before the core consumes its pad range
/// (`VernamPad.decryptKept`, STATUS gap 4). Runs on the inbox queue, inside the FFI call.
private final class TextKeeper: DecryptKeeper, @unchecked Sendable {
    let messageId: String?
    let envelopeId: String?

    init(messageId: String?, envelopeId: String?) {
        self.messageId = messageId
        self.envelopeId = envelopeId
    }

    func keep(message: DecryptedMessage) -> Bool {
        // A control has nothing to keep; a text in a control slot is labelled failed after.
        guard case .text(let text) = message, let messageId else { return true }
        return VernamTextStore.put(VernamKeptMessage(text: text, envelopeId: envelopeId), messageId: messageId)
    }
}
