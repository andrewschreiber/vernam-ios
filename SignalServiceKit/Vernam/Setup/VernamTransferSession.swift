//
// Copyright 2026 Vernam contributors
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
import VernamFfi

/// Pad bytes made on this phone and not yet sent (SPEC-v0 4 -> 5). Process memory only: the
/// bytes stay in a Rust `PadSource` and never reach Swift or the disk. Quitting the app loses
/// them, which is the intent.
public final class VernamEntropyHub: @unchecked Sendable {
    public static let shared = VernamEntropyHub()

    public struct Pending: Sendable {
        public var byteCount: UInt64
        public var grade: Int
    }

    private let lock = NSLock()
    private var source: PadSource?

    /// The pad bytes waiting for a transfer, if any.
    public var pending: Pending? {
        lock.lock()
        defer { lock.unlock() }
        guard let source, !source.isSpent(), let grade = source.grade() else {
            return nil
        }
        return Pending(byteCount: source.byteLen(), grade: VernamPadService.gradeNumber(grade))
    }

    func put(_ new: PadSource) {
        lock.lock()
        source = new
        lock.unlock()
    }

    /// The source for a transfer. It stays here: a transfer that fails before any pad byte
    /// left gives the bytes back (FFI spec note 5) and the user can retry.
    func current() -> PadSource? {
        lock.lock()
        defer { lock.unlock() }
        guard let source, !source.isSpent() else { return nil }
        return source
    }

    public func discard() {
        lock.lock()
        source = nil
        lock.unlock()
    }

    /// Pad bytes from the system generator: grade 2, never called a one-time pad.
    public func makeSystemGeneratorPad(byteCount: UInt64) throws {
        put(try PadSource.csprng(len: byteCount))
    }
}

/// The result of a transfer on this phone: the pad is written but unusable until both people
/// compare `words`/`digits` and tap "They match" (crates/vernam-ffi/README.md, Install rule).
public struct VernamVerifyCode: Sendable {
    public var words: [String]
    public var digits: String
    public var padBytes: UInt64
    public var grade: Int
}

public enum VernamTransferFailure: Error, CustomStringConvertible {
    case noSource
    case notPrepared
    case transfer(String)

    public var description: String {
        switch self {
        case .noSource: return "No pad bytes on this phone. Make a pad first."
        case .notPrepared: return "The transfer is not set up."
        case .transfer(let reason): return reason
        }
    }
}

/// One pad transfer with one peer (SPEC-v0 5): QR or 10-digit code over local TCP, or the
/// `*.vpadx` courier file. Every method blocks (FFI): call it off the main thread. `cancel()`
/// may be called from any thread.
public final class VernamTransferSession: @unchecked Sendable {
    public let parties: VernamPadParties

    private let lock = NSLock()
    private var dir: URL?
    private var listener: TransferListener?
    private var pairing: ReceiverPairing?
    private var code: String?
    private var pendingPad: PendingPad?
    private let cancelled = AtomicBool(false, lock: .init())

    public init(parties: VernamPadParties) {
        self.parties = parties
    }

    // MARK: Receiver

    /// Binds a listener on every interface and returns the QR text (secret: show it, never
    /// log it) and the hints it carries.
    public func prepareQRReceive() throws -> (qrText: String, hints: [String]) {
        let listener = try bindListener()
        let hints = VernamLocalNetwork.hints(port: try listener.port())
        guard !hints.isEmpty else {
            throw VernamTransferFailure.transfer("No Wi-Fi or hotspot address on this phone. Join the same Wi-Fi as the other phone, or join its hotspot.")
        }
        let pairing = try wrap { try ReceiverPairing(hints: hints) }
        locked { self.pairing = pairing }
        return (try wrap { try pairing.qrText() }, hints)
    }

    /// Binds a listener and makes a 10-digit code. The sender types the code and one of the
    /// returned addresses.
    public func prepareCodeReceive() throws -> (code: String, hints: [String]) {
        let listener = try bindListener()
        let hints = VernamLocalNetwork.hints(port: try listener.port())
        guard !hints.isEmpty else {
            throw VernamTransferFailure.transfer("No Wi-Fi or hotspot address on this phone.")
        }
        let code = generatePairingCode()
        locked { self.code = code }
        return (code, hints)
    }

