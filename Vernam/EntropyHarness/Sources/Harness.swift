//
// Copyright 2026 Vernam contributors
// SPDX-License-Identifier: AGPL-3.0-only
//

// VERNAM: test harness only. Runs face-down mode by itself, with the same steps and settings as
// VernamEntropyViewController: brightness check, calibration (4 screen levels x 6 frames), then
// collection to the target size. Prints every step to stdout (read it with
// `devicectl device process launch --console`) and writes result.txt in Documents. The pad bytes
// stay in Rust and are dropped at the end: nothing here makes a pad.
//
// Launch arguments: -mode faceDown|lit  -iso 400  -exp 0.0333  -mib 16  -crop 1536  -delay 0  -dump 0  -out 0  -restart 0  -ledger 1
//
// -ledger 1 (default) keeps the frame ledger in Documents/frames.vledger across runs: frames from an
// earlier run are refused as replayed. -ledger 0 uses a fresh temp ledger, for repeated runs on the
// same frames. A full output buffer is drained (the bytes are dropped) so a long run goes on.

import AVFoundation
import SignalServiceKit
import UIKit

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        let w = UIWindow(frame: UIScreen.main.bounds)
        w.rootViewController = HarnessViewController()
        w.makeKeyAndVisible()
        window = w
        return true
    }
}

final class HarnessViewController: UIViewController {
    private let camera = VernamRawCamera()
    private let ffiQueue = DispatchQueue(label: "chat.vernam.harness.ffi", qos: .userInitiated)
    private let label = UILabel()
    private var lines: [String] = []
    private let started = Date()

