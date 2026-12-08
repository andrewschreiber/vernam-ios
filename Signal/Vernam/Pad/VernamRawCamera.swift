//
// Copyright 2026 Vernam contributors
// SPDX-License-Identifier: AGPL-3.0-only
//

import AVFoundation
import ImageIO
import SignalServiceKit

/// Bayer RAW capture at fixed ISO and exposure for the camera TRNG (SPEC-v0 4).
///
/// Ported from the research probe `the in-house probe otp-entropy/ios-probe/Sources/Probe.swift`
/// (`RawCamera`, `StepWriter.add`), without its private IOHID temperature code and without any
/// file output: frames live in memory only and are dropped after the FFI copied them.
final class VernamRawCamera: NSObject, AVCapturePhotoCaptureDelegate, @unchecked Sendable {

    enum CameraError: Error, CustomStringConvertible {
        case timeout
        case noBayer(String)
        case noBuffer
        case noCamera(String)
        case noLevels
        case settings(String)

        var description: String {
            switch self {
            case .timeout: return OWSLocalizedString("VERNAM_CAMERA_TIMEOUT", comment: "Camera error when making pad bytes.")
            case .noBayer(let name): return String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_CAMERA_NO_BAYER_FORMAT", comment: "Camera error when making pad bytes. Embeds the camera name."), name)
            case .noBuffer: return OWSLocalizedString("VERNAM_CAMERA_NO_BUFFER", comment: "Camera error when making pad bytes.")
            case .noCamera(let why): return String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_CAMERA_UNAVAILABLE_FORMAT", comment: "Camera error when making pad bytes. Embeds a technical reason in English."), why)
            case .noLevels: return OWSLocalizedString("VERNAM_CAMERA_NO_LEVELS", comment: "Camera error when making pad bytes.")
            case .settings(let why): return String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_CAMERA_SETTINGS_FORMAT", comment: "Camera error when making pad bytes. Embeds a technical reason in English."), why)
            }
        }
    }

    /// One camera that can deliver Bayer RAW.
    struct Choice {
        let device: AVCaptureDevice
        var name: String { device.localizedName }
    }

    let session = AVCaptureSession()
    private let output = AVCapturePhotoOutput()
    private(set) var device: AVCaptureDevice?
    private(set) var rawFormat: OSType = 0
    private(set) var cfa: VernamCFA = .rggb
    /// Black and white level, read once from the first frame's DNG metadata.
    private var levels: (black: UInt16, white: UInt16)?

    private let lock = NSLock()
    private var pending: (id: Int64, continuation: CheckedContinuation<AVCapturePhoto, Error>)?