    /// Waits for the sender (QR or code, whichever was prepared) and receives the pad.
    public func receive(progress: @escaping (UInt64, UInt64) -> Void) throws -> VernamVerifyCode {
        let (listener, pairing, code) = locked { (self.listener, self.pairing, self.code) }
        guard let listener else { throw VernamTransferFailure.notPrepared }
        let dir = try makeDirectory()
        let setup = padSetup(dir)
        let observer = ReceiveObserver(cancelled: cancelled, directory: dir, onProgress: progress)
        return try finishTransfer(dir: dir, observer: observer) {
            if let pairing {
                return try listener.receiveQrObserved(pairing: pairing, setup: setup, options: TransferOptions(), vault: VernamKeyVault.shared, observer: observer)
            }
            guard let code else { throw VernamTransferFailure.notPrepared }
            return try listener.receiveCodeObserved(code: code, setup: setup, options: TransferOptions(), vault: VernamKeyVault.shared, observer: observer)
        }
    }

    /// A courier pairing (no network hints). Its secret is kept in `Vernam/courier/` until a
    /// file was read or the user gives up (`forgetCourierPairing`).
    public func prepareCourierReceive() throws -> String {
        let pairing = try wrap { try ReceiverPairing(hints: []) }
        try VernamCourierStore.save(try wrap { try pairing.toBytes() }, peerAci: parties.peerAci)
        locked { self.pairing = pairing }
        return try wrap { try pairing.qrText() }
    }

    public static func hasCourierPairing(peerAci: String) -> Bool {
        VernamCourierStore.exists(peerAci: peerAci)
    }

    public static func forgetCourierPairing(peerAci: String) {
        VernamCourierStore.remove(peerAci: peerAci)
    }

    /// Reads a `*.vpadx` file (a local copy, not a security-scoped URL).
    public func readCourier(file: URL, progress: @escaping (UInt64, UInt64) -> Void) throws -> VernamVerifyCode {
        let pairing: ReceiverPairing
        if let current = locked({ self.pairing }) {
            pairing = current
        } else {
            guard let bytes = VernamCourierStore.load(peerAci: parties.peerAci) else {
                throw VernamTransferFailure.transfer("No courier pairing for this chat. Show a courier QR code first.")
            }
            pairing = try wrap { try ReceiverPairing.fromBytes(bytes: bytes) }
        }
        let dir = try makeDirectory()
        let setup = padSetup(dir)
        let observer = ReceiveObserver(cancelled: cancelled, directory: dir, onProgress: progress)
        let result = try finishTransfer(dir: dir, observer: observer) {
            try VernamFfi.readCourierObserved(path: file.path, pairing: pairing, setup: setup, options: TransferOptions(), vault: VernamKeyVault.shared, observer: observer)
        }
        VernamCourierStore.remove(peerAci: parties.peerAci)
        return result
    }

    // MARK: Sender

    /// The Wi-Fi network (an Android LocalOnlyHotspot) named in a scanned QR, if any.
    public static func wifiHint(inQR qrText: String) throws -> (ssid: String, passphrase: String)? {
        do {
            guard let hint = try qrWifiHint(qrText: qrText) else { return nil }
            return (hint.ssid, hint.passphrase)
        } catch let error as TransferError {
            throw VernamTransferFailure.transfer(Self.reason(error))
        }
    }

    public func sendQR(qrText: String, progress: @escaping (UInt64, UInt64) -> Void) throws -> VernamVerifyCode {
        let source = try requireSource()
        let dir = try makeDirectory()
        let setup = padSetup(dir)
        let callback = ProgressCallback(cancelled: cancelled, onProgress: progress)
        return try finishTransfer(dir: dir, source: source) {
            try sendPadQr(qrText: qrText, source: source, setup: setup, options: TransferOptions(), vault: VernamKeyVault.shared, progress: callback)
        }
    }

    public func sendCode(code: String, hints: [String], progress: @escaping (UInt64, UInt64) -> Void) throws -> VernamVerifyCode {
        guard !hints.isEmpty else {
            throw VernamTransferFailure.transfer("Type the address shown on the other phone (for example 192.168.1.20:40123).")
        }
        let source = try requireSource()
        let dir = try makeDirectory()
        let setup = padSetup(dir)
        let callback = ProgressCallback(cancelled: cancelled, onProgress: progress)
        return try finishTransfer(dir: dir, source: source) {
            try sendPadCode(code: code, hints: hints, source: source, setup: setup, options: TransferOptions(), vault: VernamKeyVault.shared, progress: callback)
        }
    }

