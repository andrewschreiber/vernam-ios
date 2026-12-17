//
// Copyright 2026 Vernam contributors
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
import VernamFfi

/// What a `B_*` carrier held: a pad-protected file, or a text too long for the 16 KiB text
/// bucket. Whole in `VernamTextStore`; the message label (`VernamMessageLabel.file`) keeps only
/// `forLabel`.
public struct VernamFileInfo: Codable, Equatable, Sendable {
    /// The file's own content type and name. They travel inside the encryption (VFM1 framing);
    /// the wire shows only `application/vnd.vernam.otp` / `vernam.bin`.
    public var contentType: String
    public var fileName: String
    public var byteCount: UInt64
    /// The opened copy in `Vernam/files/` (a generated name, never `fileName`). Nil when no copy
    /// is kept (a long text, or the sender could not keep one).
    public var localName: String?

    /// A long text carried as a file: the text is the message body, and no file is shown.
    public var isText: Bool { contentType == VernamFiles.longTextContentType }

    /// What Signal's database keeps: no name and no type (they travel inside the encryption and
    /// must not sit in the keyvalue table, in a device transfer or in a backup). The long-text
    /// type is Signal's own and says only "text".
    var forLabel: VernamFileInfo {
        VernamFileInfo(
            contentType: isText ? VernamFiles.longTextContentType : VernamCarrierWire.attachmentContentType,
            fileName: "",
            byteCount: byteCount,
            localName: localName,
        )
    }
}

/// One file the user chose "Pad" for, ready to seal (the processed, metadata-stripped
/// `SendableAttachment` data, not the original pick).
public struct VernamPadFileRequest {
    public let dataSource: DataSourcePath
    public let contentType: String
    public let fileName: String

    public init(dataSource: DataSourcePath, contentType: String, fileName: String) {
        self.dataSource = dataSource
        self.contentType = contentType
        self.fileName = fileName
    }
}

/// The local body of a Vernam text: the whole text inline, with no oversize-text attachment.
/// Signal would store text over 2 KiB as an oversize attachment and upload it with the message;
/// a Vernam text never goes to the CDN as plaintext, and its envelope (inline or `B_*`) already
/// carries it.
struct VernamInlineMessageBody: ValidatedMessageBody {
    let inlinedBody: MessageBody
    var oversizeText: PendingAttachment? { nil }
}

/// Pad-protected files (SPEC-v0 2.9) and long text over the `B_*` carrier
/// (docs/carrier-decision.md 3). Every call that touches the FFI blocks: call it off the main
/// thread. Opened files live in `Vernam/files/` (`.complete`, excluded from backups); Signal's
/// attachment store only ever holds the envelope.
public enum VernamFiles {
    /// The content type of a long text sealed as a file. Signal's own long-text type, so a
    /// receiver knows to show it as the message text.
    public static let longTextContentType = MimeType.textXSignalPlain.rawValue
    /// SPEC-v0 2.9: pad-protected files up to 16 MiB; above that, Signal only.
    public static let maxFileBytes: UInt64 = 16 * 1024 * 1024
    /// A received long text above this stays a file (Signal's own receive cap for long text).
    static let maxTextBodyBytes = UInt64(OWSMediaUtils.kMaxOversizeTextMessageReceiveSizeBytes)
    /// The VFM1 framing limit for the content type and the file name (bytes of UTF-8).
    static let maxMetaBytes = 255

    // MARK: Local copies

    static func localURL(name: String) -> URL {
        VernamStorage.filesDirectory.appendingPathComponent(name, isDirectory: false)
    }

