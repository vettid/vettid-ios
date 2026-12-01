import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import VettIDCalls
@preconcurrency import WebRTC

// What feeds this device's video sender (VAULT-MESSAGING 0.98.0 §10.10 "Video frames": a camera that is turned off keeps the track
// enabled and sends black frames, so a frame cryptor is never disabled). The track is fed by the camera when it is on, and by
// black frames of the app's own when it is not: the camera is off, not allowed, or the app is not in the foreground.

/// The phone's camera as the feed uses it, behind a protocol so that the tests (which run on a machine with a camera that must
/// not be opened) feed a synthetic picture.
protocol CameraCapturing: AnyObject, Sendable {
    /// Starts delivering frames of the camera at [position] to [sink] (or switches to it, if one is running). [completion] says
    /// which camera is in use (the other one if the phone has none at [position]), or nil if none could be started.
    func start(_ position: CameraPosition, sink: any RTCVideoCapturerDelegate, completion: @escaping @Sendable (CameraPosition?) -> Void)

    /// Stops delivering frames.
    func stop()
}

/// ``CameraCapturing`` on the stack's `RTCCameraVideoCapturer`: 1280 × 720 at up to 30 frames a second if the camera has it, else the
/// closest format (chosen; not in the spec). The app asks for the permission before this is ever used.
final class DeviceCamera: CameraCapturing, @unchecked Sendable {
    private let lock = NSLock()
    private var capturer: RTCCameraVideoCapturer?
    /// Starts and stops run one after the other, each only when the one before has completed: the stack's capture session starts
    /// and stops asynchronously, and a start that came before an earlier stop was done would have two sessions at once.
    /// This relies on the stack calling the completion handler of `startCapture` and `stopCapture` every time, which it does
    /// (also on an error); a handler that never came would hold every later step back.
    private let steps = DispatchQueue(label: "org.vettid.call-camera")

    func start(_ position: CameraPosition, sink: any RTCVideoCapturerDelegate, completion: @escaping @Sendable (CameraPosition?) -> Void) {
        step { [self] done in
            let devices = RTCCameraVideoCapturer.captureDevices()
            let wanted: AVCaptureDevice.Position = position == .front ? .front : .back
            let device = devices.first { $0.position == wanted } ?? devices.first { $0.position != .unspecified } ?? devices.first
            guard let device, let format = Self.format(of: device) else {
                completion(nil)
                return done()
            }
            let actual: CameraPosition = device.position == .back ? .rear : .front
            let fps = Int(min(Double(LocalVideoFeed.cameraFps), format.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 15))
            let made = lock.withLock { () -> RTCCameraVideoCapturer in
                if let capturer { return capturer }
                let new = RTCCameraVideoCapturer(delegate: sink)
                capturer = new
                return new
            }
            made.startCapture(with: device, format: format, fps: max(fps, 1)) { error in
                completion(error == nil ? actual : nil)
                done()
            }
        }
    }

    func stop() {
        step { [self] done in
            let held = lock.withLock { () -> RTCCameraVideoCapturer? in
                defer { capturer = nil }
                return capturer
            }
            guard let held else { return done() }
            held.stopCapture { done() }
        }
    }

    /// Runs [body] when the steps before it are done; [body] calls its argument when its own work has completed.
    private func step(_ body: @escaping @Sendable (_ done: @escaping @Sendable () -> Void) -> Void) {
        let queue = steps
        queue.async {
            queue.suspend()
            body { queue.resume() }
        }
    }

    /// The format whose size is closest to the feed's, preferring the larger on a tie.
    private static func format(of device: AVCaptureDevice) -> AVCaptureDevice.Format? {
        RTCCameraVideoCapturer.supportedFormats(for: device).min { a, b in
            func distance(_ f: AVCaptureDevice.Format) -> Int {
                let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
                return abs(Int(d.width) - LocalVideoFeed.width) + abs(Int(d.height) - LocalVideoFeed.height)
            }
            return distance(a) < distance(b)
        }
    }
}

/// The source of the video sender and what feeds it. Everything here runs on ``WebRtcRuntime/queue``, except the black frames'
/// own timer (which only pushes frames into the source).
final class LocalVideoFeed: @unchecked Sendable {
    static let width = 1280
    static let height = 720
    static let cameraFps = 30
    /// Black frames, at low rate and the camera's size (chosen; not in the spec): enough for the encoder to keep a picture and for
    /// the other side to see a black one, little to encrypt and send.
    static let blackFps = 5

    private let camera: any CameraCapturing
    private let report: @Sendable (CameraPosition) -> Void
    private(set) var source: RTCVideoSource?
    private var capturer: RTCVideoCapturer?
    private var timer: DispatchSourceTimer?
    private var blackBuffer: CVPixelBuffer?
    private let timerQueue = DispatchQueue(label: "org.vettid.call-black-frames")

