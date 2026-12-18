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
    /// which camera is in use (the other one if the phone has none at [position]) and the token of this start, or nil if none could
    /// be started.
    func start(_ position: CameraPosition, sink: any RTCVideoCapturerDelegate, completion: @escaping @Sendable (CameraStarted?) -> Void)

    /// Stops delivering frames.
    func stop()

    /// [handler] is told when the camera has failed while it was running (a capture error, or an interruption that did not end by
    /// itself: ``CameraFailureWatch``), at most once for each start, with the token of the start (``CameraStarted/token``); it is called
    /// on any thread.
    func setFailureHandler(_ handler: @escaping @Sendable (_ token: Int) -> Void)
}

/// A camera that is running: which one, and the token of the start that made it run (a failure is told with it).
struct CameraStarted: Sendable {
    let position: CameraPosition
    let token: Int
}

/// The device and format picked for a start, carried into the handover's closures (the stack's objects are used one step at a time).
private struct ChosenCamera: @unchecked Sendable {
    let device: AVCaptureDevice
    let format: AVCaptureDevice.Format
}

/// The order of a camera start: on a capturer that is running (a switch of cameras) the capture is stopped first and the other
/// device is started when the stop has completed; on a stopped one it is started at once. [started] is told the start's error
/// (nil: it runs). A failed switch therefore leaves the capture stopped, which is what ``LocalVideoFeed`` reports and has black
/// frames sent for.
enum CaptureHandover {
    static func run(
        running: Bool,
        stop: (@escaping @Sendable () -> Void) -> Void,
        start: @escaping @Sendable (@escaping @Sendable (Error?) -> Void) -> Void,
        started: @escaping @Sendable (Error?) -> Void
    ) {
        if running {
            stop { start(started) }
        } else {
            start(started)
        }
    }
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
    private let watch: CameraFailureWatch
    private let failure = Guarded<@Sendable (Int) -> Void>({ _ in })
    private var tokens = 0
    private var observers: [any NSObjectProtocol] = []

    init() {
        let failure = failure
        watch = CameraFailureWatch(
            schedule: { delay, work in
                let cancelled = Guarded(false)
                DispatchQueue.global().asyncAfter(deadline: .now() + delay.inSeconds) {
                    if !cancelled.value { work() }
                }
                return { cancelled.value = true }
            },
            failed: { failure.value($0) }
        )
    }

    func setFailureHandler(_ handler: @escaping @Sendable (_ token: Int) -> Void) { failure.value = handler }

