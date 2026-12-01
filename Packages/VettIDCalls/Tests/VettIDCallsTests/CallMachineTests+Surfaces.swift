import Foundation
import Testing
@testable import VettIDCalls

/// (C4, ANDROID-PLAN §4 "Video in calls (C4)" "What the member sees") Where the screens draw the pictures: handed to the call's
/// engine at once, to each later call's, and not kept alive by the machine.
extension CallMachineTests {
    @Test func theSurfacesGoToTheEngineOfTheCallAndOfTheNextOne() async throws {
        let m = machine()
        let local = NSObject()
        let remote = NSObject()
        m.setVideoSurface(local, side: .local)
        m.setVideoSurface(remote, side: .remote)
        signalling.startResult = { PlacedCall(callId: callId, exp: at(45_000), formTwo: true) }
        m.callWithVideo("conn-1")
        await runCurrent()
        let first = engines.last
        #expect(first.surfaces[.local] === local && first.surfaces[.remote] === remote, "an engine made after the screen set them has them")
        // Replaced while the call is on: the engine has the new one.
        let other = NSObject()
        m.setVideoSurface(other, side: .remote)
        #expect(first.surfaces[.remote] === other)
        m.setVideoSurface(nil, side: .local)
        #expect(first.surfaces[.local] == nil)
    }

    @Test func theMachineDoesNotKeepAScreenAlive() {
        let m = machine()
        weak var gone: NSObject?
        do {
            let view = NSObject()
            gone = view
            m.setVideoSurface(view, side: .remote)
        }
        #expect(gone == nil)
    }
}

extension CallMachineTests {
    @Test func aScreenThatGoesAwayLetsGoOfItsSurfaceOnlyIfItIsStillTheCurrentOne() async throws {
        let m = machine()
        let old = NSObject()
        let new = NSObject()
        m.setVideoSurface(old, side: .remote)
        m.setVideoSurface(new, side: .remote)
        m.releaseVideoSurface(old, side: .remote)
        #expect(m.surfaces[.remote]?.value === new, "the old screen's release does not undo the new surface")
        m.releaseVideoSurface(new, side: .remote)
        #expect(m.surfaces[.remote]?.value == nil)
    }
}
