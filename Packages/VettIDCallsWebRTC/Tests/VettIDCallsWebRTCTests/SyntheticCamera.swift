import CoreVideo
import Foundation
import VettIDCalls
@preconcurrency import WebRTC
@testable import VettIDCallsWebRTC

/// A camera that makes a bright picture (luma 200) at 15 frames a second: no hardware, so the tests of a machine that has a camera
/// open none. Counts its starts and stops, and says which position it was last asked for.
final class SyntheticCamera: CameraCapturing, @unchecked Sendable {
    private let lock = NSLock()
    private var timer: DispatchSourceTimer?
    private var capturer: RTCVideoCapturer?
    private var asked: [CameraPosition] = []
    private var stops = 0
    /// Whether the phone has a rear camera: if not, a rear request gets the front one.
    var hasRear = true
    /// The luma of the picture: black is 16.
    static let luma: UInt8 = 200

    private var failure: (@Sendable (Int) -> Void)?
    /// The camera fails at once after it has started, as the device's can (the start's completion is told first).
    var failRightAfterStart = false
    /// While set, a start's completion is held until ``finishHeldStart()`` (a switch that is still starting).
    var holdCompletion = false
    private var heldCompletions: [@Sendable () -> Void] = []
    /// The next start fails (a switch whose configuration cannot be locked): its completion says none, and the camera that was running
    /// goes on, as the stack's does, until it is stopped.
    var failNextStart = false

    func finishHeldStart() {
        let held = lock.withLock { () -> [@Sendable () -> Void] in
            defer { heldCompletions = [] }
            return heldCompletions
        }
        for h in held { h() }
    }
    private var tokens = 0

    func setFailureHandler(_ handler: @escaping @Sendable (Int) -> Void) { lock.withLock { failure = handler } }

    /// The camera fails while it runs (a capture error): the handler of the feed is told, as ``DeviceCamera`` would.
    /// [whileStopped]: tells it although the camera is stopped (a notification that comes late).
    /// [token]: the start it says it is of (the running one by default).
    func fail(whileStopped: Bool = false, token: Int? = nil) {
        let (handler, current) = lock.withLock { (timer != nil || whileStopped ? failure : nil, tokens) }
        handler?(token ?? current)
    }

    /// The token of the last start.
    var lastToken: Int { lock.withLock { tokens } }

    var positions: [CameraPosition] { lock.withLock { asked } }
    var stopCount: Int { lock.withLock { stops } }
    var running: Bool { lock.withLock { timer != nil } }

    func start(_ position: CameraPosition, sink: any RTCVideoCapturerDelegate, completion: @escaping @Sendable (CameraStarted?) -> Void) {
        let actual = position == .rear && !hasRear ? CameraPosition.front : position
        if lock.withLock({ () -> Bool in
            defer { failNextStart = false }
            if failNextStart { asked.append(position) }
            return failNextStart
        }) {
            return completion(nil)
        }
        lock.withLock {
            asked.append(position)
            timer?.cancel()
            let made = RTCVideoCapturer(delegate: sink)
            capturer = made
            let source = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "synthetic-camera"))
            source.schedule(deadline: .now(), repeating: .milliseconds(66))
            let picture = Self.picture()
            let push = PictureSink(sink: sink, capturer: made, picture: picture)
            source.setEventHandler { push.push() }
            timer = source
            source.resume()
        }
        let token = lock.withLock { () -> Int in
            tokens += 1
            return tokens
        }
        let finish: @Sendable () -> Void = { completion(CameraStarted(position: actual, token: token)) }
        if lock.withLock({ holdCompletion }) {
            lock.withLock { heldCompletions.append(finish) }
            return
        }
        finish()
        if failRightAfterStart { fail(token: token) }
    }

    func stop() {
        lock.withLock {
            timer?.cancel()
            timer = nil
            capturer = nil
            stops += 1
        }
    }

    private static func picture() -> RTCCVPixelBuffer {
        var made: CVPixelBuffer?
        CVPixelBufferCreate(
            kCFAllocatorDefault, LocalVideoFeed.width, LocalVideoFeed.height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &made
        )
        let buffer = made!
        CVPixelBufferLockBaseAddress(buffer, [])
        for (plane, value) in [(0, luma), (1, UInt8(128))] {
            memset(
                CVPixelBufferGetBaseAddressOfPlane(buffer, plane), Int32(value),
                CVPixelBufferGetBytesPerRowOfPlane(buffer, plane) * CVPixelBufferGetHeightOfPlane(buffer, plane)
            )
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        return RTCCVPixelBuffer(pixelBuffer: buffer)
    }
}

private final class PictureSink: @unchecked Sendable {
    let sink: any RTCVideoCapturerDelegate
    let capturer: RTCVideoCapturer
    let picture: RTCCVPixelBuffer

    init(sink: any RTCVideoCapturerDelegate, capturer: RTCVideoCapturer, picture: RTCCVPixelBuffer) {
        self.sink = sink
        self.capturer = capturer
        self.picture = picture
    }

    func push() {
        let now = Int64(DispatchTime.now().uptimeNanoseconds)
        sink.capturer(capturer, didCapture: RTCVideoFrame(buffer: picture, rotation: ._0, timeStampNs: now))
    }
}

/// A surface that counts what is drawn on it and measures the brightness of the last picture.
final class FrameSink: NSObject, RTCVideoRenderer, @unchecked Sendable {
    private let lock = NSLock()
    private var frames = 0
    private var luma = 0.0
    private var size = CGSize.zero

    var count: Int { lock.withLock { frames } }
    var lastLuma: Double { lock.withLock { luma } }
    var lastSize: CGSize { lock.withLock { size } }

    func setSize(_ size: CGSize) {}

    func renderFrame(_ frame: RTCVideoFrame?) {
        guard let frame else { return }
        let i420 = frame.buffer.toI420()
        let y = i420.dataY
        var sum = 0
        var samples = 0
        // A sample of the luma plane: enough to tell a picture from black.
        for row in stride(from: 0, to: Int(i420.height), by: 13) {
            for column in stride(from: 0, to: Int(i420.width), by: 31) {
                sum += Int(y[row * Int(i420.strideY) + column])
                samples += 1
            }
        }
        let mean = Double(sum) / Double(max(samples, 1))
        lock.withLock {
            frames += 1
            luma = mean
            size = CGSize(width: Int(i420.width), height: Int(i420.height))
        }
    }
}