    static func wideCamera(front: Bool) -> AVCaptureDevice? {
        AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: front ? .front : .back)
    }

    /// Starts the session on `device` and picks its Bayer RAW format.
    func configure(_ device: AVCaptureDevice) throws {
        session.beginConfiguration()
        for input in session.inputs { session.removeInput(input) }
        if session.outputs.isEmpty {
            guard session.canAddOutput(output) else {
                session.commitConfiguration()
                throw CameraError.noCamera("cannot add the photo output")
            }
            session.addOutput(output)
        }
        session.sessionPreset = .photo
        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else {
            session.commitConfiguration()
            throw CameraError.noCamera("cannot add the camera input")
        }
        session.addInput(input)
        session.commitConfiguration()
        self.device = device
        levels = nil
        if !session.isRunning { session.startRunning() }
        let bayer = output.availableRawPhotoPixelFormatTypes.filter { AVCapturePhotoOutput.isBayerRAWPixelFormat($0) }
        guard let format = bayer.first, let pattern = Self.cfa(of: format) else {
            throw CameraError.noBayer(device.localizedName)
        }
        rawFormat = format
        cfa = pattern
        // iOS 15 keeps the preset's default photo size.
        if #available(iOS 16, *),
           let largest = device.activeFormat.supportedMaxPhotoDimensions.max(by: { Int($0.width) * Int($0.height) < Int($1.width) * Int($1.height) })
        {
            output.maxPhotoDimensions = largest
        }
    }

    /// The colour filter from the 14/16-bit Bayer pixel format code.
    static func cfa(of format: OSType) -> VernamCFA? {
        switch format {
        case kCVPixelFormatType_14Bayer_RGGB: return .rggb
        case kCVPixelFormatType_14Bayer_BGGR: return .bggr
        case kCVPixelFormatType_14Bayer_GRBG: return .grbg
        case kCVPixelFormatType_14Bayer_GBRG: return .gbrg
        default: return nil
        }
    }

    var isoRange: ClosedRange<Float> {
        guard let f = device?.activeFormat else { return 100...100 }
        return f.minISO...f.maxISO
    }

    var exposureRange: ClosedRange<Double> {
        guard let f = device?.activeFormat else { return 0.01...0.01 }
        return CMTimeGetSeconds(f.minExposureDuration)...CMTimeGetSeconds(f.maxExposureDuration)
    }

    /// Fixed exposure and ISO, focus locked, clamped to the active format. Polls until the
    /// device reports the values (2 s; the probe found that the completion handler can hang).
    func lockExposure(seconds: Double, iso: Float) async throws -> (seconds: Double, iso: Float) {
        guard let d = device else { throw CameraError.noCamera("not configured") }
        let s = min(max(seconds, exposureRange.lowerBound), exposureRange.upperBound)
        let i = min(max(iso, isoRange.lowerBound), isoRange.upperBound)
        try d.lockForConfiguration()
        if d.isFocusModeSupported(.locked) { d.focusMode = .locked }
        if d.isWhiteBalanceModeSupported(.locked) { d.whiteBalanceMode = .locked }
        d.setExposureModeCustom(duration: CMTimeMakeWithSeconds(s, preferredTimescale: 1_000_000_000), iso: i, completionHandler: nil)
        d.unlockForConfiguration()
        let start = Date()
        while Date().timeIntervalSince(start) < 2 {
            let ds = CMTimeGetSeconds(d.exposureDuration)
            if abs(ds - s) <= max(s * 0.05, 1e-5) && abs(d.iso - i) <= i * 0.05 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        return (CMTimeGetSeconds(d.exposureDuration), d.iso)
    }

    /// One Bayer RAW photo.
    func capture(timeout: TimeInterval = 5) async throws -> AVCapturePhoto {
        let settings = AVCapturePhotoSettings(rawPixelFormatType: rawFormat)
        settings.photoQualityPrioritization = .speed
        if #available(iOS 16, *) {
            settings.maxPhotoDimensions = output.maxPhotoDimensions
        }
        // A collection takes hundreds of photos: no shutter sound where the region allows it
        // (iOS 18; Japan and Korea, for example, report it unsupported).
        if #available(iOS 18, *), output.isShutterSoundSuppressionSupported {
            settings.isShutterSoundSuppressionEnabled = true
        }
        let id = settings.uniqueID
        return try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            pending = (id, continuation)
            lock.unlock()
            output.capturePhoto(with: settings, delegate: self)
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
                self?.finish(id, .failure(CameraError.timeout))
            }
        }
    }

    /// A centred crop of the frame (even offsets keep the CFA phase), with its settings read
    /// from EXIF. The crop is copied out and the photo's buffer is released by the caller.
    /// `requested` is checked against EXIF so a camera that ignored the settings is caught.
    func frame(from photo: AVCapturePhoto, cropSide: Int, requested: (seconds: Double, iso: Float)) throws -> VernamRawFrame {
        guard let pb = photo.pixelBuffer else { throw CameraError.noBuffer }
        let (black, white) = try levelsOnce(photo)
        let exif = photo.metadata[kCGImagePropertyExifDictionary as String] as? [String: Any] ?? [:]
        let exposure = (exif[kCGImagePropertyExifExposureTime as String] as? Double) ?? requested.seconds
        let iso = ((exif[kCGImagePropertyExifISOSpeedRatings as String] as? [Any])?.first as? NSNumber)?.doubleValue ?? Double(requested.iso)
        if abs(exposure - requested.seconds) > max(requested.seconds * 0.05, 1e-5) || abs(iso - Double(requested.iso)) > Double(requested.iso) * 0.05 {
            throw CameraError.settings(String(format: "asked %.4f s ISO %.0f, got %.4f s ISO %.0f", requested.seconds, requested.iso, exposure, iso))
        }

        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let planar = CVPixelBufferIsPlanar(pb)
        let w = planar ? CVPixelBufferGetWidthOfPlane(pb, 0) : CVPixelBufferGetWidth(pb)
        let h = planar ? CVPixelBufferGetHeightOfPlane(pb, 0) : CVPixelBufferGetHeight(pb)
        let bpr = planar ? CVPixelBufferGetBytesPerRowOfPlane(pb, 0) : CVPixelBufferGetBytesPerRow(pb)
        guard let base = planar ? CVPixelBufferGetBaseAddressOfPlane(pb, 0) : CVPixelBufferGetBaseAddress(pb) else {
            throw CameraError.noBuffer
        }
        let side = min(cropSide, min(w, h)) & ~1
        let x0 = ((w - side) / 2) & ~1
        let y0 = ((h - side) / 2) & ~1
        let rowBytes = side * 2
        var data = Data(count: side * rowBytes)
        data.withUnsafeMutableBytes { dst in
            guard let out = dst.baseAddress else { return }
            for y in 0..<side {
                memcpy(out.advanced(by: y * rowBytes), base.advanced(by: (y0 + y) * bpr + x0 * 2), rowBytes)
            }
        }
        return VernamRawFrame(
            width: UInt32(side),
            height: UInt32(side),
            rowStride: UInt32(rowBytes),
            cfa: cfa,
            blackLevel: black,
            whiteLevel: white,
            iso: UInt32(iso.rounded()),
            exposureNs: UInt64((exposure * 1e9).rounded()),
            data: data,
        )
    }

    /// Mean signal above black and the clipped fraction of a sparse sample (the brightness
    /// readout). Reads the frame data only.
    static func brightness(of frame: VernamRawFrame) -> (meanAboveBlack: Double, clipped: Double) {
        var sum = 0.0
        var n = 0.0
        var clipped = 0.0
        let stride = Int(frame.rowStride)
        let ceiling = Double(frame.whiteLevel) * 0.98
        frame.data.withUnsafeBytes { raw in
            for y in Swift.stride(from: 0, to: Int(frame.height), by: 16) {
                for x in Swift.stride(from: 0, to: Int(frame.width), by: 16) {
                    let offset = y * stride + x * 2
                    let v = Double(UInt16(raw[offset]) | (UInt16(raw[offset + 1]) << 8))
                    sum += v
                    n += 1
                    if v >= ceiling { clipped += 1 }
                }
            }
        }
        guard n > 0 else { return (0, 0) }
        return (sum / n - Double(frame.blackLevel), clipped / n)
    }

    /// Black and white level from the DNG metadata (SPEC-v0 4 needs both). Read once per
    /// configuration: they do not change between frames of one camera.
    private func levelsOnce(_ photo: AVCapturePhoto) throws -> (UInt16, UInt16) {
        if let levels { return levels }
        var dng = photo.metadata[kCGImagePropertyDNGDictionary as String] as? [String: Any]
        if dng?[kCGImagePropertyDNGBlackLevel as String] == nil,
           let file = photo.fileDataRepresentation(),
           let source = CGImageSourceCreateWithData(file as CFData, nil),
           let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any]
        {
            dng = props[kCGImagePropertyDNGDictionary as String] as? [String: Any]
        }
        guard
            let black = Self.level(dng?[kCGImagePropertyDNGBlackLevel as String], highest: true),
            let white = Self.level(dng?[kCGImagePropertyDNGWhiteLevel as String], highest: false)
        else {
            throw CameraError.noLevels
        }
        levels = (black, white)
        return (black, white)
    }

    /// A DNG level may be one number or one per CFA cell; black takes the highest
    /// (conservative, one black level for all planes), white the lowest.
    static func level(_ value: Any?, highest: Bool) -> UInt16? {
        let numbers: [Double]
        if let n = value as? NSNumber {
            numbers = [n.doubleValue]
        } else if let list = value as? [NSNumber] {
            numbers = list.map(\.doubleValue)
        } else {
            return nil
        }
        guard let pick = highest ? numbers.max() : numbers.min(), pick >= 0, pick <= Double(UInt16.max) else { return nil }
        return UInt16(pick.rounded())
    }

    private func finish(_ id: Int64, _ result: Result<AVCapturePhoto, Error>) {
        lock.lock()
        guard let p = pending, p.id == id else {
            lock.unlock()
            return
        }
        pending = nil
        lock.unlock()
        p.continuation.resume(with: result)
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        finish(photo.resolvedSettings.uniqueID, error.map { .failure($0) } ?? .success(photo))
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        if let error { finish(resolvedSettings.uniqueID, .failure(error)) }
    }

    func stop() {
        if session.isRunning { session.stopRunning() }
    }
}
