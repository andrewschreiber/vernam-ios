//
// Copyright 2026 Vernam contributors
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
import VernamFfi

/// The 2x2 colour filter of a Bayer frame, from the pixel format (`rgg4`, `bgg4`, ...).
public enum VernamCFA: String, Sendable, CaseIterable {
    case rggb, bggr, grbg, gbrg

    var ffi: BayerPattern {
        switch self {
        case .rggb: return .rggb
        case .bggr: return .bggr
        case .grbg: return .grbg
        case .gbrg: return .gbrg
        }
    }

    init(_ p: BayerPattern) {
        switch p {
        case .rggb: self = .rggb
        case .bggr: self = .bggr
        case .grbg: self = .grbg
        case .gbrg: self = .gbrg
        }
    }
}

/// One Bayer RAW frame (or a crop of one): 16-bit little-endian samples, rows `rowStride`
/// bytes apart. Memory only: never write it to disk.
public struct VernamRawFrame {
    public var width: UInt32
    public var height: UInt32
    public var rowStride: UInt32
    public var cfa: VernamCFA
    public var blackLevel: UInt16
    public var whiteLevel: UInt16
    public var iso: UInt32
    public var exposureNs: UInt64
    public var data: Data

    public init(width: UInt32, height: UInt32, rowStride: UInt32, cfa: VernamCFA, blackLevel: UInt16, whiteLevel: UInt16, iso: UInt32, exposureNs: UInt64, data: Data) {
        self.width = width
        self.height = height
        self.rowStride = rowStride
        self.cfa = cfa
        self.blackLevel = blackLevel
        self.whiteLevel = whiteLevel
        self.iso = iso
        self.exposureNs = exposureNs
        self.data = data
    }

    var ffi: CameraFrame {
        CameraFrame(
            width: width,
            height: height,
            rowStride: rowStride,
            cfa: cfa.ffi,
            blackLevel: blackLevel,
            whiteLevel: whiteLevel,
            iso: iso,
            exposureNs: exposureNs,
            data: data,
        )
    }
}

public struct VernamCalibrationInfo: Sendable {
    public var device: String
    public var width: UInt32
    public var height: UInt32
    public var cfa: VernamCFA
    public var iso: UInt32
    public var exposureNs: UInt64
    /// Clean flag per Bayer phase (0,0) (0,1) (1,0) (1,1).
    public var cleanPhases: [Bool]
    public var gainStep: Double
    public var readNoiseE: Double
    public var signalMin: Double
    public var signalMax: Double
    /// The model's bits per symbol at the brightest calibrated level (the cap).
    public var hBound: Double
    public var maskedPixels: UInt64

    init(_ s: CalibrationSummary) {
        device = s.device
        width = s.width
        height = s.height
        cfa = VernamCFA(s.cfa)
        iso = s.iso
        exposureNs = s.exposureNs
        cleanPhases = s.cleanPhases
        gainStep = s.gainStep
        readNoiseE = s.readNoiseE
        signalMin = s.signalMin
        signalMax = s.signalMax
        hBound = s.hBound
        maskedPixels = s.maskedPixels
    }
}

public struct VernamEntropyReport: Sendable {
    public var frames: UInt64
    public var pairs: UInt64
    public var blocksPassed: UInt64
    public var blocksDropped: UInt64
    /// Why blocks were dropped; the four sum to `blocksDropped`. `droppedRolledBack`: blocks
    /// that passed but were undone because a later block of the same frame pair failed.
    public var droppedFailed: UInt64
    public var droppedRolledBack: UInt64
    public var droppedPartial: UInt64
    public var droppedExtract: UInt64
    public var failures: UInt64
    /// SP 800-90B alarms, and the bound an ideal source would stay under.
    public var alarms90b: UInt64
    public var alarms90bExpected: Double
    /// Soft photon-transfer / Fano failures, and the bound a source that follows the
    /// calibration would stay under.
    public var modelAlarms: UInt64
    public var modelAlarmsExpected: Double
    /// Frame pairs dropped for a soft frame-reuse correlation, and the bound for independent frames.
    public var reuseAlarms: UInt64
    public var reuseAlarmsExpected: Double
    /// The last block: symbols n, credited min-entropy k, output bits m, eps = 2^-epsLog2.
    public var lastN: UInt64?
    public var lastK: Double?
    public var lastM: UInt64?
    public var minK: Double
    public var totalM: UInt64
    public var epsLog2: UInt32
    public var unionEpsLog2: Double
    /// The eps claims hold for all but a 2^-deltaLog2 share of extractor seeds.
    public var deltaLog2: UInt32
    /// The fixed public extractor seed the claims were made under.
    public var seedId: String
    public var bytesAvailable: UInt64
    public var bytesOut: UInt64
    /// 0 or 1 while the session qualifies; nil before the first block.
    public var grade: Int?
    public var halted: Bool
}

