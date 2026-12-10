//
// Copyright 2026 Vernam contributors
// SPDX-License-Identifier: AGPL-3.0-only
//

import AVFoundation
import CoreGraphics
import Foundation
import VernamFfi

/// The front camera for an optical transfer (SPEC-v0 5.13): both phones face each other, each
/// screen in front of the other camera. Frames go to the FFI as NV12 full range (`420f`),
/// copied out of the pixel buffer and dropped after the call. Nothing is written to disk.
final class VernamOpticalCamera: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    enum CameraError: Error, CustomStringConvertible {
        case unavailable(String)

        var description: String {
            switch self {
            case .unavailable(let why):
                return String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_TRANSFER_OPTICAL_NO_CAMERA_FORMAT", comment: "Optical pad transfer error when the front camera cannot start. Embeds a technical reason in English."), why)
            }
        }
    }

    let session = AVCaptureSession()
    private let output = AVCaptureVideoDataOutput()
    private let queue = DispatchQueue(label: "chat.vernam.optical.camera", qos: .userInitiated)
    private let onFrame: (OpticalCameraFrame) -> Void

    init(onFrame: @escaping (OpticalCameraFrame) -> Void) {
        self.onFrame = onFrame
        super.init()
    }

    /// Blocking (AVCaptureSession start): call off the main thread.
    func start(preset: AVCaptureSession.Preset) throws {
        if AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
            let asked = DispatchSemaphore(value: 0)
            AVCaptureDevice.requestAccess(for: .video) { _ in asked.signal() }
            asked.wait()
        }
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
            throw CameraError.unavailable("camera access is off (Settings > Vernam > Camera)")
        }
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front) else {
            throw CameraError.unavailable("no front camera")
        }
        session.beginConfiguration()
        do {
            try configure(device, preset: preset)
        } catch {
            session.commitConfiguration()
            throw error
        }
        session.commitConfiguration()
        session.startRunning()
    }

    private func configure(_ device: AVCaptureDevice, preset: AVCaptureSession.Preset) throws {
        session.sessionPreset = session.canSetSessionPreset(preset) ? preset : .high
        let input: AVCaptureDeviceInput
        do {
            input = try AVCaptureDeviceInput(device: device)
        } catch {
            throw CameraError.unavailable("\(error)")
        }
        guard session.canAddInput(input) else { throw CameraError.unavailable("cannot add the camera input") }
        session.addInput(input)
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: queue)
        guard session.canAddOutput(output) else { throw CameraError.unavailable("cannot add the video output") }
        session.addOutput(output)
        // A camera that looks at a screen sees it the right way round: no mirroring.
        if let connection = output.connection(with: .video), connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = false
        }
    }

    func stop() {
        output.setSampleBufferDelegate(nil, queue: nil)
        queue.async { [session] in
            if session.isRunning { session.stopRunning() }
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer), let frame = Self.frame(pixelBuffer) else { return }
        onFrame(frame)
    }

    /// NV12 (`420f` or `420v`) or BGRA pixels as an `OpticalCameraFrame`, copied.
    static func frame(_ pb: CVPixelBuffer) -> OpticalCameraFrame? {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let format = CVPixelBufferGetPixelFormatType(pb)
        let width = UInt32(CVPixelBufferGetWidth(pb))
        let height = UInt32(CVPixelBufferGetHeight(pb))
        switch format {
        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange:
            guard CVPixelBufferGetPlaneCount(pb) == 2,
                  let y = CVPixelBufferGetBaseAddressOfPlane(pb, 0),
                  let uv = CVPixelBufferGetBaseAddressOfPlane(pb, 1)
            else { return nil }
            let yStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
            let uvStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
            let yRows = CVPixelBufferGetHeightOfPlane(pb, 0)
            let uvRows = CVPixelBufferGetHeightOfPlane(pb, 1)
            return OpticalCameraFrame(
                width: width,
                height: height,
                format: .nv12,
                plane0: Data(bytes: y, count: yStride * yRows),
                stride0: UInt32(yStride),
                plane1: Data(bytes: uv, count: uvStride * uvRows),
                plane2: Data(),
                uvStride: UInt32(uvStride),
                uvPixelStride: 2,
                fullRange: format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            )
        case kCVPixelFormatType_32BGRA:
            guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
            let stride = CVPixelBufferGetBytesPerRow(pb)
            return OpticalCameraFrame(
                width: width,
                height: height,
                format: .bgra,
                plane0: Data(bytes: base, count: stride * Int(height)),
                stride0: UInt32(stride),
                plane1: Data(),
                plane2: Data(),
                uvStride: 0,
                uvPixelStride: 1,
                fullRange: true,
            )
        default:
            return nil
        }
    }
}

