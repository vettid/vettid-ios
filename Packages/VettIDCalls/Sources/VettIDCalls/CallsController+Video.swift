import Foundation

// Video in calls (C4): what the call screens ask of the controller.
extension CallsController {
    /// (C4) A video call to [connectionId], behind the microphone gate like a call; the camera permission is asked after it.
    package func callWithVideo(_ connectionId: String) {
        guard availability == .ready else { return }
        gate(.callVideo(connectionId: connectionId))
    }

    /// (C4) Answers the ringing video call with video, behind the microphone gate; voice only if the camera is not allowed.
    package func answerWithVideo() {
        guard case .live(let l) = machine.state, l.phase == .incoming, l.media == .video else { return }
        guard let seq = machine.session?.seq else { return }
        gate(.answerVideo(seq: seq))
    }

    /// (C4) The in-call video operations of ``CallMachine``, for the screens.
    package func requestVideo() { machine.requestVideo() }
    package func dropVideo() { machine.dropVideo() }
    package func acceptVideo() { machine.acceptVideo() }
    package func declineVideo() { machine.declineVideo() }
    package func setCamera(_ on: Bool) { machine.setCamera(on) }
    package func switchCamera() { machine.switchCamera() }
    package func setAppActive(_ active: Bool) { machine.setAppActive(active) }
    package func clearVideoNotice() { machine.clearVideoNotice() }
    package func releaseVideoSurface(_ surface: AnyObject, side: VideoSide) { machine.releaseVideoSurface(surface, side: side) }
    package func setVideoSurface(_ surface: AnyObject?, side: VideoSide) { machine.setVideoSurface(surface, side: side) }
}