    /// Writes the courier file for the receiver whose courier QR was scanned. The file holds
    /// ciphertext only; the receiver's QR secret is the key.
    public func writeCourier(qrText: String, to file: URL, progress: @escaping (UInt64, UInt64) -> Void) throws -> VernamVerifyCode {
        let source = try requireSource()
        let dir = try makeDirectory()
        let setup = padSetup(dir)
        let callback = ProgressCallback(cancelled: cancelled, onProgress: progress)
        return try finishTransfer(dir: dir, source: source) {
            try VernamFfi.writeCourier(path: file.path, qrText: qrText, source: source, setup: setup, vault: VernamKeyVault.shared, progress: callback)
        }
    }

    // MARK: Verify

    /// "They match": the pad becomes the chat's active pad.
    public func confirm() throws {
        let (pending, dir) = locked { (self.pendingPad, self.dir) }
        guard let pending, let dir else { throw VernamTransferFailure.notPrepared }
        let pad: VernamPad
        do {
            pad = try pending.confirm()
            try VernamPadRegistry.link(peerAci: parties.peerAci, padId: pending.padId(), padDirectory: dir.lastPathComponent)
        } catch {
            throw VernamTransferFailure.transfer("The pad could not be saved: \(error)")
        }
        VernamPads.adopt(pad, padDirectory: dir.lastPathComponent)
        VernamPadDirs.markConfirmed(directoryName: dir.lastPathComponent)
        locked {
            self.pendingPad = nil
            self.dir = nil
        }
    }

    /// The codes differ, a side failed, or the user left: shred the new pad.
    public func discard() {
        let (pending, dir) = locked { (self.pendingPad, self.dir) }
        try? pending?.discard()
        if let dir { VernamPadDirs.release(directory: dir) }
        locked {
            self.pendingPad = nil
            self.dir = nil
        }
    }

    /// Stops a waiting or running transfer. Final for this session's listener.
    public func cancel() {
        cancelled.set(true)
        locked { self.listener }?.cancel()
    }

    // MARK: Private

    /// `NSLock.withLock` needs iOS 16; the deployment target is 15.
    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    private func bindListener() throws -> TransferListener {
        let listener = try wrap { try TransferListener.bind(address: "0.0.0.0:0") }
        locked {
            self.listener?.cancel()
            self.listener = listener
        }
        return listener
    }

    private func requireSource() throws -> PadSource {
        guard let source = VernamEntropyHub.shared.current() else { throw VernamTransferFailure.noSource }
        return source
    }

    private func makeDirectory() throws -> URL {
        if let old = locked({ self.dir }) {
            // A retry after a failure: the FFI removed the files; drop the old directory.
            VernamPadDirs.release(directory: old)
        }
        let dir = try VernamPadDirs.makePending()
        locked { self.dir = dir }
        return dir
    }

    private func padSetup(_ dir: URL) -> PadSetup {
        PadSetup(dir: dir.path, myIdentity: parties.myIdentity, peerIdentity: parties.peerIdentity)
    }

    private func finishTransfer(
        dir: URL,
        source: PadSource? = nil,
        observer: ReceiveObserver? = nil,
        _ run: () throws -> PendingPad,
    ) throws -> VernamVerifyCode {
        let pending: PendingPad
        do {
            pending = try run()
        } catch let error as TransferError {
            VernamPadDirs.release(directory: dir)
            locked { self.dir = nil }
            // A pad this phone refused at the header (no room) says why, not "Cancelled".
            if case .Cancelled = error, let refusal = observer?.refusal {
                throw VernamTransferFailure.transfer(refusal)
            }
            throw VernamTransferFailure.transfer(Self.reason(error))
        } catch {
            VernamPadDirs.release(directory: dir)
            locked { self.dir = nil }
            throw error
        }
        locked { self.pendingPad = pending }
        if let source, source.isSpent() {
            VernamEntropyHub.shared.discard()
        }
        let verify = pending.verify()
        return VernamVerifyCode(
            words: verify.words,
            digits: verify.digits,
            padBytes: pending.totalLen(),
            grade: VernamPadService.gradeNumber(pending.entropyGrade()),
        )
    }

    private func wrap<T>(_ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch let error as TransferError {
            throw VernamTransferFailure.transfer(Self.reason(error))
        }
    }