/// Runs one optical transfer (SPEC-v0 5.13) for `VernamTransferViewController`. Made by
/// `VernamTransferSession.makeOpticalDriver`; the screen sees no FFI type.
///
/// Sender: a new frame from `OpticalSender.nextFrame` every `frameInterval` (each data frame is
/// shown once and never repeated), and the front camera reads the receiver's control frames.
/// Receiver: the front camera feeds `OpticalReceiver.onCameraFrame`, and every
/// `controlInterval` a new control frame (hello, acknowledgement, done) goes on the screen.
/// Each `controlFrame` call commits an acknowledgement, so every frame it returns is shown.
/// All FFI calls run on one serial queue; a camera frame that arrives while it is busy is
/// dropped.
public final class VernamOpticalDriver: @unchecked Sendable {
    /// A frame for the screen, already an image. `width`/`height` in pixels.
    public struct Frame {
        public let image: CGImage
        public let width: UInt32
        public let height: UInt32
    }

    /// Progress for the small status line.
    public struct Progress {
        /// The phones are still looking for each other (no pairing yet).
        public let pairing: Bool
        public let framesConfirmed: UInt64
        public let targetFrames: UInt64
        public let framesLost: UInt64
    }

    enum Role {
        case sender(OpticalSender)
        case receiver(OpticalReceiver)
    }

    /// Two camera frames (30 fps) per shown data frame, so one is read without tearing.
    public static let frameInterval: TimeInterval = 0.1
    static let controlInterval: TimeInterval = 0.25
    /// How long a complete receiver keeps showing its DONE frame.
    static let doneGrace: TimeInterval = 4

    let role: Role
    private let sidePx: UInt32
    private let ffiQueue = DispatchQueue(label: "chat.vernam.optical.ffi", qos: .userInitiated)
    private let lock = NSLock()
    private var cameraBusy = false
    private var frameBusy = false
    private var stopped = false
    private var completing = false
    private var timer: DispatchSourceTimer?
    private lazy var camera = VernamOpticalCamera { [weak self] frame in self?.cameraFrame(frame) }

    /// Main queue. A frame to show, at most `sidePx` square.
    public var onImage: ((Frame) -> Void)?
    /// Main queue. Progress after each FFI step.
    public var onProgress: ((Progress) -> Void)?
    /// Main queue, once. Both hashes matched: call `VernamTransferSession.finishOptical`.
    public var onComplete: (() -> Void)?
    /// Main queue, once.
    public var onFailure: ((Error) -> Void)?

    init(role: Role, sidePx: UInt32) {
        self.role = role
        self.sidePx = sidePx
    }

    public func start() {
        ffiQueue.async {
            do {
                switch self.role {
                case .sender: try self.camera.start(preset: .hd1280x720)
                case .receiver: try self.camera.start(preset: .hd1920x1080)
                }
            } catch {
                self.fail(error)
                return
            }
            self.startTimer()
        }
    }

    /// Stops the camera and the timer. Safe to call twice; no callback runs after it.
    public func stop() {
        lock.lock()
        let wasStopped = stopped
        stopped = true
        let timer = self.timer
        self.timer = nil
        lock.unlock()
        guard !wasStopped else { return }
        timer?.cancel()
        camera.stop()
    }