    /// The opened copy, if it is still on this phone.
    public static func existingLocalURL(for info: VernamFileInfo) -> URL? {
        guard let name = info.localName, isGeneratedName(name) else { return nil }
        let url = localURL(name: name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// A short, safe extension from the file name, else from the content type. QuickLook picks
    /// the viewer by it.
    static func fileExtension(contentType: String, fileName: String) -> String {
        let fromName = (fileName as NSString).pathExtension
        let raw = fromName.isEmpty ? (MimeTypeUtil.fileExtensionForMimeType(contentType) ?? "") : fromName
        let safe = raw.lowercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
        return safe.count <= 10 ? safe : ""
    }

    static func newLocalName(contentType: String, fileName: String) -> String {
        let ext = fileExtension(contentType: contentType, fileName: fileName)
        return UUID().uuidString.lowercased() + (ext.isEmpty ? "" : "." + ext)
    }

    /// Only names this code made are opened or deleted (a label is data from the database).
    static func isGeneratedName(_ name: String) -> Bool {
        let base = name.split(separator: ".", maxSplits: 1).first.map(String.init) ?? ""
        return UUID(uuidString: base) != nil && !name.contains("/") && !name.hasPrefix(".")
    }

    fileprivate static func protect(_ url: URL) {
        _ = OWSFileSystem.protectFileOrFolder(atPath: url.path, fileProtectionType: .complete)
    }

    // MARK: Send

    /// Seals one file into a `B_*` envelope in a temporary file (ciphertext only, readable while
    /// locked so the send can continue). The plaintext is copied to `Vernam/files/` first, so
    /// the sender can open what it sent. The pad range is reserved before this returns.
    static func seal(_ request: VernamPadFileRequest, pad: VernamPad) -> VernamSendDecision {
        let contentType = clipped(request.contentType, fallback: "application/octet-stream")
        let fileName = clippedFileName(request.fileName)
        var info = VernamFileInfo(contentType: contentType, fileName: fileName, byteCount: 0, localName: nil)
        let input = request.dataSource.fileUrl
        do {
            info.byteCount = try request.dataSource.readLength()
        } catch {
            return .failed(reason: "file unreadable", file: info)
        }
        guard info.byteCount <= maxFileBytes else {
            return .failed(reason: "file over 16 MiB", file: info)
        }
        guard (try? pad.recommendAttachmentMode(len: info.byteCount)) == .padProtected else {
            return .failed(reason: "not enough pad for this file", file: info)
        }
        let localName = newLocalName(contentType: contentType, fileName: fileName)
        do {
            let copy = localURL(name: localName)
            try FileManager.default.copyItem(at: input, to: copy)
            // A copy keeps the source's dates; the sweep's age test needs the copy's own.
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: copy.path)
            protect(copy)
            info.localName = localName
        } catch {
            // The file is still sent; this phone shows its name without a copy to open.
            Logger.warn("Vernam: no local copy of a sent file: \(error)")
        }
        let carrier = OWSFileSystem.temporaryFileUrl(fileExtension: "bin", isAvailableWhileDeviceLocked: true)
        do {
            _ = try pad.encryptFile(inputPath: input.path, outputPath: carrier.path, contentType: contentType, fileName: fileName)
            return .padFile(carrierFile: carrier, file: info)
        } catch {
            if let kept = info.localName { try? FileManager.default.removeItem(at: localURL(name: kept)) }
            info.localName = nil
            try? FileManager.default.removeItem(at: carrier)
            Logger.warn("Vernam: file not sealed: \(error)")
            return .failed(reason: fileReason(error), file: info)
        }
    }

    /// A text over the 16 KiB text bucket: written out for a moment (`Vernam/outbox/`,
    /// `.complete`), sealed as a `B_*` file of type `text/x-signal-plain`, and removed.
    static func sealLongText(_ text: String, pad: VernamPad) -> VernamSendDecision {
        let data = Data(text.utf8)
        let info = VernamFileInfo(contentType: longTextContentType, fileName: "", byteCount: UInt64(data.count), localName: nil)
        let plain = VernamStorage.outboxDirectory.appendingPathComponent(UUID().uuidString, isDirectory: false)
        let carrier = OWSFileSystem.temporaryFileUrl(fileExtension: "bin", isAvailableWhileDeviceLocked: true)
        defer { try? FileManager.default.removeItem(at: plain) }
        do {
            try FileManager.default.createDirectory(at: VernamStorage.outboxDirectory, withIntermediateDirectories: true)
            try data.write(to: plain, options: [.completeFileProtection])
            _ = try pad.encryptFile(inputPath: plain.path, outputPath: carrier.path, contentType: longTextContentType, fileName: "")
            return .padFile(carrierFile: carrier, file: info)
        } catch let error as PadError {
            try? FileManager.default.removeItem(at: carrier)
            Logger.warn("Vernam: long text not sealed: \(error)")
            // A text failure keeps the text reason, so Resend can seal it again after a lock.
            return .failed(reason: VernamPads.sendReason(for: error))
        } catch {
            try? FileManager.default.removeItem(at: carrier)
            Logger.warn("Vernam: long text not sealed: \(error)")
            return .failed(reason: "pad unavailable")
        }
    }

    static func fileReason(_ error: Error) -> String {
        guard let error = error as? PadError else { return "file not sealed" }
        switch error {
        case .MessageTooLarge: return "file too large for the pad"
        case .PadExhausted: return "pad used up"
        case .Retired: return "pad retired"
        case .Vault, .Io, .Closed, .Internal, .PadBusy: return "pad locked, file not sent"
        default: return "pad error"
        }
    }

    private static func clipped(_ value: String, fallback: String) -> String {
        value.utf8.count <= maxMetaBytes ? value : fallback
    }

    /// At most 255 bytes of UTF-8, keeping the extension.
    static func clippedFileName(_ name: String) -> String {
        guard name.utf8.count > maxMetaBytes else { return name }
        let ext = (name as NSString).pathExtension
        let suffix = ext.isEmpty || ext.utf8.count > 16 ? "" : "." + ext
        var base = ext.isEmpty ? name : (name as NSString).deletingPathExtension
        while base.utf8.count + suffix.utf8.count > maxMetaBytes { base.removeLast() }
        return base + suffix
    }

    // MARK: Receive

    enum Opened {
        /// A long text: the body of the message. No file is kept.
        case text(String, VernamFileInfo)
        case file(VernamFileInfo)
    }

    /// Opens a downloaded carrier (a plaintext copy of the attachment, which is the envelope)
    /// into `Vernam/files/`. Throws the pad's error unchanged (SPEC-v0 2.7 rejects).
    ///
    /// Crash-safe (STATUS gap 4): `decryptFileKept` calls `CarrierKeeper` once the opened file is
    /// durable and before the pad range is consumed. The keeper moves it to its final name (or
    /// reads a long text) and records it in `VernamTextStore` under the message id, with the
    /// envelope id, so the next run finds it if the label write never happened.
    /// `fromOwnDevice`: a sent transcript of my own linked device (SPEC-v0 2.10).
    static func open(envelopeFile: URL, pad: VernamPad, messageId: String, envelopeId: String?, fromOwnDevice: Bool) throws -> Opened {
        let staging = localURL(name: UUID().uuidString.lowercased())
        let keeper = CarrierKeeper(staging: staging, messageId: messageId, envelopeId: envelopeId)
        _ = try pad.decryptFileFromKept(inputPath: envelopeFile.path, outputPath: staging.path, fromOwnDevice: fromOwnDevice, keeper: keeper)
        guard let opened = keeper.opened.get() else {
            throw VernamStorageError(reason: "opened file not kept")
        }
        return opened
    }

    /// The `FileKeeper` of one carrier. Runs on the inbox queue, inside the FFI call.
    private final class CarrierKeeper: FileKeeper, @unchecked Sendable {
        let staging: URL
        let messageId: String
        let envelopeId: String?
        let opened = AtomicValue<Opened?>(nil, lock: .init())

        init(staging: URL, messageId: String, envelopeId: String?) {
            self.staging = staging
            self.messageId = messageId
            self.envelopeId = envelopeId
        }

        func keep(file: OpenedFile) -> Bool {
            var info = VernamFileInfo(contentType: file.contentType, fileName: file.fileName, byteCount: file.len, localName: nil)
            if info.isText, info.byteCount <= VernamFiles.maxTextBodyBytes {
                guard let data = try? Data(contentsOf: staging) else { return false }
                let text = String(decoding: data, as: UTF8.self)
                guard VernamTextStore.put(VernamKeptMessage(text: text, file: info, envelopeId: envelopeId), messageId: messageId) else {
                    return false
                }
                try? FileManager.default.removeItem(at: staging)
                opened.set(.text(text, info))
                return true
            }
            // A long text over the receive cap stays a file: give it a ".txt" name so it opens.
            let name = VernamFiles.newLocalName(contentType: info.contentType, fileName: info.isText ? "text.txt" : info.fileName)
            let final = VernamFiles.localURL(name: name)
            do {
                try FileManager.default.moveItem(at: staging, to: final)
            } catch {
                Logger.warn("Vernam: opened file not moved: \(error)")
                return false
            }
            VernamFiles.protect(final)
            info.localName = name
            guard VernamTextStore.put(VernamKeptMessage(text: nil, file: info, envelopeId: envelopeId), messageId: messageId) else {
                try? FileManager.default.removeItem(at: final)
                return false
            }
            opened.set(.file(info))
            return true
        }
    }

    /// The first bytes of an envelope file: enough for `envelopePadTag` (SPEC-v0 2.4 header).
    static func envelopeHeader(_ url: URL) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        return handle.readData(ofLength: 64)
    }

