//
// Copyright 2026 Vernam contributors
// SPDX-License-Identifier: AGPL-3.0-only
//

// VERNAM: test harness only. The few SignalServiceKit helpers that VernamEntropy.swift and
// VernamRawCamera.swift call, so the real files compile without Signal.

import Foundation
import VernamFfi

public func OWSLocalizedString(_ key: String, comment: String) -> String { key }

public extension String {
    static func nonPluralLocalizedStringWithFormat(_ format: String, _ arguments: String...) -> String {
        "\(format) \(arguments.joined(separator: " "))"
    }
}

public enum OWSFileSystem {
    @discardableResult
    public static func protectFileOrFolder(atPath path: String, fileProtectionType: FileProtectionType = .completeUntilFirstUserAuthentication) -> Bool {
        (try? FileManager.default.setAttributes([.protectionKey: fileProtectionType], ofItemAtPath: path)) != nil
    }
}

public enum VernamStorage {
    public static var rootDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Vernam", isDirectory: true)
    }

    public static func prepare() throws {
        try FileManager.default.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
    }
}

public enum VernamPadService {
    static func gradeNumber(_ grade: EntropyGrade) -> Int {
        switch grade {
        case .physicalTrng: return 0
        case .trngXorCsprng: return 1
        case .csprngOnly: return 2
        }
    }
}

/// Test-only twin of `VernamEntropySession` for `-out 1`: the same collector, plus
/// `pullBytes` so the harness can write the extractor output to a file for PractRand. The
/// real session has no way to move bytes into Swift, on purpose.
public final class VernamHarnessOutputSession: @unchecked Sendable {
    private let collector: EntropyCollector

    /// `ledgerURL` is the frame ledger file; `maxBufferedBytes` nil is the core's 64 MiB.
    public init(calibrationKey: String, ledgerURL: URL, maxBufferedBytes: UInt64? = nil) throws {
        guard let cal = try VernamCalibrationStore.load(key: calibrationKey) else {
            throw VernamEntropyFailure(EntropyError.Config(reason: "no calibration"))
        }
        do {
            collector = try EntropyCollector(calibration: cal, epsLog2: 64, ledgerPath: ledgerURL.path, maxBufferedBytes: maxBufferedBytes)
        } catch {
            throw VernamEntropyFailure(error)
        }
    }

    /// Throws `BufferFull` (drain with `pullBytes`) and `Ledger` (stop), as `VernamEntropyFailure`.
    public func feed(_ frame: VernamRawFrame) throws -> UInt64 {
        do { return try collector.feed(frame: frame.ffi) } catch { throw VernamEntropyFailure(error) }
    }

    public func pullBytes() throws -> Data {
        do { return try collector.pullBytes(max: UInt64.max) } catch { throw VernamEntropyFailure(error) }
    }

    public func events() -> [VernamHealthEvent] {
        ((try? collector.drainEvents()) ?? []).map { VernamHealthEvent(kind: "\($0.kind)", detail: $0.detail) }
    }

    public func report() throws -> VernamEntropyReport {
        let r = try collector.report()
        return VernamEntropyReport(
            frames: r.frames, pairs: r.pairs, blocksPassed: r.blocksPassed, blocksDropped: r.blocksDropped,
            droppedFailed: r.drops.failed, droppedRolledBack: r.drops.rolledBack, droppedPartial: r.drops.partial,
            droppedExtract: r.drops.extract, failures: r.failures, alarms90b: r.alarms90b,
            alarms90bExpected: r.alarms90bExpected, modelAlarms: r.modelAlarms, modelAlarmsExpected: r.modelAlarmsExpected,
            reuseAlarms: r.reuseAlarms, reuseAlarmsExpected: r.reuseAlarmsExpected,
            lastN: r.lastBlock?.n, lastK: r.lastBlock?.k, lastM: r.lastBlock?.m,
            minK: r.minK, totalM: r.totalM, epsLog2: r.epsLog2, unionEpsLog2: r.unionEpsLog2,
            deltaLog2: r.deltaLog2, seedId: r.seedId,
            bytesAvailable: r.bytesAvailable, bytesOut: r.bytesOut,
            grade: r.grade.map(VernamPadService.gradeNumber), halted: r.halted,
        )
    }
}

/// The harness never hands bytes on: `put` drops the source.
public final class VernamEntropyHub {
    public static let shared = VernamEntropyHub()
    func put(_ new: PadSource) {}
}