    private let args = UserDefaults.standard
    private var faceDown: Bool { (args.string(forKey: "mode") ?? "faceDown") == "faceDown" }
    private var iso: Float { args.object(forKey: "iso") != nil ? args.float(forKey: "iso") : 400 }
    private var exposure: Double { args.object(forKey: "exp") != nil ? args.double(forKey: "exp") : 1.0 / 30 }
    private var targetBytes: UInt64 { UInt64(args.object(forKey: "mib") != nil ? args.integer(forKey: "mib") : 16) << 20 }
    private var crop: Int { args.object(forKey: "crop") != nil ? args.integer(forKey: "crop") : 1536 }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .white
        label.numberOfLines = 0
        label.font = .monospacedSystemFont(ofSize: 9, weight: .regular)
        label.textColor = UIColor(white: 0.75, alpha: 1)
        label.frame = view.bounds.insetBy(dx: 8, dy: 40)
        label.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(label)
        Task { await run() }
    }

    private func log(_ s: String) {
        let t = String(format: "[%7.1f s] ", Date().timeIntervalSince(started))
        print(t + s)
        fflush(stdout)
        lines.append(t + s)
        label.text = lines.suffix(40).joined(separator: "\n")
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("result.txt")
        try? lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    private var documents: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }

    /// -restart N: the SP 800-90B section 3.1.4 restart data. Each restart makes a new capture
    /// session (the camera powers down between restarts), locks the same exposure, takes the
    /// first frame pair and appends 1000 symbols to Documents/restart.bin: the red-plane
    /// difference b - a, low 8 bits, at the first 1000 red sites of the crop in row-major order.
    /// One row of the 1000 x 1000 matrix per restart. This is the raw low 8 bits of b - a as used
    /// for the 90B tests, not necessarily the core's quantized symbol: the core divides by the
    /// calibrated gain step and rounds, which is about 14.26 DN on the iPhone, not 1 DN.
    private func restartTest(_ device: AVCaptureDevice, count: Int) async {
        let url = documents.appendingPathComponent("restart.bin")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        guard let out = try? FileHandle(forWritingTo: url) else {
            log("FAIL cannot open restart.bin")
            return
        }
        defer { try? out.close() }
        if faceDown { UIScreen.main.brightness = 1 }
        log("restart test: \(count) restarts, 1000 symbols each, to restart.bin")
        let start = Date()
        var failures = 0
        var done = 0
        while done < count {
            let cam = VernamRawCamera()
            do {
                let t0 = Date()
                try cam.configure(device)
                let requested = try await cam.lockExposure(seconds: exposure, iso: iso)
                let a = try cam.frame(from: try await cam.capture(), cropSide: crop, requested: requested)
                let b = try cam.frame(from: try await cam.capture(), cropSide: crop, requested: requested)
                cam.stop()
                let (row, mean) = Self.restartRow(a, b)
                out.write(row)
                done += 1
                if done % 50 == 0 || done == 1 {
                    log(String(format: "restart %d: first pair in %.2f s, red mean %.1f DN above black, black %d", done, Date().timeIntervalSince(t0), mean, a.blackLevel))
                }
            } catch {
                cam.stop()
                failures += 1
                log("restart \(done + 1) error: \(error)")
                if failures > 20 {
                    log("FAIL too many restart errors")
                    return
                }
            }
        }
        log(String(format: "restart test DONE: %d rows in %.1f s, %d errors (restart.bin)", done, Date().timeIntervalSince(start), failures))
    }

    /// The first 1000 red-site symbols of a pair, and frame a's red mean above black.
    private static func restartRow(_ a: VernamRawFrame, _ b: VernamRawFrame) -> (Data, Double) {
        let (ry, rx): (Int, Int) = {
            switch a.cfa {
            case .rggb: return (0, 0)
            case .grbg: return (0, 1)
            case .gbrg: return (1, 0)
            case .bggr: return (1, 1)
            }
        }()
        let w = Int(a.width), h = Int(a.height), stride = Int(a.rowStride)
        func px(_ d: Data, _ y: Int, _ x: Int) -> Int {
            let i = y * stride + x * 2
            return Int(d[d.startIndex + i]) | Int(d[d.startIndex + i + 1]) << 8
        }
        var row = Data(capacity: 1000)
        var sum = 0.0
        var y = ry
        outer: while y < h {
            var x = rx
            while x < w {
                let va = px(a.data, y, x), vb = px(b.data, y, x)
                row.append(UInt8(truncatingIfNeeded: vb - va))
                sum += Double(va - Int(a.blackLevel))
                if row.count == 1000 { break outer }
                x += 2
            }
            y += 2
        }
        return (row, sum / Double(row.count))
    }

    private func onFFI<T>(_ body: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { c in
            ffiQueue.async { c.resume(with: Result { try body() }) }
        }
    }

    private func frame() async throws -> VernamRawFrame {
        let requested = try await camera.lockExposure(seconds: exposure, iso: iso)
        let photo = try await camera.capture()
        return try camera.frame(from: photo, cropSide: crop, requested: requested)
    }

    private func report(_ r: VernamEntropyReport, _ tag: String) {
        log(String(format: "%@: ready %.2f MiB, frames %llu, pairs %llu, passed %llu, dropped %llu (failed %llu, rolled back %llu, partial %llu, extract %llu), failures %llu, 90B alarms %llu (bound %.2f), model alarms %llu (bound %.2f), reuse alarms %llu (bound %.2f), grade %@, halted %@, min k %.0f, union eps 2^%.1f, delta 2^-%u, seed %@",
                   tag, Double(r.bytesAvailable) / 1_048_576, r.frames, r.pairs, r.blocksPassed, r.blocksDropped,
                   r.droppedFailed, r.droppedRolledBack, r.droppedPartial, r.droppedExtract, r.failures,
                   r.alarms90b, r.alarms90bExpected, r.modelAlarms, r.modelAlarmsExpected, r.reuseAlarms, r.reuseAlarmsExpected,
                   r.grade.map { "\($0)" } ?? "-", r.halted ? "yes" : "no", r.minK, r.unionEpsLog2, r.deltaLog2, r.seedId))
    }

    private func run() async {
        UIApplication.shared.isIdleTimerDisabled = true
        defer { UIApplication.shared.isIdleTimerDisabled = false }
        log("device \(UIDevice.current.model) iOS \(UIDevice.current.systemVersion); mode \(faceDown ? "faceDown" : "lit"), ISO \(iso), exposure \(exposure) s, crop \(crop), target \(targetBytes >> 20) MiB")
        guard await AVCaptureDevice.requestAccess(for: .video) else {
            log("FAIL camera permission denied")
            return
        }
        let delay = args.object(forKey: "delay") != nil ? args.integer(forKey: "delay") : 0
        if delay > 0 {
            log("camera allowed; starting in \(delay) s (lay the phone face down on white paper now)")
            try? await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000_000)
        }
        guard let device = VernamRawCamera.wideCamera(front: faceDown) else {
            log("FAIL no camera")
            return
        }
        let restarts = args.integer(forKey: "restart")
        if restarts > 0 {
            await restartTest(device, count: restarts)
            UIScreen.main.brightness = 0.5
            return
        }
        do {
            try camera.configure(device)
            log("camera \(device.localizedName) \(device.uniqueID): Bayer RAW \(camera.cfa.rawValue), ISO \(camera.isoRange), exposure \(camera.exposureRange)")

            // Brightness at each calibration level.
            let levels = 4, perLevel = 6
            for level in 0..<levels {
                if faceDown { UIScreen.main.brightness = CGFloat(level + 1) / CGFloat(levels) }
                try await Task.sleep(nanoseconds: 1_500_000_000)
                let f = try await frame()
                let b = VernamRawCamera.brightness(of: f)
                log(String(format: "level %d: %dx%d %@ black %d white %d, mean %.1f DN above black, clipped %.2f%%", level + 1, f.width, f.height, f.cfa.rawValue, f.blackLevel, f.whiteLevel, b.meanAboveBlack, b.clipped * 100))
            }

            let key = "harness-\(device.uniqueID)-iso\(Int(iso))-exp\(Int((exposure * 1e6).rounded()))us-crop\(crop)"
            let run = VernamCalibrationRun(key: key, device: "\(UIDevice.current.model) \(device.localizedName)")
            let calStart = Date()
            for level in 0..<levels {
                if faceDown { UIScreen.main.brightness = CGFloat(level + 1) / CGFloat(levels) }
                try await Task.sleep(nanoseconds: 1_500_000_000)
                for _ in 0..<perLevel {
                    let f = try await frame()
                    try await onFFI { try run.addFrame(level: UInt32(level), frame: f) }
                }
                log("calibration level \(level + 1) done")
            }
            let info = try await onFFI { try run.finish() }
            log(String(format: "calibration OK in %.1f s: clean %@, gain step %.3f DN, read noise %.2f e-, signal %.0f-%.0f DN, bound %.2f bits/sample, %llu masked", Date().timeIntervalSince(calStart), info.cleanPhases.map { $0 ? "1" : "0" }.joined(), info.gainStep, info.readNoiseE, info.signalMin, info.signalMax, info.hBound, info.maskedPixels))

            let ledgerURL: URL
            if args.object(forKey: "ledger") != nil, !args.bool(forKey: "ledger") {
                ledgerURL = FileManager.default.temporaryDirectory.appendingPathComponent("harness-\(UUID().uuidString).vledger")
            } else {
                ledgerURL = documents.appendingPathComponent("frames.vledger")
            }
            log("frame ledger \(ledgerURL.path)")
            // The real session cannot hand bytes to Swift: give it room for the target, so it never fills.
            let session: HarnessSession = args.bool(forKey: "out")
                ? try VernamHarnessOutputSession(calibrationKey: key, ledgerURL: ledgerURL)
                : try VernamEntropySession(calibrationKey: key, ledgerURL: ledgerURL, maxBufferedBytes: max(targetBytes + (16 << 20), VernamEntropySession.maxBufferedBytes))
            if faceDown { UIScreen.main.brightness = 1 }
            try await Task.sleep(nanoseconds: 1_000_000_000)
            let collectStart = Date()
            var n = 0
            var errors = 0
            var pulled: UInt64 = 0
            var outFile: FileHandle?
            if args.bool(forKey: "out") {
                let url = documents.appendingPathComponent("out.bin")
                FileManager.default.createFile(atPath: url.path, contents: nil)
                outFile = try FileHandle(forWritingTo: url)
            }
            defer { try? outFile?.close() }
            while true {
                do {
                    let f = try await frame()
                    // -dump 1: keep pairs 10, 40, 70 and 100 (frames 2k and 2k+1) for an offline
                    // SP 800-90B check. Test frames only: the run's bytes are dropped anyway.
                    if args.bool(forKey: "dump"), [10, 40, 70, 100].contains(n / 2) {
                        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("pairs", isDirectory: true)
                        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                        let name = "pair\(n / 2)\(n % 2 == 0 ? "a" : "b")"
                        try? f.data.write(to: dir.appendingPathComponent(name + ".u16"))
                        try? "\(f.width) \(f.height) \(f.rowStride) \(f.cfa.rawValue) \(f.blackLevel) \(f.whiteLevel) \(f.iso) \(f.exposureNs)\n".write(to: dir.appendingPathComponent(name + ".txt"), atomically: true, encoding: .utf8)
                    }
                    _ = try await onFFI { try session.feed(f) }
                    // -out 1: append the extractor output to Documents/out.bin for PractRand.
                    // Test bytes only: never a pad.
                    if let out = outFile {
                        let bytes = try await onFFI { try session.pullBytes() }
                        out.write(bytes)
                        pulled += UInt64(bytes.count)
                    }
                } catch let failure as VernamEntropyFailure where failure.isBufferFull {
                    // Drain and drop the bytes, then go on. Test bytes only: never a pad.
                    let bytes = try await onFFI { try session.pullBytes() }
                    if let out = outFile { out.write(bytes) }
                    pulled += UInt64(bytes.count)
                    log("buffer full: drained \(bytes.count) bytes")
                } catch let failure as VernamEntropyFailure where failure.isLedger {
                    log("FAIL frame ledger: \(failure)")
                    break
                } catch {
                    errors += 1
                    log("frame error: \(error)")
                }
                for e in session.events() { log("event \(e.kind): \(e.detail)") }
                n += 1
                let r = try session.report()
                if n % 20 == 0 {
                    report(r, String(format: "t+%.0f s", Date().timeIntervalSince(collectStart)))
                }
                let made = r.bytesAvailable + pulled
                if r.halted || made >= targetBytes || errors > 20 {
                    let secs = Date().timeIntervalSince(collectStart)
                    report(r, "FINAL")
                    log(String(format: "collection %.1f s for %.2f MiB (%.2f MiB written to out.bin): %.2f MiB/min, %.2f frames/s, frame errors %d", secs, Double(made) / 1_048_576, Double(pulled) / 1_048_576, Double(made) / 1_048_576 / secs * 60, Double(r.frames) / secs, errors))
                    break
                }
            }
            log("DONE (the bytes are dropped; nothing was saved as a pad)")
        } catch {
            log("FAIL \(error)")
        }
        UIScreen.main.brightness = 0.5
    }
}

/// The session calls the harness makes. `-out 1` uses the test-only twin, which can pull bytes.
protocol HarnessSession {
    func feed(_ frame: VernamRawFrame) throws -> UInt64
    func report() throws -> VernamEntropyReport
    func events() -> [VernamHealthEvent]
    func pullBytes() throws -> Data
}

extension VernamHarnessOutputSession: HarnessSession {}

extension VernamEntropySession: HarnessSession {
    func pullBytes() throws -> Data { Data() }
}
