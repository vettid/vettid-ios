import Foundation
import Testing
import VettIDCalls
@preconcurrency import WebRTC
@testable import VettIDCallsWebRTC

/// The engine and its core let go of the surfaces they replace, clear and close themselves. The proxies are kept by the test, so
/// that a proxy's own deinit (which releases its view too) cannot make a missing detach pass.
@MainActor
struct EngineDetachTests {
    private func engine() -> WebRtcMediaEngine {
        _ = TestStack.ready
        return WebRtcMediaEngine(config: MediaConfig())
    }

    private func proxies(_ engine: WebRtcMediaEngine) -> (local: SurfaceProxy?, remote: SurfaceProxy?) {
        let core = engine.core
        return WebRtcRuntime.queue.sync { (core.localRenderer, core.remoteRenderer) }
    }

    private func watcher() -> DeinitWatcher { DeinitWatcher { _ in } }

    /// Runs [body] with the media queue held, so that what it shows was done on the main thread, before the queue's own detach
    /// could run.
    private func queueHeld(_ body: () -> Void) {
        let gate = DispatchSemaphore(value: 0)
        WebRtcRuntime.queue.async { gate.wait() }
        body()
        gate.signal()
        WebRtcRuntime.queue.sync {}
    }

    @Test func aSurfaceTheEngineReplacesOrClearsIsDetachedAtOnce() async throws {
        let engine = engine()
        engine.setVideoSurface(watcher(), side: .local)
        engine.setVideoSurface(watcher(), side: .remote)
        WebRtcRuntime.queue.sync {}
        let first = proxies(engine)
        let local1 = try #require(first.local)
        let remote1 = try #require(first.remote)
        #expect(!local1.isDetached && !remote1.isDetached)

        queueHeld {
            engine.setVideoSurface(watcher(), side: .local)
            #expect(local1.isDetached, "a replaced surface is detached on the main thread")
            engine.setVideoSurface(nil, side: .remote)
            #expect(remote1.isDetached, "a cleared surface is detached on the main thread")
        }
        let second = proxies(engine)
        let local2 = try #require(second.local)
        #expect(!local2.isDetached)
        #expect(second.remote == nil)

        engine.setVideoSurface(watcher(), side: .remote)
        WebRtcRuntime.queue.sync {}
        let remote2 = try #require(proxies(engine).remote)
        #expect(!remote2.isDetached)
        queueHeld {
            engine.close()
            #expect(local2.isDetached, "the local surface still set at the close is detached")
            #expect(remote2.isDetached, "the remote surface still set at the close is detached")
        }
    }

    @Test func theCoreDetachesWhatItReplacesAndWhatItHoldsAtTheTeardown() async throws {
        let engine = engine()
        let core = engine.core
        let (one, two, three) = (SurfaceProxy(watcher()), SurfaceProxy(watcher()), SurfaceProxy(watcher()))
        WebRtcRuntime.queue.sync {
            core.localRenderer = one
            core.remoteRenderer = two
            core.localRenderer = three
        }
        #expect(one.isDetached, "a renderer the core replaces is detached")
        #expect(!two.isDetached && !three.isDetached)
        WebRtcRuntime.queue.sync { core.remoteRenderer = nil }
        #expect(two.isDetached, "a renderer the core clears is detached")
        WebRtcRuntime.queue.sync {
            core.remoteRenderer = SurfaceProxy(watcher())
            core.teardown()
        }
        #expect(three.isDetached, "the teardown detaches the local renderer")
        #expect(WebRtcRuntime.queue.sync { core.localRenderer == nil && core.remoteRenderer == nil })
        engine.close()
    }
}
