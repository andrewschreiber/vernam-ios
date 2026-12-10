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
    /// The local link the connection used (`PendingPad.route()`), or nil when the core gives no
    /// route (a party-internal copy returns no `PendingPad`). `.wired` only when `NWPathMonitor`
    /// reports the interface as `.wiredEthernet` (SPEC-v0 5.12).
    public var link: VernamLocalNetwork.Kind? = nil
    /// SPEC-v0 5.14: the transfer was keyed and authenticated with bytes of the pad the two
    /// phones already shared (a top-up). The core checked the one-time Poly1305 tag over the new
    /// pad's hash on both sides before it returned.
    public var authenticatedByExistingPad = false
    /// SPEC-v0 5.13: screen to camera, no network link.
    public var optical = false
}

public enum VernamTransferFailure: Error, CustomStringConvertible {
    case noSource
    case notPrepared
    /// No hint routes over Wi-Fi, a hotspot or a cable (SPEC-v0 5.11), so nothing was sent.
    case noLocalRoute
    /// The connection did not use a local link; the pad was shredded on this phone.
    case notLocalLink
    case transfer(String)
    /// The pad bytes waiting to be sent are too few for the smallest optical pad (16 MiB plus
    /// a quarter for missed frames, `opticalSourceBytes(opticalMinFrames())`).
    case opticalTooSmall(have: UInt64, need: UInt64)

    public var description: String {
        switch self {
        case .noSource: return OWSLocalizedString("VERNAM_TRANSFER_ERROR_NO_SOURCE", comment: "Pad transfer error.")
        case .notPrepared: return OWSLocalizedString("VERNAM_TRANSFER_ERROR_NOT_PREPARED", comment: "Pad transfer error.")
        case .noLocalRoute: return OWSLocalizedString("VERNAM_TRANSFER_ERROR_NO_LOCAL_ROUTE", comment: "Pad transfer error when no address of the other phone is reachable over Wi-Fi, a hotspot or a cable. Nothing was sent.")
        case .notLocalLink: return OWSLocalizedString("VERNAM_TRANSFER_ERROR_NOT_LOCAL_LINK", comment: "Pad transfer error when the connection used a VPN or mobile data instead of Wi-Fi, a hotspot or a cable. The pad was shredded.")
        case .transfer(let reason): return reason
        case .opticalTooSmall(let have, let need):
            let format = { (n: UInt64) in ByteCountFormatter.string(fromByteCount: Int64(clamping: n), countStyle: .binary) }
            return String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_PAD_OPTICAL_TOO_SMALL_FORMAT", comment: "Shown when the pad bytes made on this phone are too few for an optical transfer. Embeds two byte sizes: the bytes needed and the bytes made."), format(need), format(have))
        }
    }
}

/// One pad transfer with one peer (SPEC-v0 5): QR or 10-digit code over local TCP only (SPEC-v0
/// 5.11: Wi-Fi, a hotspot or a cable, never the internet). Every method blocks (FFI): call it off
/// the main thread. `cancel()` may be called from any thread.
public final class VernamTransferSession: @unchecked Sendable {
    public let parties: VernamPadParties

    private let lock = NSLock()
    private var dir: URL?
    private var listener: TransferListener?
    private var pairing: ReceiverPairing?
    private var code: String?
    private var pendingPad: PendingPad?
    /// The chat's current pad for a top-up (SPEC-v0 5.14), looked up once per session.
    private var existing: (resolved: Bool, pad: VernamPad?) = (false, nil)
    private let cancelled = AtomicBool(false, lock: .init())

    public init(parties: VernamPadParties) {
        self.parties = parties
    }

    // MARK: Receiver

    /// Binds a listener and returns the QR text (secret: show it, never log it) and the hints it
    /// carries: Wi-Fi, hotspot and cable addresses only (SPEC-v0 5.11).
    public func prepareQRReceive() throws -> (qrText: String, hints: [String]) {
        let (listener, dual) = try bindListener()
        let hints = VernamLocalNetwork.hints(port: try listener.port(), includeIPv6: dual)
        guard !hints.isEmpty else {
            throw VernamTransferFailure.transfer(OWSLocalizedString("VERNAM_TRANSFER_ERROR_NO_ADDRESS_JOIN", comment: "Pad transfer error when this phone has no local network address."))
        }
        let pairing = try wrap { try ReceiverPairing(hints: hints) }
        locked { self.pairing = pairing }
        return (try wrap { try pairing.qrText() }, hints)
    }