public struct VernamHealthEvent: Sendable {
    public var kind: String
    public var detail: String

    /// What to show for the event: a hard failure with its own text, or the kind name.
    public var title: String {
        kind == "replayed"
            ? OWSLocalizedString("VERNAM_ENTROPY_EVENT_REPLAYED", comment: "Health failure: a camera frame was already used earlier (this session or an older one), so it was refused.")
            : kind
    }
}

public struct VernamEntropyFailure: Error, CustomStringConvertible {
    public let description: String
    /// `EntropyError.Ledger`: stop, the frame ledger cannot be used.
    public let isLedger: Bool
    /// `EntropyError.BufferFull`: the unread bytes are at the cap; drain bytes and go on.
    public let isBufferFull: Bool
    public var isLedgerOrBufferFull: Bool { isLedger || isBufferFull }

    init(_ error: Error) {
        guard let e = error as? EntropyError else {
            description = "\(error)"
            isLedger = false
            isBufferFull = false
            return
        }
        if case .Ledger = e { isLedger = true } else { isLedger = false }
        if case .BufferFull = e { isBufferFull = true } else { isBufferFull = false }
        switch e {
        case .Frame(let reason): description = String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_ENTROPY_ERROR_FRAME_FORMAT", comment: "Error when making pad bytes. Embeds a technical reason."), reason)
        case .Calibration(let reason): description = String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_ENTROPY_ERROR_CALIBRATION_FORMAT", comment: "Error when making pad bytes. Embeds a technical reason."), reason)
        case .StaleCalibration: description = OWSLocalizedString("VERNAM_ENTROPY_RECALIBRATE", comment: "Shown when the stored calibration was made by an older build and must be made again.")
        case .Config(let reason): description = String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_ENTROPY_ERROR_CONFIG_FORMAT", comment: "Error when making pad bytes. Embeds a technical reason."), reason)
        case .Halted: description = OWSLocalizedString("VERNAM_ENTROPY_ERROR_HALTED", comment: "Error when making pad bytes.")
        case .Seed: description = OWSLocalizedString("VERNAM_ENTROPY_ERROR_SEED", comment: "Error when making pad bytes.")
        case .NotEnoughBytes(let available, let needed): description = String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_ENTROPY_ERROR_NOT_ENOUGH_FORMAT", comment: "Error when making pad bytes. Embeds two byte counts."), String(available), String(needed))
        case .NotGradeZero: description = OWSLocalizedString("VERNAM_ENTROPY_ERROR_NOT_GRADE_0", comment: "Error when making pad bytes.")
        case .BufferFull(let available, let cap): description = String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_ENTROPY_ERROR_BUFFER_FULL_FORMAT", comment: "Error when making pad bytes. Embeds two byte counts."), String(available), String(cap))
        case .Ledger(let reason): description = String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_ENTROPY_ERROR_LEDGER_FORMAT", comment: "Error when the record of used camera frames cannot be opened or written. Embeds a technical reason."), reason)
        case .Internal(let reason): description = String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_ENTROPY_ERROR_INTERNAL_FORMAT", comment: "Error when making pad bytes. Embeds a technical reason."), reason)
        }
    }
}

/// Calibrations (`VCAL2`) per camera and capture settings, in `Vernam/calibration/`
/// (`.complete`, excluded from backups). A calibration holds no pad bytes.
public enum VernamCalibrationStore {
    static var directory: URL {
        VernamStorage.rootDirectory.appendingPathComponent("calibration", isDirectory: true)
    }

    static func file(key: String) -> URL {
        let safe = key.map { $0.isLetter || $0.isNumber || $0 == "-" ? $0 : "_" }
        return directory.appendingPathComponent(String(safe) + ".vcal", isDirectory: false)
    }

