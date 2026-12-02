import Foundation
@preconcurrency import WebRTC

/// What a video track is given in place of a screen's surface. The stack calls a track's renderers from its own threads (the camera's,
/// the decoder's) and keeps a reference to the renderer for the length of such a call, so a surface added to a track directly may find
/// its last reference dropped by a frame thread, where a UIKit view must not be deallocated. This proxy holds the one strong reference
/// to the surface, hands frames to it without taking another, and gives its reference up only on the main thread: at ``detach()`` when
/// no frame is being delivered, otherwise when the last frame in flight returns. (Holding the surface in a property that is replaced
/// has the same risk with no frame thread: the old value and the bindings that read it are references of the engine's own queue,
/// which may outlive a release queued on the main thread.)
final class SurfaceProxy: NSObject, RTCVideoRenderer, @unchecked Sendable {
    private let lock = NSLock()
    /// The surface, for calls: not a reference of its own; the retained reference below is the one that keeps it alive.
    private unowned(unsafe) let target: RTCVideoRenderer
    /// The retained reference to the surface (`nil` once handed over). Manual, so that no frame thread ever owns a reference.
    private var held: Unmanaged<AnyObject>?
    private var inFlight = 0
    private var detached = false

    init(_ surface: RTCVideoRenderer) {
        target = surface
        held = Unmanaged.passRetained(surface as AnyObject)
        super.init()
    }

    deinit {
        // Never detached: still let go on the main thread.
        if let held { Self.releaseOnMain(held) }
    }

    func setSize(_ size: CGSize) {
        guard begin() else { return }
        target.setSize(size)
        end()
    }

    func renderFrame(_ frame: RTCVideoFrame?) {
        guard begin() else { return }
        target.renderFrame(frame)
        end()
    }

    /// No frame reaches the surface from now on, and the engine's reference to it is let go on the main thread (after a frame that is
    /// being delivered returns). Safe to call again.
    func detach() {
        lock.lock()
        detached = true
        let release = inFlight == 0 ? takeHeld() : nil
        lock.unlock()
        if let release { Self.releaseOnMain(release) }
    }

    /// Whether ``detach()`` has been called (for the tests).
    var isDetached: Bool { lock.withLock { detached } }

    private func begin() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !detached else { return false }
        inFlight += 1
        return true
    }

    private func end() {
        lock.lock()
        inFlight -= 1
        let release = detached && inFlight == 0 ? takeHeld() : nil
        lock.unlock()
        if let release { Self.releaseOnMain(release) }
    }

    private func takeHeld() -> Unmanaged<AnyObject>? {
        defer { held = nil }
        return held
    }

    private static func releaseOnMain(_ reference: Unmanaged<AnyObject>) {
        nonisolated(unsafe) let reference = reference
        DispatchQueue.main.async { reference.release() }
    }
}