    /// Binds a listener and makes a 10-digit code. The sender types the code and one of the
    /// returned addresses.
    public func prepareCodeReceive() throws -> (code: String, hints: [String]) {
        let (listener, dual) = try bindListener()
        let hints = VernamLocalNetwork.hints(port: try listener.port(), includeIPv6: dual)
        guard !hints.isEmpty else {
            throw VernamTransferFailure.transfer(OWSLocalizedString("VERNAM_TRANSFER_ERROR_NO_ADDRESS", comment: "Pad transfer error when this phone has no local network address."))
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
        let setup = try padSetup(dir)
        let observer = ReceiveObserver(cancelled: cancelled, directory: dir, onProgress: progress)
        return try finishTransfer(dir: dir, observer: observer) {
            if let pairing {
                return try listener.receiveQrObserved(pairing: pairing, setup: setup, options: TransferOptions(), vault: VernamKeyVault.shared, observer: observer)
            }
            guard let code else { throw VernamTransferFailure.notPrepared }
            return try listener.receiveCodeObserved(code: code, setup: setup, options: TransferOptions(), vault: VernamKeyVault.shared, observer: observer)
        }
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

    /// Call after joining a Wi-Fi hint's hotspot: the route check needs the final interfaces.
    public func sendQR(qrText: String, progress: @escaping (UInt64, UInt64) -> Void) throws -> VernamVerifyCode {
        let source = try requireSource()
        let qrText = try Self.localOnlyQR(qrText)
        let options = Self.senderOptions()
        let dir = try makeDirectory()
        let setup = try padSetup(dir)
        let callback = ProgressCallback(cancelled: cancelled, onProgress: progress)
        return try finishTransfer(dir: dir, source: source) {
            try sendPadQr(qrText: qrText, source: source, setup: setup, options: options, vault: VernamKeyVault.shared, progress: callback)
        }
    }

    public func sendCode(code: String, hints: [String], progress: @escaping (UInt64, UInt64) -> Void) throws -> VernamVerifyCode {
        guard !hints.isEmpty else {
            throw VernamTransferFailure.transfer(OWSLocalizedString("VERNAM_TRANSFER_ERROR_NO_HINT", comment: "Pad transfer error when no address was typed. Keep the example address."))
        }
        let source = try requireSource()
        let hints = try Self.localOnlyHints(hints)
        let options = Self.senderOptions()
        let dir = try makeDirectory()
        let setup = try padSetup(dir)
        let callback = ProgressCallback(cancelled: cancelled, onProgress: progress)
        return try finishTransfer(dir: dir, source: source) {
            try sendPadCode(code: code, hints: hints, source: source, setup: setup, options: options, vault: VernamKeyVault.shared, progress: callback)
        }
    }

    // MARK: Party-internal copy, sender (SPEC-v0 2.10)

    /// Sends this phone's pad and pad device `device`'s state (from `VernamLinkedDevices.assign`)
    /// to my linked computer whose QR code was scanned. The computer listens on the LAN (or a
    /// cable), so no hotspot is joined. Once per device number: after a failure,
    /// `reassignAfterFailedCopy`. Then both screens show the verify code; only the computer
    /// confirms. The core returns no route for a copy, so this side cannot check the link after
    /// the copy; the hint filter before it is the only app-side guard. No `existingPad`: the
    /// computer gets its first copy here (one copy per device number), so it holds no pad to
    /// re-pair with, and passing one on this side alone fails with `ExistingPad`.
    public func sendDeviceQR(qrText: String, device: UInt32, progress: @escaping (UInt64, UInt64) -> Void) throws -> VernamVerifyCode {
        let pad = try chatPad()
        let qrText = try Self.localOnlyQR(qrText)
        let options = Self.senderOptions()
        let callback = ProgressCallback(cancelled: cancelled, onProgress: progress)
        return try deviceCopy(pad) {
            try VernamFfi.sendDeviceQr(qrText: qrText, pad: pad, device: device, myIdentity: parties.myIdentity, peerIdentity: parties.peerIdentity, options: options, progress: callback)
        }
    }

    /// The same with the 10-digit code and an address the computer shows.
    public func sendDeviceCode(code: String, hints: [String], device: UInt32, progress: @escaping (UInt64, UInt64) -> Void) throws -> VernamVerifyCode {
        guard !hints.isEmpty else {
            throw VernamTransferFailure.transfer(OWSLocalizedString("VERNAM_TRANSFER_ERROR_NO_HINT", comment: "Pad transfer error when no address was typed. Keep the example address."))
        }
        let pad = try chatPad()
        let hints = try Self.localOnlyHints(hints)
        let options = Self.senderOptions()
        let callback = ProgressCallback(cancelled: cancelled, onProgress: progress)
        return try deviceCopy(pad) {
            try VernamFfi.sendDeviceCode(code: code, hints: hints, pad: pad, device: device, myIdentity: parties.myIdentity, peerIdentity: parties.peerIdentity, options: options, progress: callback)
        }
    }

    private func chatPad() throws -> VernamPad {
        guard let link = try VernamPadRegistry.link(forPeerAci: parties.peerAci) else { throw VernamPadServiceError.noPad }
        return try VernamPads.open(link)
    }

    /// No pending pad on this side: the computer installs its copy after the compare.
    private func deviceCopy(_ pad: VernamPad, _ run: () throws -> VerifyCode) throws -> VernamVerifyCode {
        let info = try pad.info()
        let verify = try wrap(run)
        return VernamVerifyCode(
            words: verify.words,
            digits: verify.digits,
            padBytes: info.totalLen,
            grade: VernamPadService.gradeNumber(info.entropyGrade),
        )
    }

    // MARK: Optical (SPEC-v0 5.13)

    /// The sender of an optical transfer, made from the pad bytes waiting on this phone. The
    /// bytes leave the source now and are not given back: every shown frame is spent, so a
    /// failed optical transfer needs new pad bytes. The caller drives it (`nextFrame`,
    /// `onCameraFrame`) and calls `finishOpticalSend` once its phase is `complete`.
    private func makeOpticalSender() throws -> OpticalSender {
        let source = try requireSource()
        let have = source.byteLen()
        guard let frames = Self.opticalFrames(sourceBytes: have) else {
            throw VernamTransferFailure.opticalTooSmall(have: have, need: Self.opticalMinSourceBytes)
        }
        let dir = try makeDirectory()
        do {
            let setup = try padSetup(dir)
            let sender = try wrap { try OpticalSender(source: source, setup: setup, targetFrames: frames) }
            if source.isSpent() { VernamEntropyHub.shared.discard() }
            return sender
        } catch {
            VernamPadDirs.release(directory: dir)
            locked { self.dir = nil }
            throw error
        }
    }


    /// The receiver of an optical transfer. It refuses a pad that does not fit in the free space
    /// (less `ReceiveObserver.spareBytes`) and checks the sender's identity before it stores a
    /// pad byte (`IdentityMismatch`).
    private func makeOpticalReceiver() throws -> OpticalReceiver {
        let dir = try makeDirectory()
        do {
            let setup = try padSetup(dir)
            let free = (try? dir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
                .volumeAvailableCapacityForImportantUsage
            let maxPadLen: UInt64
            if let free, free > 0 {
                let room = UInt64(free)
                maxPadLen = room > ReceiveObserver.spareBytes ? room - ReceiveObserver.spareBytes : 0
            } else {
                // Unknown free space: accept up to the largest optical pad.
                maxPadLen = VernamOpticalPlan.maxPadBytes
            }
            return try wrap { try OpticalReceiver(setup: setup, maxPadLen: maxPadLen, vault: VernamKeyVault.shared) }
        } catch {
            VernamPadDirs.release(directory: dir)
            locked { self.dir = nil }
            throw error
        }
    }

    /// The sender (`sending`) or receiver of an optical transfer, wrapped in a driver that
    /// shows frames of at most `sidePx` pixels square. Blocking: call off the main thread.
    public func makeOpticalDriver(sending: Bool, sidePx: UInt32) throws -> VernamOpticalDriver {
        let role: VernamOpticalDriver.Role = sending ? .sender(try makeOpticalSender()) : .receiver(try makeOpticalReceiver())
        return VernamOpticalDriver(role: role, sidePx: sidePx)
    }

    /// After the driver's `onComplete`: the pad for the verify-code compare. Once only.
    public func finishOptical(_ driver: VernamOpticalDriver) throws -> VernamVerifyCode {
        guard let dir = locked({ self.dir }) else { throw VernamTransferFailure.notPrepared }
        switch driver.role {
        case .sender(let sender):
            return try finishTransfer(dir: dir, optical: true) { try sender.finish(vault: VernamKeyVault.shared) }
        case .receiver(let receiver):
            return try finishTransfer(dir: dir, optical: true) { try receiver.finish() }
        }
    }

    /// Pad bytes of an optical pad of `frames` frames.
    public static func opticalPadBytes(frames: UInt64) -> UInt64 { frames * UInt64(opticalFrameBytes()) }

    /// Pad bytes an optical send needs at least: the 16 MiB minimum plus a quarter for frames
    /// the camera misses.
    public static var opticalMinSourceBytes: UInt64 { opticalSourceBytes(targetFrames: opticalMinFrames()) }

    /// The optical pad length in frames for a source of `sourceBytes`, or nil under the minimum.
    public static func opticalFrames(sourceBytes: UInt64) -> UInt64? {
        VernamOpticalPlan.targetFrames(
            sourceBytes: sourceBytes,
            minFrames: opticalMinFrames(),
            frameBytes: opticalFrameBytes(),
            sourceBytesFor: { opticalSourceBytes(targetFrames: $0) },
        )
    }

    // MARK: Re-pairing (SPEC-v0 5.14)

    /// The chat's current pad when this transfer is a top-up: linked, still sending and not
    /// retired. Both phones apply the same rule, so both pass it or neither does; one side
    /// alone fails with `ExistingPad` and installs nothing. A copy that stopped sending
    /// (SPEC-v0 2.8, a restored older state) is not passed: its control lane was rolled back,
    /// so its next block may already be used. There is no silent fallback to a transfer
    /// without the pad: if the other phone still holds it, that transfer fails, and the error
    /// says to retire the pad first.
    /// True when this transfer is a top-up (the chat has a pad that `existingPad` passes).
    public func isTopUp() throws -> Bool { try existingPad() != nil }

    func existingPad() throws -> VernamPad? {
        let cached = locked { self.existing }
        if cached.resolved { return cached.pad }
        var pad: VernamPad?
        if let link = try VernamPadRegistry.link(forPeerAci: parties.peerAci), !VernamPads.sendingStopped(link) {
            let open = try VernamPads.open(link)
            if !(try open.info().retired) { pad = open }
        }
        locked { self.existing = (true, pad) }
        return pad
    }

    // MARK: Verify

    /// "They match": the pad becomes the chat's active pad.
    public func confirm() throws {
        let (pending, dir) = locked { (self.pendingPad, self.dir) }
        guard let pending, let dir else { throw VernamTransferFailure.notPrepared }
        let pad: VernamPad
        let replaced: VernamPadLink?
        do {
            // A new pad over a linked one: a top-up (SPEC-v0 5.14) or a copy that stopped
            // sending (SPEC-v0 2.8). The new link replaces it; its files are shredded below.
            replaced = try VernamPadRegistry.link(forPeerAci: parties.peerAci)
            pad = try pending.confirm()
            try VernamPadRegistry.link(peerAci: parties.peerAci, padId: pending.padId(), padDirectory: dir.lastPathComponent)
        } catch {
            throw VernamTransferFailure.transfer(String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_TRANSFER_ERROR_NOT_SAVED_FORMAT", comment: "Pad transfer error. Embeds a technical reason."), "\(error)"))
        }
        VernamPads.adopt(pad, padDirectory: dir.lastPathComponent)
        VernamPadDirs.markConfirmed(directoryName: dir.lastPathComponent)
        if let replaced, replaced.padDirectory != dir.lastPathComponent {
            VernamPadService.shredReplaced(replaced)
        }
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

    /// Binds `[::]:0` (IPv4 and IPv6 on one socket) when the kernel allows it, else `0.0.0.0:0`.
    /// Returns whether IPv6 hints can reach the listener. The bind is on every interface: the core
    /// drops a non-local peer, the hints name local links only, and `finishTransfer` refuses a
    /// connection that arrived on a VPN or cellular interface.
    private func bindListener() throws -> (TransferListener, dualStack: Bool) {
        var dual = VernamLocalNetwork.dualStack
        let listener: TransferListener
        if dual, let bound = try? TransferListener.bind(address: VernamLocalNetwork.listenAddress) {
            listener = bound
        } else {
            dual = false
            listener = try wrap { try TransferListener.bind(address: "0.0.0.0:0") }
        }
        locked {
            self.listener?.cancel()
            self.listener = listener
        }
        return (listener, dual)
    }

    /// Link-local scopes for a cable (SPEC-v0 5.12).
    static func senderOptions() -> TransferOptions {
        TransferOptions(linkLocalScopes: VernamLocalNetwork.linkLocalScopes())
    }

    /// Typed hints without the ones this phone would reach over cellular or a VPN.
    static func localOnlyHints(_ hints: [String]) throws -> [String] {
        let kept = VernamLocalNetwork.routableHints(hints)
        guard kept.contains(where: { !$0.hasPrefix("wifi:") }) else { throw VernamTransferFailure.noLocalRoute }
        return kept
    }

    /// The scanned QR with its hint list cut to the hints this phone reaches over a local link
    /// (`VernamLocalNetwork.routableHints`). Hints are not part of the key schedule, so the core
    /// accepts the shorter list; it parses the result again and refuses a bad one. Format
    /// (core `pairing.rs`, wire version 2): `vernam-xfer:2:` + base64url without padding of
    /// secret (32) || receiver X25519 key (32) || hints joined by `,`. Any other text is passed
    /// through unchanged, and the core reports `BadQr`.
    static func localOnlyQR(_ qrText: String) throws -> String {
        let prefix = "vernam-xfer:2:"
        let trimmed = qrText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(prefix) else { return qrText }
        var body = String(trimmed.dropFirst(prefix.count))
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while body.count % 4 != 0 { body += "=" }
        guard var raw = Data(base64Encoded: body), raw.count >= 64 else { return qrText }
        defer { raw.resetBytes(in: 0..<raw.count) }
        guard let hintText = String(data: raw.subdata(in: 64..<raw.count), encoding: .utf8) else { return qrText }
        let hints = hintText.split(separator: ",").map(String.init)
        let kept = try localOnlyHints(hints)
        if kept == hints { return qrText }
        var out = Data(raw.prefix(64))
        defer { out.resetBytes(in: 0..<out.count) }
        out.append(Data(kept.joined(separator: ",").utf8))
        let encoded = out.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return prefix + encoded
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

    private func padSetup(_ dir: URL) throws -> PadSetup {
        let existing: VernamPad?
        do {
            existing = try existingPad()
        } catch {
            throw VernamTransferFailure.transfer(String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_TRANSFER_ERROR_EXISTING_PAD_FORMAT", comment: "Pad transfer error when a top-up could not be authenticated with the pad the two phones already share. Embeds a technical reason."), "\(error)"))
        }
        return PadSetup(dir: dir.path, myIdentity: parties.myIdentity, peerIdentity: parties.peerIdentity, existingPad: existing)
    }

    private func finishTransfer(
        dir: URL,
        source: PadSource? = nil,
        observer: ReceiveObserver? = nil,
        optical: Bool = false,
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
        if let source, source.isSpent() {
            VernamEntropyHub.shared.discard()
        }
        // SPEC-v0 5.11: the connection must have used Wi-Fi, a hotspot or a cable. A peer on a
        // VPN with a private range passes the core's address check; its interface does not.
        // An optical transfer has no connection (screen to camera only).
        var link: VernamLocalNetwork.Kind?
        if !optical {
            guard let route = pending.route(), let kind = VernamLocalNetwork.link(ofLocalAddress: route.localAddress) else {
                try? pending.discard()
                VernamPadDirs.release(directory: dir)
                locked { self.dir = nil }
                throw VernamTransferFailure.notLocalLink
            }
            link = kind
        }
        locked { self.pendingPad = pending }
        let verify = pending.verify()
        return VernamVerifyCode(
            words: verify.words,
            digits: verify.digits,
            padBytes: pending.totalLen(),
            grade: VernamPadService.gradeNumber(pending.entropyGrade()),
            link: link,
            authenticatedByExistingPad: locked { self.existing.pad } != nil,
            optical: optical,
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
        case .Io(let reason): return String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_TRANSFER_ERROR_IO_FORMAT", comment: "Pad transfer error. Embeds a technical reason."), reason)
        case .BadQr: return OWSLocalizedString("VERNAM_TRANSFER_ERROR_BAD_QR", comment: "Pad transfer error.")
        case .BadCode: return OWSLocalizedString("VERNAM_TRANSFER_ERROR_BAD_CODE", comment: "Pad transfer error.")
        case .Auth: return OWSLocalizedString("VERNAM_TRANSFER_ERROR_AUTH", comment: "Pad transfer error.")
        case .NoRoute: return OWSLocalizedString("VERNAM_TRANSFER_ERROR_NO_ROUTE", comment: "Pad transfer error.")
        case .TimedOut: return OWSLocalizedString("VERNAM_TRANSFER_ERROR_TIMED_OUT", comment: "Pad transfer error.")
        case .Cancelled: return OWSLocalizedString("VERNAM_TRANSFER_ERROR_CANCELLED", comment: "Pad transfer error when the transfer was cancelled.")
        case .Spent: return OWSLocalizedString("VERNAM_TRANSFER_ERROR_SPENT", comment: "Pad transfer error.")
        case .IdentityMismatch: return OWSLocalizedString("VERNAM_TRANSFER_ERROR_IDENTITY", comment: "Pad transfer error.")
        case .PadTooLarge(let total, let max): return String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_TRANSFER_ERROR_TOO_LARGE_FORMAT", comment: "Pad transfer error. Embeds two byte counts."), String(total), String(max))
        case .Truncated: return OWSLocalizedString("VERNAM_TRANSFER_ERROR_TRUNCATED", comment: "Pad transfer error.")
        case .NotLocal(let address): return String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_TRANSFER_ERROR_NOT_LOCAL_FORMAT", comment: "Pad transfer error when an address is not on a local network. Embeds the address."), address)
        case .ExistingPad(let reason): return String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_TRANSFER_ERROR_EXISTING_PAD_FORMAT", comment: "Pad transfer error when a top-up could not be authenticated with the pad the two phones already share. Embeds a technical reason."), reason)
        case .Source(let reason): return String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_TRANSFER_ERROR_SOURCE_FORMAT", comment: "Pad transfer error about the pad bytes. Embeds a technical reason."), reason)
        default: return String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_TRANSFER_ERROR_OTHER_FORMAT", comment: "Pad transfer error. Embeds a technical reason."), "\(error)")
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
            refusalValue.set(String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_TRANSFER_ERROR_NO_SPACE_FORMAT", comment: "Pad transfer error. Embeds three byte sizes."), format(pad.totalLen), format(Self.spareBytes), format(UInt64(free))))
            return false
        }
        return true
    }

    func onProgress(done: UInt64, total: UInt64) -> Bool {
        onProgress(done, total)
        return !cancelled.get()
    }
}

/// Removes courier pairings that a build before 2026-12-09 kept in `Vernam/courier/`. The courier
/// file (`*.vpadx`) is no longer offered: a share sheet can carry it over the internet, which
/// SPEC-v0 5.11 forbids. The core keeps the courier code for a later USB-drive mode only.
public enum VernamLegacyCourier {
    public static func removePairings() {
        let directory = VernamStorage.rootDirectory.appendingPathComponent("courier", isDirectory: true)
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        do {
            try FileManager.default.removeItem(at: directory)
        } catch {
            Logger.warn("Vernam: old courier pairings not removed: \(error)")
        }
    }
}