    /// Keys whose stored calibration was made by an older build and was deleted, until a new
    /// calibration is saved under the key (this process only).
    private static let staleKeys = VernamStaleCalibrationKeys()

    public static func info(key: String) -> VernamCalibrationInfo? {
        guard let cal = (try? load(key: key)) ?? nil else { return nil }
        return VernamCalibrationInfo(cal.summary())
    }

    /// True after `load` found an old-format calibration under `key` and deleted it.
    public static func isStale(key: String) -> Bool {
        staleKeys.contains(key)
    }

    /// nil when nothing usable is stored. A calibration stored by an older build (`VCAL1`) is
    /// deleted and thrown as `EntropyError.StaleCalibration`: calibrate again.
    static func load(key: String) throws -> EntropyCalibration? {
        guard let bytes = try? Data(contentsOf: file(key: key)) else { return nil }
        do {
            return try EntropyCalibration.fromBytes(bytes: bytes)
        } catch let error as EntropyError {
            guard case .StaleCalibration = error else { return nil }
            remove(key: key)
            staleKeys.insert(key)
            throw error
        } catch {
            return nil
        }
    }

    static func save(_ cal: EntropyCalibration, key: String) throws {
        try VernamStorage.prepare()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = file(key: key)
        try cal.toBytes().write(to: url, options: [.atomic, .completeFileProtection])
        for item in [directory, url] {
            _ = OWSFileSystem.protectFileOrFolder(atPath: item.path, fileProtectionType: .complete)
        }
        staleKeys.remove(key)
    }

    public static func remove(key: String) {
        try? FileManager.default.removeItem(at: file(key: key))
    }
}

private final class VernamStaleCalibrationKeys: @unchecked Sendable {
    private let lock = NSLock()
    private var keys = Set<String>()

    func contains(_ key: String) -> Bool { lock.withLock { keys.contains(key) } }
    func insert(_ key: String) { lock.withLock { _ = keys.insert(key) } }
    func remove(_ key: String) { lock.withLock { _ = keys.remove(key) } }
}

/// A calibration run (SPEC-v0 4): bursts at 3 or more brightness levels, same ISO and
/// exposure. The `Calibrator` keeps every frame in memory until `finish()`: pass crops.
public final class VernamCalibrationRun: @unchecked Sendable {
    private let calibrator: Calibrator
    private let key: String

    /// `key` names the camera and settings; `device` is stored in the calibration.
    /// Only the red plane may be clean on an iPhone (docs/integration/ios.md 8). No external
    /// SP 800-90B bound is passed yet, so the model's own bound caps it (vernam-entropy note 3).
    public init(key: String, device: String) {
        self.key = key
        calibrator = Calibrator(config: CalibrationConfig(device: device, onlyPlanes: [.r], assessedBound: nil))
    }

    public func addFrame(level: UInt32, frame: VernamRawFrame) throws {
        do {
            try calibrator.addFrame(level: level, frame: frame.ffi)
        } catch {
            throw VernamEntropyFailure(error)
        }
    }

    /// Fits the calibration and stores it under `key`.
    public func finish() throws -> VernamCalibrationInfo {
        do {
            let cal = try calibrator.finish()
            try VernamCalibrationStore.save(cal, key: key)
            return VernamCalibrationInfo(cal.summary())
        } catch let error as EntropyError {
            throw VernamEntropyFailure(error)
        }
    }
}

/// The live generator over a stored calibration. Pad bytes stay in Rust until
/// `moveToHub` hands a `PadSource` to `VernamEntropyHub`.
///
/// The collector holds the device's frame ledger open, and only one collector may hold it. Call
/// `close()` (and drop every reference) before a new session opens: `close()` waits for a call in
/// flight, then releases the collector, so its lock on the ledger is gone when it returns.
public final class VernamEntropySession: @unchecked Sendable {
    /// Most pad bytes held unread: the largest pad the entropy screen offers (64 MiB) plus room
    /// for one more frame pair, so the biggest target is reachable. The core's default is 64 MiB.
    public static let maxBufferedBytes: UInt64 = 80 << 20

    /// The frame ledger: beside the stored calibrations, in `Vernam/` (`.complete`, excluded from
    /// backups). It lives as long as the install and is not removed on recalibration.
    public static var ledgerURL: URL {
        VernamStorage.rootDirectory.appendingPathComponent("frames.vledger", isDirectory: false)
    }

