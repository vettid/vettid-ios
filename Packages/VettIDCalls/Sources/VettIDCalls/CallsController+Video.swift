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

    /// (C4) **Answer with video** asks the camera before CallKit is told anything: a question that is only closed leaves the call
    /// ringing and unanswered, in CallKit too, and the member can still answer with video, answer voice only or decline.
    func answerWithVideoAfterAsking(seq: Int) {
        // A task of the call: it ends with the call (a hang-up, the ring's end, another device's answer), and the screen with it.
        guard let s = machine.session, s.seq == seq else { return }
        guard s.answerAsking == nil else { return }
        let mine = TaskBox()
        mine.task = s.launch { [weak self] in
            guard let self else { return }
            let answer = await machine.askCameraForAnswer()
            // Done asking, whatever the answer: a dismissed question leaves the call ringing and answerable.
            if s.answerAsking == mine.task { s.answerAsking = nil }
            guard answer != .dismissed, !Task.isCancelled else { return }
            guard machine.session?.seq == seq, case .live(let l) = machine.state, l.phase == .incoming else { return }
            // Answered through CallKit next, whose answer asks the machine: the machine's own question is not held back by this one.
            performAnswer(true)
        }
        s.answerAsking = mine.task
    }

    /// Holds the task a question runs in, so that the task can tell its own entry from a later one.
    @MainActor private final class TaskBox {
        var task: Task<Void, Never>?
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
