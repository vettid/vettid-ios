import Foundation
import Testing
@testable import VettIDCalls

/// One-way video is not in C4 (owner decision a, Ground Control #21162): an open video section is `sendrecv` or has no direction, and
/// any other is refused before it reaches the media stack, as a section outside "Sections" is.
extension CallMachineTests {
    @Test(arguments: ["a=sendonly", "a=recvonly", "a=inactive"]) func aOneWayVideoAnswerIsNotUsed(direction: String) async throws {
        let m = machine()
        let e = try await activeCaller(m)
        m.requestVideo()
        await runCurrent()
        signalling.deliver(peer(.answer, 1, media: "video", sdp: Self.videoSdp + direction + "\r\n"))
        await runCurrent()
        #expect(!e.calls.contains("acceptUpdateAnswer(video)"))
        let l = try live(m)
        #expect(l.media == .audio && !e.cameraWanted && l.updateFailures == 1, "the member's request failed: the call goes on")
    }

    @Test(arguments: ["a=sendonly", "a=recvonly", "a=inactive"])
    func aOneWayVideoOfferIsNotAnsweredNorPutToTheMember(direction: String) async throws {
        let m = machine()
        let e = try await activeCallee(m)
        signalling.deliver(peer(.offer, 1, media: "video", sdp: Self.videoSdp + direction + "\r\n"))
        await runCurrent()
        #expect(try live(m).videoRequest == .none)
        #expect(updateCalls(e).isEmpty && signalling.updates.isEmpty)
    }

    @Test func aSendrecvVideoOfferIsPutToTheMember() async throws {
        let m = machine()
        _ = try await activeCallee(m)
        signalling.deliver(peer(.offer, 1, media: "video", sdp: Self.videoSdp + "a=sendrecv\r\n"))
        await runCurrent()
        if case .peerAsks = try live(m).videoRequest {} else { Issue.record("not asked") }
    }
}

/// The four keys of a call (VAULT-MESSAGING "Video frames") go to the engine, and the machine's copies are wiped, on the answering
/// side as on the placing side.
extension CallMachineTests {
    @Test func theAnsweringSideGivesTheEngineTheFourKeysAndWipesItsCopies() async throws {
        let keys = MediaKeys(
            suite: .aes128Gcm, send: filled(32, 1), receive: filled(32, 2), sendVideo: filled(32, 3), receiveVideo: filled(32, 4)
        )
        signalling.answerResult = { keys }
        let m = CallMachine(signalling: signalling, engines: engines, clock: clock, cameraAllowed: { true }, cameras: { .both })
        signalling.deliver(videoOffer())
        await runCurrent()
        m.answerWithVideo()
        await runCurrent()
        let e = engines.last
        #expect(e.sendKey == filled(32, 1) && e.receiveKey == filled(32, 2))
        #expect(e.sendVideoKey == filled(32, 3) && e.receiveVideoKey == filled(32, 4), "the video keys too")
        #expect(wiped(keys) && keys.sendVideo.allSatisfy { $0 == 0 } && keys.receiveVideo.allSatisfy { $0 == 0 }, "the originals are wiped")
    }
}