    static func reason(_ error: TransferError) -> String {
        switch error {
        case .Io(let reason): return "Network or file error: \(reason)"
        case .BadQr: return "This is not a Vernam pad QR code."
        case .BadCode: return "The code must be 10 digits."
        case .Auth: return "Authentication failed: wrong code or QR code, or someone else answered. Nothing was installed."
        case .NoRoute: return "Cannot reach the other phone. Both phones must be on the same Wi-Fi or hotspot, and Local Network access must be on (Settings > Vernam)."
        case .TimedOut: return "The other phone did not connect in time."
        case .Cancelled: return "Cancelled."
        case .Spent: return "This QR code was already used. Show a new one."
        case .IdentityMismatch: return "The pad was made for another pair of people (safety numbers differ). Nothing was installed."
        case .PadTooLarge(let total, let max): return "The pad (\(total) bytes) is larger than this phone accepts (\(max))."
        case .Truncated: return "The transfer stopped before the end."
        case .Source(let reason): return "Pad bytes: \(reason)"
        default: return "Transfer failed: \(error)"
        }
    }
}

/// `TransferProgress` for the FFI: forwards progress and stops at `cancel()`.
private final class ProgressCallback: TransferProgress, @unchecked Sendable {
    let cancelled: AtomicBool
    let onProgress: (UInt64, UInt64) -> Void

    init(cancelled: AtomicBool, onProgress: @escaping (UInt64, UInt64) -> Void) {
        self.cancelled = cancelled
        self.onProgress = onProgress
    }

    func onProgress(done: UInt64, total: UInt64) -> Bool {
        onProgress(done, total)
        return !cancelled.get()
    }
}

/// `TransferObserver` for the streaming receive (core `f1880ea`): the pad is written to its
/// directory one chunk at a time, so the phone holds about two chunks, not the pad. The header
/// arrives before any pad byte is stored; a pad that does not fit in the free space is refused
/// then, and nothing stays on disk.
final class ReceiveObserver: TransferObserver, @unchecked Sendable {
    /// Room kept free beside the pad (state file, the database, the rest of the phone).
    static let spareBytes: UInt64 = 256 * 1024 * 1024

    let cancelled: AtomicBool
    let directory: URL
    let onProgress: (UInt64, UInt64) -> Void
    private let refusalValue = AtomicValue<String?>(nil, lock: .init())

    /// Why `onHeader` refused the pad, if it did.
    var refusal: String? { refusalValue.get() }

    init(cancelled: AtomicBool, directory: URL, onProgress: @escaping (UInt64, UInt64) -> Void) {
        self.cancelled = cancelled
        self.directory = directory
        self.onProgress = onProgress
    }

    func onHeader(pad: IncomingPad) -> Bool {
        guard !cancelled.get() else { return false }
        let free = (try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage
        guard let free, free >= 0 else {
            // Unknown free space: accept; a full disk then fails the write with an I/O error.
            return true
        }
        let (needed, overflow) = pad.totalLen.addingReportingOverflow(Self.spareBytes)
        guard !overflow, UInt64(free) >= needed else {
            let format = { (n: UInt64) in ByteCountFormatter.string(fromByteCount: Int64(clamping: n), countStyle: .file) }
            refusalValue.set("Not enough free space for this pad: it needs \(format(pad.totalLen)) and \(format(Self.spareBytes)) to spare; \(format(UInt64(free))) is free. Nothing was installed.")
            return false
        }
        return true
    }

    func onProgress(done: UInt64, total: UInt64) -> Bool {
        onProgress(done, total)
        return !cancelled.get()
    }
}

/// The receiver's courier pairing secret while a `*.vpadx` file travels: one file per chat in
/// `Vernam/courier/` (`.complete`, excluded from backups like the pads).
enum VernamCourierStore {
    static var directory: URL {
        VernamStorage.rootDirectory.appendingPathComponent("courier", isDirectory: true)
    }

    static func file(peerAci: String) -> URL {
        let safe = peerAci.filter { $0.isLetter || $0.isNumber || $0 == "-" }
        return directory.appendingPathComponent(safe + ".pairing", isDirectory: false)
    }

    static func save(_ bytes: Data, peerAci: String) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = file(peerAci: peerAci)
        try bytes.write(to: url, options: [.atomic, .completeFileProtection])
        for item in [directory, url] {
            _ = OWSFileSystem.protectFileOrFolder(atPath: item.path, fileProtectionType: .complete)
        }
    }

    static func load(peerAci: String) -> Data? {
        try? Data(contentsOf: file(peerAci: peerAci))
    }

    static func exists(peerAci: String) -> Bool {
        FileManager.default.fileExists(atPath: file(peerAci: peerAci).path)
    }

    static func remove(peerAci: String) {
        try? FileManager.default.removeItem(at: file(peerAci: peerAci))
    }
}
