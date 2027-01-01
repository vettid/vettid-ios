import Foundation
import VettIDVault

/// Everything that goes through the state machine's one queue.
enum CallMessage: Sendable {
    /// [video]: a video call (the camera permission is asked inside, and a refusal makes it a voice call).
    case call(connectionId: String, video: Bool)
    /// [video]: answer a video offer with video (permission asked inside); false: voice only.
    case answer(video: Bool)
    case decline
    case hangUp(CallEnd)
    /// Only if the session [seq] is still the machine's current one.
    case hangUpIf(seq: Int, CallEnd)
    /// The ringing call [seq] is over for this phone, nothing is sent: it rings out as missed.
    case ringOver(seq: Int)
    case mute(Bool)
    case dismiss
    case signal(SignalEvent)
    case media(seq: Int, MediaEvent)
    case placed(seq: Int, PlacedCall, atMs: Int64)
    case answered(seq: Int)
    case remoteApplied(seq: Int)
    case gathering(seq: Int)
    case failed(seq: Int, CallEnd)
    /// `call.start` placed [callId], but the call can no longer be made (``CallLostError``).
    case lost(seq: Int, callId: String, end: CallLostError.End?)
    /// A `call.start` returned, in any way: posted after its answer (``startsInFlight``).
    case startReturned
    case timer(seq: Int, TimerKind)
    case path(seq: Int, relayed: Bool)
    /// (C4) Something of a `call.update` of the call [seq].
    case update(seq: Int, UpdateReport)
    /// The phone's default network is now this.
    case network(NetworkPath)
    /// (C4) The media of the call [seq] was settled by its start or its answer, with the notice to show, if any.
    case mediaChosen(seq: Int, CallMediaKind, VideoNotice.Kind?)
    /// (C4) The member asks for video in the call (the permission is asked first), or drops it.
    case requestVideo
    case dropVideo
    /// (C4) The member's answer to the other member's video offer.
    case acceptVideo
    case declineVideo
    /// (C4) The camera permission was asked for [purpose] of the call [seq]; [allowed] is its answer.
    case cameraAsked(seq: Int, CameraPurpose, CameraAnswer)
    /// (C4) The camera question of a video call to [connectionId] that is not placed yet has been answered.
    case callCameraAsked(token: Int, connectionId: String, CameraAnswer)
    case camera(Bool)
    case switchCamera
    case appActive(Bool)
    case clearVideoNotice
}

/// What the camera permission was asked for.
enum CameraPurpose: Sendable, Equatable {
    /// The member's own video offer in the call.
    case request
    /// The member's acceptance of the other member's video offer [peerSeq].
    case accept(peerSeq: Int)
    /// **Answer with video** to the ringing call: it is answered only when the member has answered the question.
    case answer
}

enum TimerKind: Sendable {
    case ringOut, ringIn, gather, connect, decrypt, iceFlush
    /// (C4) The own offer's rollback, the wait for this device's vault's answer to its answer, the 30 s retry after `busy`, and
    /// the 2 s with no further change of network.
    case updateRollback, updateAnswerWait, updateRetry, networkSettle
    /// (C4) The other member's video offer is answered `audio` at its `exp` minus 5 s, and a call that has carried video ends 12
    /// hours after its answer.
    case videoAsk, longVideo
}

/// One piece of the engine's work, run in order with the others of its call.
typealias LaneWork = @MainActor () async throws -> Void

/// One call's working state. Touched only by the machine's loop; the call's own tasks report back through the queue.
@MainActor
final class CallSession {
    let seq: Int
    let connectionId: String
    let direction: CallDirection
    let tappedAtMs: Int64
    var engine: (any MediaEngine)?
    var callId: String?
    /// The `call_id` of this outgoing call's `call.start` while it is out and the call has no id yet (``callId``): told by the
    /// signalling just before each start goes (a re-place has its own).
    var startingCallId: String?
    var phase: CallPhase = .starting
    var offer: CallOffer?
    var muted = false
    var activeSince: Date?
    var reconnecting = false
    var keysSet = false
    /// Whether the call is answered: always for an incoming one (this device answered it); for an outgoing one from the moment its
    /// answer is taken (phase ``CallPhase/connecting``, before any work on the answer), not while it is starting, calling or ringing.
    var isAnswered: Bool { direction == .incoming || !(phase == .starting || phase == .calling || phase == .ringing) }
    /// The `a=ice-ufrag` of the remote description the call began with: a peer offer with the same one is not a restart.
    var remoteUfrag: String?