    private var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    private func startTimer() {
        let interval: TimeInterval
        switch role {
        case .sender: interval = Self.frameInterval
        case .receiver: interval = Self.controlInterval
        }
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated))
        timer.schedule(deadline: .now(), repeating: interval, leeway: .milliseconds(5))
        timer.setEventHandler { [weak self] in self?.tick() }
        lock.lock()
        if stopped {
            lock.unlock()
            return
        }
        self.timer = timer
        lock.unlock()
        timer.resume()
    }

    /// The next frame for the screen (sender: data, receiver: control).
    private func tick() {
        lock.lock()
        if stopped || frameBusy {
            lock.unlock()
            return
        }
        frameBusy = true
        lock.unlock()
        ffiQueue.async {
            defer {
                self.lock.lock()
                self.frameBusy = false
                self.lock.unlock()
            }
            guard !self.isStopped else { return }
            do {
                let image: OpticalImage?
                switch self.role {
                case .sender(let sender): image = try sender.nextFrame(sidePx: self.sidePx)
                case .receiver(let receiver): image = try receiver.controlFrame(sidePx: self.sidePx)
                }
                if let image, let cg = Self.cgImage(image) {
                    let frame = Frame(image: cg, width: image.width, height: image.height)
                    DispatchQueue.main.async {
                        guard !self.isStopped else { return }
                        self.onImage?(frame)
                    }
                }
                try self.report()
            } catch {
                self.fail(error)
            }
        }
    }

    private func cameraFrame(_ frame: OpticalCameraFrame) {
        lock.lock()
        if stopped || cameraBusy {
            lock.unlock()
            return
        }
        cameraBusy = true
        lock.unlock()
        ffiQueue.async {
            defer {
                self.lock.lock()
                self.cameraBusy = false
                self.lock.unlock()
            }
            guard !self.isStopped else { return }
            do {
                switch self.role {
                case .sender(let sender): _ = try sender.onCameraFrame(frame: frame)
                case .receiver(let receiver): _ = try receiver.onCameraFrame(frame: frame)
                }
                try self.report()
            } catch {
                self.fail(error)
            }
        }
    }

    /// On `ffiQueue`.
    private func report() throws {
        let status: OpticalStatus
        switch role {
        case .sender(let sender): status = try sender.status()
        case .receiver(let receiver): status = try receiver.status()
        }
        if status.phase == .failed {
            fail(VernamTransferFailure.transfer(OWSLocalizedString("VERNAM_TRANSFER_OPTICAL_FAILED", comment: "Optical pad transfer error when the transfer stopped (the hashes differ, or a side gave up).")))
            return
        }
        let progress = Progress(pairing: status.phase == .pairing, framesConfirmed: status.framesConfirmed, targetFrames: status.targetFrames, framesLost: status.framesLost)
        DispatchQueue.main.async {
            guard !self.isStopped else { return }
            self.onProgress?(progress)
        }
        guard status.phase == .complete else { return }
        lock.lock()
        let first = !completing
        completing = true
        lock.unlock()
        guard first else { return }
        switch role {
        case .sender:
            // The sender is complete only after it read the receiver's DONE.
            stop()
            DispatchQueue.main.async { self.onComplete?() }
        case .receiver:
            // The receiver's control frame now carries DONE: keep showing it for a while, so
            // the sender's camera reads it, then stop.
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + Self.doneGrace) {
                guard !self.isStopped else { return }
                self.stop()
                DispatchQueue.main.async { self.onComplete?() }
            }
        }
    }

    private func fail(_ error: Error) {
        guard !isStopped else { return }
        stop()
        DispatchQueue.main.async { self.onFailure?(error) }
    }
}

extension VernamOpticalDriver {
    /// An `OpticalImage` (RGBA) as a `CGImage`, for a layer scaled nearest-neighbour.
    static func cgImage(_ image: OpticalImage) -> CGImage? {
        let width = Int(image.width)
        let height = Int(image.height)
        guard width > 0, height > 0, image.rgba.count >= width * height * 4,
              let provider = CGDataProvider(data: image.rgba as CFData)
        else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent,
        )
    }
}