    private let lock = NSLock()
    private var collector: EntropyCollector?

    /// eps = 2^-64 (SPEC-v0 4 default). `ledgerURL` is for tests; the app uses the default.
    public init(calibrationKey: String, ledgerURL: URL? = nil, maxBufferedBytes: UInt64? = VernamEntropySession.maxBufferedBytes) throws {
        let loaded: EntropyCalibration?
        do {
            loaded = try VernamCalibrationStore.load(key: calibrationKey)
        } catch {
            throw VernamEntropyFailure(error)
        }
        guard let cal = loaded else {
            throw VernamEntropyFailure(EntropyError.Config(reason: "no calibration for this camera and setting"))
        }
        let ledger = ledgerURL ?? Self.ledgerURL
        do {
            try VernamStorage.prepare()
            collector = try EntropyCollector(calibration: cal, epsLog2: 64, ledgerPath: ledger.path, maxBufferedBytes: maxBufferedBytes)
        } catch {
            throw VernamEntropyFailure(error)
        }
        _ = OWSFileSystem.protectFileOrFolder(atPath: ledger.path, fileProtectionType: .complete)
    }

    /// Releases the collector, and with it the ledger. Waits for a call in flight. Every later call
    /// fails.
    public func close() {
        lock.withLock { collector = nil }
    }

    private func use<T>(_ body: (EntropyCollector) throws -> T) throws -> T {
        try lock.withLock {
            guard let collector else {
                throw VernamEntropyFailure(EntropyError.Config(reason: "the session is closed"))
            }
            do {
                return try body(collector)
            } catch {
                throw VernamEntropyFailure(error)
            }
        }
    }

    /// New pad bytes from this frame. A health failure is not an error (see `events()`).
    /// Throws `BufferFull` when the unread bytes reach the cap and `Ledger` when the frame ledger fails.
    public func feed(_ frame: VernamRawFrame) throws -> UInt64 {
        try use { try $0.feed(frame: frame.ffi) }
    }

    public func report() throws -> VernamEntropyReport {
        let r = try use { try $0.report() }
        return VernamEntropyReport(
            frames: r.frames,
            pairs: r.pairs,
            blocksPassed: r.blocksPassed,
            blocksDropped: r.blocksDropped,
            droppedFailed: r.drops.failed,
            droppedRolledBack: r.drops.rolledBack,
            droppedPartial: r.drops.partial,
            droppedExtract: r.drops.extract,
            failures: r.failures,
            alarms90b: r.alarms90b,
            alarms90bExpected: r.alarms90bExpected,
            modelAlarms: r.modelAlarms,
            modelAlarmsExpected: r.modelAlarmsExpected,
            reuseAlarms: r.reuseAlarms,
            reuseAlarmsExpected: r.reuseAlarmsExpected,
            lastN: r.lastBlock?.n,
            lastK: r.lastBlock?.k,
            lastM: r.lastBlock?.m,
            minK: r.minK,
            totalM: r.totalM,
            epsLog2: r.epsLog2,
            unionEpsLog2: r.unionEpsLog2,
            deltaLog2: r.deltaLog2,
            seedId: r.seedId,
            bytesAvailable: r.bytesAvailable,
            bytesOut: r.bytesOut,
            grade: r.grade.map(VernamPadService.gradeNumber),
            halted: r.halted,
        )
    }

    public func events() -> [VernamHealthEvent] {
        let drained = (try? use { try $0.drainEvents() }) ?? []
        return drained.map { VernamHealthEvent(kind: "\($0.kind)", detail: $0.detail) }
    }

    /// Continue after a halt; the session stays below grade 0.
    public func resetHalt() throws {
        try use { try $0.resetHalt() }
    }

    /// Moves `byteCount` ready bytes into `VernamEntropyHub` for the transfer. Without `mix`
    /// the pad is grade 0 and this fails if any health test failed; with it, grade 1.
    /// Throws `Ledger` when the frame ledger fails.
    public func moveToHub(byteCount: UInt64, mixWithSystemGenerator mix: Bool) throws {
        let source = try use { try $0.takePadSource(len: byteCount, mixWithCsprng: mix) }
        VernamEntropyHub.shared.put(source)
    }
}