    // MARK: Sweep

    private static let didSweep = AtomicBool(false, lock: .init())

    /// Removes opened files whose message is gone (deleted, disappeared) or was deleted for
    /// everyone, and leftovers in `Vernam/outbox/`. Once per process, from the main app's inbox
    /// queue. A file younger than an hour stays: `seal` copies the sender's file on the send
    /// queue before its label commits.
    static func sweepOrphansOncePerLaunch() {
        guard didSweep.tryToSetFlag() else { return }
        sweepOutbox()
        let cutoff = Date().addingTimeInterval(-3600)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: VernamStorage.filesDirectory.path)) ?? []
        let candidates = names.filter { isGeneratedName($0) && modified(localURL(name: $0)) < cutoff }
        guard !candidates.isEmpty else { return }
        let keep: Set<String> = SSKEnvironment.shared.databaseStorageRef.read { tx in
            var keep = Set<String>()
            for key in VernamMessageStore.labels.fetchKeys(tx: tx) {
                guard
                    let label = try? VernamMessageStore.labels.fetchJSONAsValue(VernamMessageLabel.self, forKey: key, tx: tx),
                    let name = label.file?.localName,
                    !VernamTextStore.isGoneOrRemotelyDeleted(messageId: key, tx: tx)
                else {
                    continue
                }
                keep.insert(name)
            }
            // A file kept by `CarrierKeeper` whose label is not written yet (the item waits).
            for (_, item) in VernamMessageStore.inboxItems(tx: tx) where item.isFile == true {
                if let messageId = item.messageId, let name = VernamTextStore.kept(messageId: messageId)?.file?.localName {
                    keep.insert(name)
                }
            }
            return keep
        }
        for name in candidates where !keep.contains(name) {
            try? FileManager.default.removeItem(at: localURL(name: name))
        }
    }

    /// A long text's plaintext left by a kill inside `sealLongText` (its `defer` never ran).
    /// Older than five minutes: a seal in progress takes milliseconds.
    private static func sweepOutbox() {
        let directory = VernamStorage.outboxDirectory
        let cutoff = Date().addingTimeInterval(-300)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names {
            let url = directory.appendingPathComponent(name, isDirectory: false)
            if modified(url) < cutoff { try? FileManager.default.removeItem(at: url) }
        }
    }

    private static func modified(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
    }
}