    /// (C2) The answering device's outgoing track is held until its receiver first decrypts a frame.
    var heldForDecrypt = false
    /// (C2) The call is in form 2: placed in form 2, or answering a form 2 offer.
    var formTwo = false
    var remoteApplied = false
    var canSendIce = false
    var gathered = 0
    var iceMessages = 0
    var flushScheduled = false
    var answeredAtMs: Int64?

    /// (C2, VAULT-MESSAGING §10.10 "Glare") This outgoing call lost a glare to the connection's call with this id: the vault
    /// ended it (nothing more is sent for it) and rings for that call next, which this device answers without asking as soon
    /// as its offer is here; until then the call screen stays as it was, and the ring timer still bounds the wait (then it
    /// shows busy, as before C2).
    var supersededBy: String?

    /// This member ended the call here (a hang-up, a decline, a lock): the connection's held offer is then not rung, since a
    /// call rings only while the vault is open and the member has just said no.
    var memberEnded = false
    /// The vault is locking: set at once by ``CallMachine/vaultLocking()``, before its hang-up is handled, so that a start out
    /// at that moment is told its call is no longer wanted.
    var locking = false

    /// The connection's own offer that arrived while this outgoing call rang to it (a glare's winner, perhaps). Its candidates
    /// kept so far go with it: another offer, or none, drops them.
    var glareOffer: CallOffer? {
        didSet { if glareOffer?.callId != oldValue?.callId { glareIce.removeAll() } }
    }

    /// Candidates for ``glareOffer``'s call that came while this call was the session: the caller sends them as soon as its own
    /// start is placed, perhaps all before this device answers. Handed to that call's session when it is answered here (a
    /// glare) or rings (this call ended otherwise). Bounded as ``pendingRemote`` is.
    var glareIce: [CallCandidate] = []

    /// The last path the stack reported for this call (relayed or direct); nil while it has said nothing.
    var relayed: Bool?

    /// The answer's keys until the engine has them (it wipes its copies); wiped here if the call ends first.
    var keys: MediaKeys?

    /// What the vault passed on for this call before its answer to `call.start` was handled here (the answer and the events
    /// come through two queues: a `call.end{busy}` or even a `call.answer` can be first). Held while the call has no id, and
    /// handled in order once it has.
    var early: [SignalEvent] = []
    var pendingRemote: [CallCandidate] = []
    var pendingLocal: [CallCandidate] = []
    /// (C4) What a `call.update` of this call has in hand.
    var update = UpdateState()
    /// (C4) The member's camera switch and the camera in use; the last notice about the video, and how many there were.
    var cameraOn = true
    var camera = CameraPosition.front
    var notice: VideoNotice?
    var noticeCount = 0
    /// (C4) The camera question put to the member for the other member's video offer (cancelled when the offer is answered).
    var cameraAsking: Task<Void, Never>?
    /// (C4) The camera question of **Answer with video**, while it is up (the call rings meanwhile).
    var answerAsking: Task<Void, Never>?
    /// (C4) Video was in this call (the 12 hours of VAULT-MESSAGING "Nonce uniqueness of video" count from the answer).
    var carriedVideo = false
    var timers: [TimerKind: Task<Void, Never>] = [:]

    private var tasks: [Task<Void, Never>] = []
    private var closed = false
    private var laneOpen = true
    private let laneIn: AsyncStream<LaneWork>.Continuation
    let lane: AsyncStream<LaneWork>

    init(seq: Int, connectionId: String, direction: CallDirection, tappedAtMs: Int64) {
        self.seq = seq
        self.connectionId = connectionId
        self.direction = direction
        self.tappedAtMs = tappedAtMs
        (lane, laneIn) = AsyncStream.makeStream(of: LaneWork.self)
    }

    /// Runs [body] as one of this call's tasks: cancelled with the call. Nothing is started for a call that is over.
    @discardableResult
    func launch(_ body: @escaping @MainActor () async -> Void) -> Task<Void, Never>? {
        guard !closed else { return nil }
        let t = Task { await body() }
        tasks.append(t)
        return t
    }

    /// Queues engine work, which runs in order.
    func enqueue(_ work: @escaping LaneWork) {
        if laneOpen { laneIn.yield(work) }
    }

    /// Drops what is queued and takes no more (a call that lost a glare has let its media go).
    func dropLane() {
        laneOpen = false
        laneIn.finish()
    }

    var laneIsOpen: Bool { laneOpen }

    /// The call's tasks end with it.
    func cancelTasks() {
        closed = true
        dropLane()
        for t in tasks { t.cancel() }
        tasks.removeAll()
        for t in timers.values { t.cancel() }
        timers.removeAll()
    }
}
