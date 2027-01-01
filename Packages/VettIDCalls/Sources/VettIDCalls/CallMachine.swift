import Foundation
import Observation
import VettIDCrypto
import VettIDVault

/// One call at a time, from the tap to the hang-up (CALLS-PLAN 0.1.1 §2, phase C1: voice, app open, the vault of staging
/// release 10 as it is). It speaks to the vault through ``CallSignalling`` and to the media stack through ``MediaEngine``; it
/// holds no key (keys go from one to the other and are wiped there) and logs nothing. Mirrors vettid-android `CallMachine`.
///
/// Every input (the member's taps, the vault's events, the engine's events, timers) goes through one queue and is handled in
/// order by one loop on the main actor, which alone changes ``state``. What takes time (the engine, the vault) runs in the
/// call's own tasks and reports back through the queue, each report with the call's sequence number: a report for a call that
/// is over is dropped.
///
/// What the vault does not do at S10 and this does for it:
/// - the **caller** sends `call.end{timeout}` when the offer expires; the **callee** only stops ringing (if it sent the timeout
///   itself, its vault would end the call first and never record the missed call);
/// - an address that cannot be gathered, a path that is not found and frames that do not decrypt each end the call with their
///   own reason instead of leaving it waiting.
@MainActor
@Observable
package final class CallMachine {
    package internal(set) var state: CallState = .idle
    /// Measurements of the current (or last) call.
    package internal(set) var diagnostics = CallDiagnostics()
    /// Each call that connected, counted once when it ends, by the last path the stack reported for it.
    package internal(set) var paths = CallPaths()
    /// How often the listening to the vault's call events had to be started again (expected: 0).
    package internal(set) var listenRestarts = 0
    /// `call.end` messages handed to the vault client and not yet with the relay.
    package internal(set) var pendingEnds = 0
    /// `call.start`s sent whose answer this machine has not handled yet: a call one of them placed may still need its end (a call
    /// ended here while its start was on its way, by a lock among others, is ended when the answer comes).
    package internal(set) var startsInFlight = 0

    @ObservationIgnored let signalling: any CallSignalling
    @ObservationIgnored let engines: any MediaEngineFactory
    @ObservationIgnored let clock: any CallClock
    @ObservationIgnored let timings: CallTimings
    /// Asked when a call's engine is made.
    @ObservationIgnored let config: @MainActor () -> MediaConfig
    /// (C4) Whether the camera may be used, asked each time video is first used for something (the screens' permission prompt
    /// is behind it): a video call placed, a video offer answered with video, video asked for in a call or accepted. False makes
    /// the call (or the answer) voice only and says so (``VideoNotice/Kind/cameraNotAllowed``). The machine never asks the system
    /// itself.
    /// (C4) The camera question of a video call that is not placed yet (it is placed only when the member has answered it).
    @ObservationIgnored var placing: Task<Void, Never>?
    @ObservationIgnored var placingToken = 0
    /// (C4) The camera failed while the app was in the background: the line is said when the app returns, if the call is still this one.
    @ObservationIgnored var cameraStoppedPending: Int?
    @ObservationIgnored let cameraAllowed: @MainActor () async -> Bool
    /// (C4) Like ``cameraAllowed``, saying also that the member only closed our screen before the system's prompt; none: ``cameraAllowed``.
    @ObservationIgnored let cameraAsk: (@MainActor () async -> CameraAnswer)?
    /// (C4) The phone's cameras. None: nothing of video is offered or asked for, and the camera permission is never asked; one
    /// camera: no **Switch camera**.
    @ObservationIgnored let cameras: @MainActor () -> CameraAvailability
    /// (C4) Whether the app is in the foreground, as last told (``setAppActive(_:)``), for each call's engine.
    @ObservationIgnored var appActive = true
    /// (C4) Where the screens draw the pictures (weakly: a screen that goes away is not kept alive), for each call's engine.
    @ObservationIgnored var surfaces: [VideoSide: WeakSurface] = [:]
    @ObservationIgnored let inbox: AsyncStream<CallMessage>.Continuation
    @ObservationIgnored var session: CallSession?
    @ObservationIgnored var nextSeq = 0
    /// (C4) The phone's default network as last read, nil before the first reading (which is a baseline, not a change).
    @ObservationIgnored var lastPath: NetworkPath?
    /// Glare winners known to have ended: those that ended while this device's lost call waited for them, a held offer whose
    /// own end was held too, and a winner whose end was held with this call's glare end (put here before a replay). An offer
    /// for one of them that still arrives (late, or delivered again) is not rung or answered. A few ids.
    @ObservationIgnored var endedWinners: [String] = []
    /// Other calls whose end came while a session was here and was not its own (a call turned away as busy, or one whose
    /// offer has not come yet: VAULT-MESSAGING §8.4 gives no order), including ends held while a start was out (when the
    /// call ends before its id, and those left once a replay has finished it), and incoming calls that rang here and ended:
    /// an offer for one of them that still arrives is not rung or answered either. Kept apart from ``endedWinners`` so that
    /// many of them (a mailbox replayed after a reconnect) cannot push a glare's ended winner out. An end that arrives with no
    /// session at all is remembered too. Both lists are memory only, and are the machine's: each opening of the vault has a
    /// machine of its own (``CallsRuntime``), so they last for one opening and never reach another, a sign-out to another vault
    /// included. That rests on the vault's open state showing "not open" between two openings: ``CallsHost`` drops the runtime
    /// only on that value, and keeps the one it has when the vault is opened again without it (the stream drops repeated
    /// values). Leaving a vault for another goes through a phase that is not open (the phone is erased, then set up again).
    /// A lock's ``vaultLocking()`` leaves the lists as they are for that opening's last moments.
    @ObservationIgnored var endedOthers: [String] = []
    @ObservationIgnored private var loops: [Task<Void, Never>] = []
    @ObservationIgnored private var watchers: [Int: AsyncStream<CallTransition>.Continuation] = [:]
    @ObservationIgnored private var nextWatcher = 0

    static let maxPendingCandidates = 256
    static let maxEarly = 64
    static let maxEndedWinners = 8
    static let maxEndedOthers = 32

    package init(
        signalling: any CallSignalling, engines: any MediaEngineFactory, clock: any CallClock = SystemCallClock(),
        timings: CallTimings = CallTimings(), config: @escaping @MainActor () -> MediaConfig = { MediaConfig() },
        network: (any NetworkPathMonitor)? = nil, cameraAllowed: @escaping @MainActor () async -> Bool = { false },
        cameras: @escaping @MainActor () -> CameraAvailability = { .noCamera },
        cameraAsk: (@MainActor () async -> CameraAnswer)? = nil
    ) {
        self.cameraAsk = cameraAsk
        self.cameraAllowed = cameraAllowed
        self.cameras = cameras
        self.signalling = signalling
        self.engines = engines
        self.clock = clock
        self.timings = timings
        self.config = config
        let (stream, continuation) = AsyncStream.makeStream(of: CallMessage.self)
        inbox = continuation
        loops.append(Task { [weak self] in
            for await m in stream {
                guard let self else { return }
                handle(m)
            }
        })
        loops.append(Task { [weak self] in await self?.listen() })
        if let network {
            let paths = network.paths()
            loops.append(Task { [weak self] in
                for await p in paths {
                    guard let self else { return }
                    post(.network(p))
                }
            })
        }
    }

    /// Stops the machine: a live call is let go (its engine closed, its keys wiped) and nothing is sent. A `call.start` still on
    /// its way is not ended either (a C2 vault ends unanswered calls itself; at S10 the callee's ring timer bounds it). The listening loop holds the machine until this is called.
    package func stop() {
        placing?.cancel()
        placing = nil
        inbox.finish()
        // No answer is handled from now on.
        startsInFlight = 0
        for w in watchers.values { w.finish() }
        watchers.removeAll()
        for t in loops { t.cancel() }
        loops.removeAll()
        if let s = session { release(s) }
    }

    /// The vault's events are listened to for as long as the process lives: whatever ends the collection (it should be
    /// nothing: the signalling refuses and counts what goes wrong), it starts again.
    private func listen() async {
        while !Task.isCancelled {
            do {
                for try await e in signalling.events() { post(.signal(e)) }
            } catch is CancellationError {
                return
            } catch {
                listenRestarts += 1
            }
            do { try await clock.sleep(for: timings.relisten) } catch { return }
        }
    }

    // MARK: transitions

    /// Every state the machine publishes, in order, none merged (``state`` itself may skip one: `ended` and the next call's
    /// `live` can be published in one turn). A call that is live at the time of the call is the first element; an ended or idle
    /// state is not repeated to a late watcher. The stream ends when the machine is stopped.
    package func transitions() -> AsyncStream<CallTransition> {
        let (stream, continuation) = AsyncStream.makeStream(of: CallTransition.self)
        let id = nextWatcher
        nextWatcher += 1
        watchers[id] = continuation
        if let s = session, case .live = state { continuation.yield(CallTransition(seq: s.seq, state: state)) }
        continuation.onTermination = { [weak self] _ in Task { @MainActor in self?.watchers[id] = nil } }
        return stream
    }

    /// Sets ``state`` and tells every watcher.
    func setState(_ s: CallState, seq: Int, memberEnded: Bool = false) {
        state = s
        for w in watchers.values { w.yield(CallTransition(seq: seq, state: s, memberEnded: memberEnded)) }
    }

    // MARK: the member

    /// Calls [connectionId]. Ignored while a call is live.
    package func call(_ connectionId: String) { post(.call(connectionId: connectionId, video: false)) }

    /// (C4) Calls [connectionId] with video, the front camera first. If the camera is not allowed (``cameraAllowed``) the call
    /// goes out as a voice call, and says so. Ignored while a call is live.
    package func callWithVideo(_ connectionId: String) { post(.call(connectionId: connectionId, video: true)) }

    /// Answers the ringing call, voice only (what CallKit's own screen and a notification do: the camera never starts from
    /// there). A video offer is then answered with its video section rejected (`port 0`).
    package func answer() { post(.answer(video: false)) }

    /// (C4) Answers the ringing video call with video (**Answer with video**), unless the camera is not allowed: then voice only.
    package func answerWithVideo() { post(.answer(video: true)) }

    /// Declines the ringing call.
    package func decline() { post(.decline) }

    /// Ends the call in any phase (a ringing incoming call is declined).
    package func hangUp() { post(.hangUp(.hungUp)) }

    /// ``hangUp()`` for the call [seq] only: nothing if that call is over and another is the machine's now.
    package func hangUp(seq: Int) { post(.hangUpIf(seq: seq, .hungUp)) }

    /// ``end(_:)`` for the call [seq] only.
    package func end(_ reason: CallEnd, seq: Int) { post(.hangUpIf(seq: seq, reason)) }

    /// The ringing call [seq] stops ringing here as missed, with nothing sent (neither a decline nor an answer): for a call CallKit
    /// ended after its Accept was held back by the microphone gate (or one ended at once when the app was not in front), which the
    /// member did not decline. Ignored once it is no longer ringing.
    package func ringStopped(seq: Int) { post(.ringOver(seq: seq)) }

    /// The vault is being locked: a live call ends.
    package func vaultLocking() {
        session?.locking = true
        post(.hangUp(.locked))
    }

    package func setMuted(_ muted: Bool) { post(.mute(muted)) }

    // MARK: video (C4)

    /// In a voice call: asks the other member for video (**Video**). The camera permission is asked first; the offer goes
    /// out as `call.update{media: "video"}` and the camera starts when the answer has video.
    package func requestVideo() { post(.requestVideo) }

    /// In a video call: drops video (**Voice only**), an offer with `media: "audio"` that needs no consent.
    package func dropVideo() { post(.dropVideo) }

    /// The other member's video offer: **Turn on video** (the camera permission is asked, and a refusal answers voice only)...
    package func acceptVideo() { post(.acceptVideo) }

    /// ... and **Not now**. Neither within the time shown (``VideoRequest/peerAsks(until:)``) answers `media: "audio"`.
    package func declineVideo() { post(.declineVideo) }

    /// **Camera** on or off: no update, the track stays enabled and sends black frames while it is off.
    package func setCamera(_ on: Bool) { post(.camera(on)) }

    /// **Switch camera**: front and rear, no update.
    package func switchCamera() { post(.switchCamera) }

    /// Whether the app is in the foreground: in the background the camera stops and black frames are sent; on return it starts
    /// again if it was on (chosen; not in the spec).
    package func setAppActive(_ active: Bool) { post(.appActive(active)) }

    /// (C4) Where the pictures of [side] are drawn, or nil for nowhere (a screen that is gone): handed to the call's engine now and to
    /// each later call's. [surface] is what the media stack draws on (see ``MediaEngine/setVideoSurface(_:side:)``).
    package func setVideoSurface(_ surface: AnyObject?, side: VideoSide) {
        surfaces[side] = WeakSurface(surface)
        session?.engine?.setVideoSurface(surface, side: side)
    }

    /// (C4) A screen that goes away lets go of its surface: nothing changes if another one has been set for [side] meanwhile.
    package func releaseVideoSurface(_ surface: AnyObject, side: VideoSide) {
        guard surfaces[side]?.value === surface else { return }
        setVideoSurface(nil, side: side)
    }

    /// The screen has shown the last video notice.
    package func clearVideoNotice() { post(.clearVideoNotice) }

    /// Clears an ended call.
    package func dismiss() { post(.dismiss) }

    func post(_ m: CallMessage) { inbox.yield(m) }

    // MARK: the loop

    // swiftlint:disable:next cyclomatic_complexity
    private func handle(_ m: CallMessage) {
        let s = session
        switch m {
        case .call(let connectionId, let video): if s == nil { startCall(connectionId, video: video) }
        case .callCameraAsked(let token, let connectionId, let answer): if s == nil { onPlaceCameraAsked(token, connectionId, answer) }
        case .answer(let video): if let s, s.phase == .incoming { answerOrAsk(s, video: video) }
        case .decline:
            if let s, s.phase == .incoming {
                s.memberEnded = true
                finish(s, .declinedHere, CallReason.decline)
            }
        case .hangUp(let reason): if let s { hangUp(s, reason) }
        case .hangUpIf(let seq, let reason): if let s, s.seq == seq { hangUp(s, reason) }
        case .ringOver(let seq): if let s, s.seq == seq, s.phase == .incoming { finish(s, .missed, nil) }
        case .mute(let muted):
            if let s {
                s.muted = muted
                s.engine?.setMuted(muted)
                publish(s)
            }
        case .dismiss: if s == nil { setState(.idle, seq: -1) }
        case .signal(let e): if !heldEarly(s, e) { onSignal(s, e) }
        case .placed(let seq, let call, let atMs): onPlaced(s, seq: seq, call: call, atMs: atMs)
        // A call that lost a glare has let its media go: what its engine still reports is of no use.
        case .media(let seq, let e): if let s, s.seq == seq, s.supersededBy == nil { onMedia(s, e) }
        case .answered(let seq): if let s, s.seq == seq { onAnswered(s) }
        case .remoteApplied(let seq): if let s, s.seq == seq { onRemoteApplied(s) }
        case .gathering(let seq): if let s, s.seq == seq, s.gathered == 0 { timer(s, .gather, timings.gather) }
        case .failed(let seq, let reason): if let s, s.seq == seq, s.supersededBy == nil { finish(s, reason, wireReason(reason, s)) }
        case .lost(let seq, let callId, let end): onLost(s, seq: seq, callId: callId, end: end)
        // After the start's own answer in the inbox (placed, refused, lost): whatever end that answer called for is counted in
        // ``pendingEnds`` by now. After a start that threw another error it comes before the lane's own failure, which owes no
        // end. Never below 0: one handled after ``stop()`` reset the count.
        case .startReturned: startsInFlight = max(startsInFlight - 1, 0)
        case .timer(let seq, let kind): if let s, s.seq == seq { onTimer(s, kind) }
        case .path(let seq, let relayed): if let s, s.seq == seq { s.relayed = relayed }
        case .update(let seq, let report): if let s, s.seq == seq { onUpdateReport(s, report) }
        case .network(let path): onNetwork(path)
        default: handleVideo(s, m)
        }
    }

    /// Keeps [e] for a call that has no id yet (see ``CallSession/early``); true if it was kept.
    private func heldEarly(_ s: CallSession?, _ e: SignalEvent) -> Bool {
        if let s, endsPendingStart(s, e) { return true }
        guard let s, s.callId == nil, s.early.count < Self.maxEarly else { return false }
        if case .offer = e { return false }
        s.early.append(e)
        return true
    }

    func newSession(_ connectionId: String, _ direction: CallDirection) -> CallSession {
        // A video call still waiting for the camera question is dropped: another call has begun.
        placing?.cancel()
        placing = nil
        let s = CallSession(seq: nextSeq, connectionId: connectionId, direction: direction, tappedAtMs: clock.elapsedMs())
        nextSeq += 1
        session = s
        diagnostics = CallDiagnostics()
        s.launch { [weak self, weak s] in
            guard let s else { return }
            for await work in s.lane {
                guard s.laneIsOpen else { continue }
                do {
                    try await work()
                } catch is CancellationError {
                    return
                } catch is CallSecurityError {
                    self?.post(.failed(seq: s.seq, .notEncrypted))
                } catch is MediaLoggingError {
                    self?.post(.failed(seq: s.seq, .notEncrypted))
                } catch is MediaNotEncryptedError {
                    self?.post(.failed(seq: s.seq, .notEncrypted))
                } catch {
                    // The engine or the relay failed; what failed is in the diagnostics of the engine, never in a log.
                    self?.post(.failed(seq: s.seq, .failed))
                }
            }
        }
        return s
    }

    /// Creates the call's engine and listens to it. Nil when it can be used; else the call is ended here, nothing sent, and this
    /// is how it ended (``CallEnd/notEncrypted`` when the stack cannot encrypt).
    func openEngine(_ s: CallSession) -> CallEnd? {
        var failure: CallEnd?
        var made: (any MediaEngine)?
        do {
            let e = try engines.create(config: config())
            made = e
            if e.suites.isEmpty { failure = .notEncrypted }
        } catch is MediaLoggingError {
            failure = .notEncrypted
        } catch is MediaNotEncryptedError {
            failure = .notEncrypted
        } catch {
            failure = .failed
        }
        s.engine = made
        made?.setAppActive(appActive)
        for (side, surface) in surfaces { made?.setVideoSurface(surface.value, side: side) }
        guard let engine = made, failure == nil else {
            let end = failure ?? .failed
            finish(s, end, nil)
            return end
        }
        let events = engine.events
        s.launch { [weak self] in
            for await e in events { self?.post(.media(seq: s.seq, e)) }
        }
        return nil
    }

    /// The `call.end` reason this device sends for its own failure [end] of the call [s] (VAULT-MESSAGING 0.100.26):
    /// `not_encrypted` only for that. Before an answer only the callee's device may send it (0.100.27: a caller's vault refuses
    /// it silently, and the callee would ring on), so a caller whose call has no answer yet (its phase is still starting,
    /// calling or ringing: taking the answer moves it on, before any work on the answer) sends `hangup`; its own screen still
    /// shows the end. A caller's start that fails before its call has an id sends no reason from here (``finish(_:_:_:)``).
    func wireReason(_ end: CallEnd, _ s: CallSession) -> String {
        guard end == .notEncrypted else { return CallReason.failed }
        return s.direction == .outgoing && !s.isAnswered ? CallReason.hangup : CallReason.notEncrypted
    }

    /// Runs [body] to its end even if the calling task is cancelled meanwhile (once `call.start` may have left, its answer is
    /// needed to end the call; between the answer's return and the keys' hand-over a hang-up must not leave the keys with
    /// nobody to wipe them).
    func uncancellable<T: Sendable>(_ body: @escaping @MainActor () async throws -> T) async throws -> T {
        try await Task { try await body() }.value
    }
}

/// A weak reference to a video surface.
struct WeakSurface {
    weak var value: AnyObject?
    init(_ value: AnyObject?) { self.value = value }
}