/// How the conversation view draws a carrier attachment (`CVComponentGenericAttachment`).
public struct VernamFileDisplay: Equatable {
    /// The file's own name, or "Pad file" before it is opened.
    public let title: String
    /// Size, or the state ("Opening…", "Not opened").
    public let detail: String
    /// The opened file in `Vernam/files/`, nil until it is opened (or when not kept).
    public let fileURL: URL?
    /// A long text: the body shows the text, and no file card is drawn.
    public let hidesCard: Bool

    /// Nil for an attachment that is not a Vernam carrier.
    public static func forAttachment(mimeType: String, message: TSMessage, tx: DBReadTransaction) -> VernamFileDisplay? {
        guard mimeType == VernamCarrierWire.attachmentContentType else { return nil }
        let label = VernamMessageStore.label(messageId: message.uniqueId, tx: tx)
        guard let label, let file = label.file, label.state == .padProtected else {
            let detail: String
            switch label?.state {
            case .pending: detail = OWSLocalizedString("VERNAM_FILE_OPENING", comment: "State of a received pad-protected message or file while it is being opened.")
            case .failed: detail = OWSLocalizedString("VERNAM_FILE_NOT_OPENED", comment: "State of a received pad-protected file that failed to open.")
            default: detail = OWSLocalizedString("VERNAM_FILE_NOT_OPENED_HERE", comment: "State of a pad-protected file that this phone did not open.")
            }
            return VernamFileDisplay(title: OWSLocalizedString("VERNAM_FILE_TITLE", comment: "Title of a pad-protected file card in the chat when the file has no name or is not opened."), detail: detail, fileURL: nil, hidesCard: false)
        }
        // A long text read into the body hides the card; one kept as a file (over the receive
        // cap) shows it, or the text could never be seen.
        if file.isText, file.localName == nil {
            return VernamFileDisplay(title: "", detail: "", fileURL: nil, hidesCard: true)
        }
        let url = VernamFiles.existingLocalURL(for: file)
        let size = ByteCountFormatter.string(fromByteCount: Int64(clamping: file.byteCount), countStyle: .file)
        // The name is in `VernamTextStore`, not the label (older labels still carry it).
        let fileName = VernamTextStore.kept(messageId: message.uniqueId)?.file?.fileName ?? file.fileName
        let title = fileName.trimmingCharacters(in: .whitespacesAndNewlines)
        return VernamFileDisplay(
            title: title.isEmpty ? OWSLocalizedString("VERNAM_FILE_TITLE", comment: "Title of a pad-protected file card in the chat when the file has no name or is not opened.") : title,
            detail: url == nil ? String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_FILE_NOT_HERE_FORMAT", comment: "Detail of a pad-protected file card when the opened file is not on this phone. Embeds the file size."), size) : size,
            fileURL: url,
            hidesCard: false,
        )
    }
}