    func start(_ position: CameraPosition, sink: any RTCVideoCapturerDelegate, completion: @escaping @Sendable (CameraStarted?) -> Void) {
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
            var running = false
            let made = lock.withLock { () -> RTCCameraVideoCapturer in
                if let capturer {
                    running = true
                    return capturer
                }
                let new = RTCCameraVideoCapturer(delegate: sink)
                capturer = new
                // A new capturer starts clean: nothing remembered of an earlier one counts.
                watch.disarm()
                observe(new.captureSession)
                return new
            }
            // A switch stops the running capture first, and starts on the other device once that has completed (see ``CaptureHandover``):
            // a second `startCapture` on a running capturer re-wires the session's connections, and on a phone that threw from
            // `-[AVCaptureSession addConnection:]` and ended the app.
            let chosen = ChosenCamera(device: device, format: format)
            CaptureHandover.run(
                running: running,
                stop: { done in made.stopCapture { done() } },
                start: { began in made.startCapture(with: chosen.device, format: chosen.format, fps: max(fps, 1)) { began($0) } }
            ) { [self] error in
                guard error == nil else {
                    watch.disarm()
                    completion(nil)
                    return done()
                }
                let token = lock.withLock { () -> Int in
                    tokens += 1
                    return tokens
                }
                // A session that is interrupted already (another client has the camera as it starts, or as it is switched) is no
                // success to wait for: its grace starts now.
                // The watch is on this start's token before the start is told, and an error it holds from before is reported after: a report
                // always names a start that is known by then.
                watch.arm(token: token, sessionInterrupted: Self.interrupted(made.captureSession)) {
                    completion(CameraStarted(position: actual, token: token))
                }
                done()
            }
        }
    }

    func stop() {
        step { [self] done in
            let (held, seen) = lock.withLock { () -> (RTCCameraVideoCapturer?, [any NSObjectProtocol]) in
                defer {
                    capturer = nil
                    observers = []
                }
                return (capturer, observers)
            }
            for o in seen { NotificationCenter.default.removeObserver(o) }
            // Stopped by the app (or after a failure): nothing of the session counts any more. After the observers are gone, so that
            // none can leave an error behind.
            watch.disarm()
            guard let held else { return done() }
            held.stopCapture { done() }
        }
    }

    private static func interrupted(_ session: AVCaptureSession) -> Bool {
        #if os(iOS)
        session.isInterrupted
        #else
        false
        #endif
    }

    /// What the capture session says of its own trouble, for ``CameraFailureWatch`` (iOS only: the notifications are not on the Mac).
    private func observe(_ session: AVCaptureSession) {
        #if os(iOS)
        let watch = watch
        let center = NotificationCenter.default
        let made = [
            center.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) { note in
                // The media services being reset is recovered from by the capturer itself: an interruption, with the same grace.
                let error = note.userInfo?[AVCaptureSessionErrorKey] as? AVError
                if error?.code == .mediaServicesWereReset { watch.interrupted(.mediaServicesWereReset) } else { watch.runtimeError() }
            },
            center.addObserver(forName: AVCaptureSession.didStartRunningNotification, object: session, queue: nil) { _ in
                watch.interruptionEnded()
            },
            center.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: session, queue: nil) { note in
                let raw = (note.userInfo?[AVCaptureSessionInterruptionReasonKey] as? NSNumber)?.intValue
                switch raw.flatMap(AVCaptureSession.InterruptionReason.init(rawValue:)) {
                case .videoDeviceInUseByAnotherClient: watch.interrupted(.inUseByAnotherClient)
                case .videoDeviceNotAvailableWithMultipleForegroundApps: watch.interrupted(.notAvailableWithMultipleForegroundApps)
                case .videoDeviceNotAvailableDueToSystemPressure: watch.interrupted(.systemPressure)
                default: watch.interrupted(.other)
                }
            },
            center.addObserver(forName: AVCaptureSession.interruptionEndedNotification, object: session, queue: nil) { _ in
                watch.interruptionEnded()
            },
        ]
        observers = made
        #endif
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
    private let failed: @Sendable () -> Void
    /// The token of the last camera start that was told as running (the camera's own), nil while a fresh start is not up yet. A failure
    /// of an older start is stale. Kept when the camera is stopped (by the app's leaving the foreground, say): a failure that lands then
    /// is the camera's own.
    private var lastToken: Int?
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

    /// [failed]: the camera failed (also as the app was leaving the foreground); it has been stopped, black frames flow and the member's
    /// camera switch is off.
    init(camera: any CameraCapturing, report: @escaping @Sendable (CameraPosition) -> Void, failed: @escaping @Sendable () -> Void = {}) {
        self.camera = camera
        self.report = report
        self.failed = failed
        camera.setFailureHandler { [weak self] token in
            WebRtcRuntime.queue.async { self?.cameraFailed(token: token) }
        }
    }

    /// The camera failed (the interruption that comes with the app's leaving the foreground is no failure: ``CameraFailureWatch``; one
    /// that lands as the app leaves is, and is told, so that nothing fails silently). The camera is stopped and the black frames take
    /// over; the member's switch is off until the member turns it on.
    /// [token]: the start of the camera that failed; a failure that is handled after the camera was stopped and started again (the new
    /// start has another token) is not this camera's and changes nothing.
    func cameraFailed(token: Int) {
        dispatchPrecondition(condition: .onQueue(WebRtcRuntime.queue))
        // Tokens only grow: a failure of a start newer than the last one told (a switch whose completion was dropped as stale, in a
        // double switch or a background) is the camera's own; an older one is not.
        guard let last = lastToken, token >= last, source != nil, wantCamera else { return }
        epoch += 1
        camera.stop()
        capturing = false
        starting = false
        wantCamera = false
        updateBlack()
        failed()
    }

    /// A start (or a switch) of the camera failed. A failed switch has stopped the old camera already; the stop here drops the capturer,
    /// so no real frame goes on while the member's switch shows off. It is a camera failure like any other: black frames, the switch off, and it is told.
    private func startFailed() {
        camera.stop()
        capturing = false
        guard wantCamera else { return updateBlack() }
        wantCamera = false
        updateBlack()
        failed()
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
        lastToken = nil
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
        // A fresh start has no token until it is up; a switch of the running camera keeps the one it has (its failures are still its own).
        if !capturing { lastToken = nil }
        camera.start(position, sink: source) { [weak self] started in
            WebRtcRuntime.queue.async {
                guard let self, mine == self.epoch else { return }
                self.starting = false
                guard let started else { return self.startFailed() }
                self.capturing = true
                self.lastToken = started.token
                self.position = started.position
                self.report(started.position)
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
