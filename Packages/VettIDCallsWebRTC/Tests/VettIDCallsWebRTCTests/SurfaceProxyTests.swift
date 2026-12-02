import Foundation
import Testing
@preconcurrency import WebRTC
@testable import VettIDCallsWebRTC

/// A surface that says on which thread it is deallocated, and can hold a frame call until the test lets it go.
private final class Surface: NSObject, RTCVideoRenderer, @unchecked Sendable {
    let onDeinit: @Sendable (Bool) -> Void
    let entered = DispatchSemaphore(value: 0)
    let proceed = DispatchSemaphore(value: 0)
    let blocks: Bool
    let frames = Guarded(0)
    init(blocks: Bool = false, _ onDeinit: @escaping @Sendable (Bool) -> Void) {
        self.blocks = blocks
        self.onDeinit = onDeinit
    }
    deinit { onDeinit(Thread.isMainThread) }
    func setSize(_ size: CGSize) {}
    func renderFrame(_ frame: RTCVideoFrame?) {
        frames.update { $0 += 1 }
        if blocks {
            entered.signal()
            proceed.wait()
        }
    }
}

/// What the tests below hand to a proxy: the test keeps no reference of its own to the surface, only what it needs to drive it.
private struct Rig {
    let proxy: SurfaceProxy
    let entered: DispatchSemaphore
    let proceed: DispatchSemaphore
    let frames: Guarded<Int>
}

private func rig(blocks: Bool, _ onDeinit: @escaping @Sendable (Bool) -> Void) -> Rig {
    let surface = Surface(blocks: blocks, onDeinit)
    return Rig(proxy: SurfaceProxy(surface), entered: surface.entered, proceed: surface.proceed, frames: surface.frames)
}

/// Returns after everything queued on the main thread so far has run (the tests run off it).
private func drainMain() {
    let done = DispatchSemaphore(value: 0)
    DispatchQueue.main.async { done.signal() }
    done.wait()
}

/// A frame on a new thread; [finished] is signaled when the call returns (several frames may share one).
@discardableResult
private func frameOnAnotherThread(_ proxy: SurfaceProxy, finished: DispatchSemaphore = DispatchSemaphore(value: 0)) -> DispatchSemaphore {
    Thread.detachNewThread {
        proxy.renderFrame(nil)
        finished.signal()
    }
    return finished
}

struct SurfaceProxyTests {
    @Test func aDetachWithNoFrameInFlightLetsTheSurfaceGoOnTheMainThread() {
        let results = Guarded<[Bool]>([])
        let rig = rig(blocks: false) { main in results.update { $0.append(main) } }
        rig.proxy.renderFrame(nil)
        #expect(rig.frames.value == 1)
        rig.proxy.detach()
        rig.proxy.detach()
        drainMain()
        #expect(results.value == [true])
    }

    @Test func aDetachDuringAFrameWaitsForTheFrameAndThenLetsGoOnTheMainThread() {
        let results = Guarded<[Bool]>([])
        let rig = rig(blocks: true) { main in results.update { $0.append(main) } }
        let finished = frameOnAnotherThread(rig.proxy)
        rig.entered.wait()
        rig.proxy.detach()
        drainMain()
        #expect(results.value.isEmpty, "the surface stays while a frame is being delivered to it")
        rig.proceed.signal()
        finished.wait()
        drainMain()
        #expect(results.value == [true], "let go once, on the main thread, not on the frame's")
    }

    @Test func aSurfaceStaysUntilTheLastOfTwoFramesInFlightReturns() {
        let results = Guarded<[Bool]>([])
        let rig = rig(blocks: true) { main in results.update { $0.append(main) } }
        let finished = DispatchSemaphore(value: 0)
        frameOnAnotherThread(rig.proxy, finished: finished)
        frameOnAnotherThread(rig.proxy, finished: finished)
        rig.entered.wait()
        rig.entered.wait()
        rig.proxy.detach()
        rig.proceed.signal()
        finished.wait()
        drainMain()
        #expect(results.value.isEmpty, "one frame is still being delivered")
        rig.proceed.signal()
        finished.wait()
        drainMain()
        #expect(results.value == [true])
    }

    @Test func aSizeChangeDuringAFrameKeepsTheSurfaceUntilBothReturn() {
        let results = Guarded<[Bool]>([])
        let rig = rig(blocks: true) { main in results.update { $0.append(main) } }
        let finished = frameOnAnotherThread(rig.proxy)
        rig.entered.wait()
        rig.proxy.setSize(CGSize(width: 2, height: 2))
        rig.proxy.detach()
        drainMain()
        #expect(results.value.isEmpty)
        rig.proceed.signal()
        finished.wait()
        drainMain()
        #expect(results.value == [true])
    }

    @Test func aFrameAfterTheDetachIsNotForwarded() {
        let results = Guarded<[Bool]>([])
        let rig = rig(blocks: false) { main in results.update { $0.append(main) } }
        rig.proxy.detach()
        rig.proxy.renderFrame(nil)
        rig.proxy.setSize(CGSize(width: 1, height: 1))
        #expect(rig.frames.value == 0)
        drainMain()
        #expect(results.value == [true])
    }

    @Test func aSurfaceReplacedDuringAFrameIsLetGoOnTheMainThreadAndTheNewOneGetsTheFrames() {
        let results = Guarded<[Bool]>([])
        let old = rig(blocks: true) { main in results.update { $0.append(main) } }
        let finished = frameOnAnotherThread(old.proxy)
        old.entered.wait()
        let new = rig(blocks: false) { main in results.update { $0.append(main) } }
        old.proxy.detach()
        new.proxy.renderFrame(nil)
        #expect(new.frames.value == 1)
        old.proceed.signal()
        finished.wait()
        drainMain()
        #expect(results.value == [true])
        #expect(old.frames.value == 1, "the replaced surface gets no frame after the detach")
        new.proxy.detach()
        drainMain()
        #expect(results.value == [true, true])
    }

    @Test func aProxyNeverDetachedStillLetsGoOnTheMainThread() {
        let results = Guarded<[Bool]>([])
        do { _ = rig(blocks: false) { main in results.update { $0.append(main) } } }
        drainMain()
        #expect(results.value == [true])
    }
}