    /// The member's camera switch.
    private(set) var wantCamera = false
    /// A video section is negotiated: the camera may run.
    private(set) var live = false
    /// A video track exists, so something is to be fed into it.
    private(set) var present = false
    private(set) var appActive = true
    /// Held back for the key confirmation: no camera yet (black frames are not the member's picture).
    private(set) var held = false
    private(set) var position = CameraPosition.front
    private var capturing = false
    private var starting = false
    private var epoch = 0

    init(camera: any CameraCapturing, report: @escaping @Sendable (CameraPosition) -> Void) {
        self.camera = camera
        self.report = report
    }

    /// The source of this call's video tracks, made once.
    func makeSource(_ factory: RTCPeerConnectionFactory) -> RTCVideoSource {
        if let source { return source }
        let made = factory.videoSource()
        made.adaptOutputFormat(toWidth: Int32(Self.width), height: Int32(Self.height), fps: Int32(Self.cameraFps))
        source = made
        capturer = RTCVideoCapturer(delegate: made)
        return made
    }

    func setWantCamera(_ on: Bool) { change { wantCamera = on } }
    func setLive(_ on: Bool) { change { live = on } }
    func setPresent(_ on: Bool) { change { present = on } }
    func setAppActive(_ on: Bool) { change { appActive = on } }
    func setHeld(_ on: Bool) { change { held = on } }

    /// The camera at [new]: a running camera switches without an update (the source changes, not the call's media).
    func setPosition(_ new: CameraPosition) {
        dispatchPrecondition(condition: .onQueue(WebRtcRuntime.queue))
        position = new
        if capturing || starting { startCamera() }
    }

    func stop() {
        dispatchPrecondition(condition: .onQueue(WebRtcRuntime.queue))
        epoch += 1
        camera.stop()
        capturing = false
        starting = false
        stopBlack()
        source = nil
        capturer = nil
    }

    private func change(_ body: () -> Void) {
        dispatchPrecondition(condition: .onQueue(WebRtcRuntime.queue))
        body()
        reconcile()
    }

    private func reconcile() {
        guard source != nil else { return }
        let wanted = wantCamera && live && appActive && !held
        if wanted, !capturing, !starting {
            startCamera()
        } else if !wanted, capturing || starting {
            epoch += 1
            camera.stop()
            capturing = false
            starting = false
        }
        updateBlack()
    }

    private func startCamera() {
        guard let source else { return }
        epoch += 1
        let mine = epoch
        starting = true
        camera.start(position, sink: source) { [weak self] actual in
            WebRtcRuntime.queue.async {
                guard let self, mine == self.epoch else { return }
                self.starting = false
                self.capturing = actual != nil
                if let actual {
                    self.position = actual
                    self.report(actual)
                }
                self.updateBlack()
            }
        }
    }

    // MARK: black frames

    private func updateBlack() {
        if present, !capturing { startBlack() } else { stopBlack() }
    }

    private func startBlack() {
        guard timer == nil, let source, let capturer, let buffer = blackBuffer ?? Self.makeBlackBuffer() else { return }
        blackBuffer = buffer
        let wrapped = RTCCVPixelBuffer(pixelBuffer: buffer)
        let made = DispatchSource.makeTimerSource(queue: timerQueue)
        made.schedule(deadline: .now(), repeating: .milliseconds(1000 / Self.blackFps))
        let sink = UncheckedSink(source: source, capturer: capturer, buffer: wrapped)
        made.setEventHandler { sink.push() }
        timer = made
        made.resume()
    }

    private func stopBlack() {
        timer?.cancel()
        timer = nil
    }

    /// A black picture: NV12, video range (luma 16, chroma 128), at the camera's size.
    private static func makeBlackBuffer() -> CVPixelBuffer? {
        var made: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
        guard CVPixelBufferCreate(
            kCFAllocatorDefault, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attributes, &made
        ) == kCVReturnSuccess, let buffer = made else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        for (plane, value) in [(0, UInt8(16)), (1, UInt8(128))] {
            guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane) else { return nil }
            memset(base, Int32(value), CVPixelBufferGetBytesPerRowOfPlane(buffer, plane) * CVPixelBufferGetHeightOfPlane(buffer, plane))
        }
        return buffer
    }
}

/// What the black frames' timer pushes: the stack's source and capturer take frames from any thread.
private final class UncheckedSink: @unchecked Sendable {
    let source: RTCVideoSource
    let capturer: RTCVideoCapturer
    let buffer: RTCCVPixelBuffer

    init(source: RTCVideoSource, capturer: RTCVideoCapturer, buffer: RTCCVPixelBuffer) {
        self.source = source
        self.capturer = capturer
        self.buffer = buffer
    }

    func push() {
        let frame = RTCVideoFrame(buffer: buffer, rotation: ._0, timeStampNs: Int64(DispatchTime.now().uptimeNanoseconds))
        source.capturer(capturer, didCapture: frame)
    }
}
