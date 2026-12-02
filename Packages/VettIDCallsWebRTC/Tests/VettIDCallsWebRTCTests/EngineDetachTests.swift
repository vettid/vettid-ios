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

    @Test func aSurfaceTheEngineReplacesOrClearsIsDetachedAtOnce() async throws {
        let engine = engine()
        engine.setVideoSurface(watcher(), side: .local)
        engine.setVideoSurface(watcher(), side: .remote)
        WebRtcRuntime.queue.sync {}
        let first = proxies(engine)
        let local1 = try #require(first.local)
        let remote1 = try #require(first.remote)
        #expect(!local1.isDetached && !remote1.isDetached)

        engine.setVideoSurface(watcher(), side: .local)
        #expect(local1.isDetached, "a replaced surface is detached on the main thread")
        engine.setVideoSurface(nil, side: .remote)
        #expect(remote1.isDetached, "a cleared surface is detached on the main thread")
        WebRtcRuntime.queue.sync {}
        let second = proxies(engine)
        let local2 = try #require(second.local)
        #expect(!local2.isDetached)
        #expect(second.remote == nil)

        engine.close()
        #expect(local2.isDetached, "a surface still set at the close is detached")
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
    }
}
