import Foundation
import Observation

/// Maps between the call machine and CallKit, with the app in the foreground (no PushKit yet; no call screens).
///
/// **The rule (C1, foreground only): a call that CallKit does not carry never has audio.** It is never placed and never answered:
/// - a refused `CXStartCallAction` ends the call as ``CallEnd/failed``;
/// - an answer of a call CallKit did not take (an offer that came while the app was not in front, or one CallKit refused: Do Not
///   Disturb, a block list) is not made: ``answer()`` does nothing, no decline is sent, and the call rings out as missed in VettID's
///   history. A machine answered anyway is ended here at once as failed (`call.end{failed}`). The app plays no ringtone of its own
///   for such a call.
/// - CallKit's Accept while the microphone is not allowed is **fulfilled, not failed** (a failed answer ends the call on iOS 27 as
///   "Call failed"), with nothing sent: see ``performAnswer(uuid:)``.
///
/// - The member's actions in CallKit's screen (answer, end, mute) go to the machine.
/// - Every state the machine publishes (``CallMachine/transitions()``, none merged) goes to CallKit: an incoming call is reported
///   (only while the app is in the foreground), an outgoing call is started and reported connecting, and connected when media
///   flows (`active`, not the answer); an end is reported with its reason, or, when it is the member's own act here, asked of
///   CallKit as a hang-up.
/// - The audio session is the app's only between CallKit's activation and deactivation; the coordinator never activates it. An
///   interruption (a cellular call, Siri) arrives as `didDeactivate`, or as an end action.
/// - The ring-back plays (by the app: CallKit plays none) while the outgoing call rings and the session is CallKit's.
/// - When the machine stops (the stream of transitions ends) or ``stop()`` is called, an open CallKit call is reported ended
///   (`failed`) and the audio is let go: nothing stays "in call".
///
/// **Backgrounding is not handled here.** The app declares the `audio` and `voip` `UIBackgroundModes` (`voip` is also what
/// CallKit requires before it accepts the provider): a live call keeps going when the app leaves the foreground.
@MainActor
@Observable
package final class CallKitCoordinator: CallKitEvents {
    /// The route in use and the routes there are, for the call screen.
    package private(set) var audioState = AudioState()

    @ObservationIgnored private let machine: CallMachine
    @ObservationIgnored private let provider: any CallKitProviding
    @ObservationIgnored private let control: any CallKitControlling
    @ObservationIgnored private let audio: any CallAudioSession
    @ObservationIgnored private let tones: any CallTones
    @ObservationIgnored private let isForeground: @MainActor () -> Bool
    @ObservationIgnored private let clock: any CallClock

    /// The call CallKit knows, from its first state until the next call.
    private struct Tracked {
        var uuid = UUID()
        /// What CallKit gets as the call's handle: random, of this call only, never the connection's id.
        var handle = UUID().uuidString
        var seq: Int
        var connectionId: String
        var direction: CallDirection
        /// CallKit carries this call: only then does it have audio.
        var kit = true
        var answerTold = false
        var connectedTold = false
        /// The last mute the machine published, and the one CallKit has.
        var machineMuted = false
        var kitMuted = false
        var over = false
        var endedInKit = false
        /// How the machine ended it, for an end CallKit could not take because its report was still on the way.
        var endReason: CallKitEndReason?
        var ringing = false
        var refused = false
        /// CallKit's answer was held back by the microphone gate (fulfilled, nothing sent): the call keeps ringing in the app until the
        /// member answers or declines, the ring runs out or the caller hangs up (not in front: ended in CallKit at once).
        var answerHeldBack = false
        /// The held-back answer has been sent by the app's own gate (once).
        var answerSent = false
        /// (C4) The call is a video call as CallKit has been told (`CXCallUpdate.hasVideo`).
        var video = false
        /// (C4) The answer given in the app's own screen is **Answer with video**: CallKit's answer action then answers with video.
        /// CallKit's own screen never sets it, so its answer is voice only (the camera never starts from the lock screen).
        var answerWithVideo = false
        /// (C4) The speaker was asked for as this call's video default (once for each time the call has video).
        var videoSpeaker = false
    }

    @ObservationIgnored private var current: Tracked?
    /// The calls whose report CallKit has not answered yet.
    @ObservationIgnored private var reporting: Set<UUID> = []
    /// How each of those the machine ended was ended (a call replaced before its report is answered is told it then). Kept
    /// only while the report is on its way: dropped when it is answered.
    @ObservationIgnored private(set) var endReasons: [UUID: CallKitEndReason] = [:]
    /// Whether the member may answer the call [seq] now: the microphone gate (the controller's). False: CallKit's answer is
    /// held back (CallKit's answer is fulfilled, nothing is sent) and the call keeps ringing in the app.
    @ObservationIgnored private let mayAnswer: @MainActor (_ seq: Int) -> Bool
    @ObservationIgnored private var audioActive = false
    @ObservationIgnored private var consumer: Task<Void, Never>?
    @ObservationIgnored private var tasks: [Int: Task<Void, Never>] = [:]
    @ObservationIgnored private var nextTask = 0

    package init(
        machine: CallMachine, provider: any CallKitProviding, control: any CallKitControlling, audio: any CallAudioSession,
        tones: any CallTones, clock: any CallClock = SystemCallClock(),
        isForeground: @escaping @MainActor () -> Bool, mayAnswer: @escaping @MainActor (_ seq: Int) -> Bool
    ) {
        self.mayAnswer = mayAnswer
        self.machine = machine
        self.provider = provider
        self.control = control
        self.audio = audio
        self.tones = tones
        self.clock = clock
        self.isForeground = isForeground
        audio.onStateChange = { [weak self] s in self?.audioState = s }
    }

    /// Follows the machine: every state it publishes from now on (and a live call, if there is one). Call once.
    package func start() {
        guard consumer == nil else { return }
        let stream = machine.transitions()
        consumer = Task { @MainActor [weak self] in
            for await t in stream {
                guard let self else { return }
                apply(t)
            }
            // The machine was stopped (a lock, a sign-out): nothing may stay open in CallKit.
            if !Task.isCancelled { self?.letGo() }
        }
    }

    package func stop() {
        consumer?.cancel()
        consumer = nil
        for t in tasks.values { t.cancel() }
        tasks.removeAll()
        letGo()
    }

    /// Reports an open CallKit call ended (CallKit then deactivates the session) and resets the audio: the tone, the audio unit
    /// and the session's state, at once, without waiting for CallKit.
    private func letGo() {
        if let c = current, !c.over {
            current?.over = true
            if c.kit, !c.endedInKit { provider.reportCall(uuid: c.uuid, endedAt: clock.now(), reason: .failed) }
        }
        audioActive = false
        tones.ringBack(false)
        audio.didDeactivate()
        audio.callEnded()
    }

    /// The speaker, only when the member asks; false returns to the headset or the earpiece.
    package func setSpeaker(_ on: Bool) { audio.setSpeaker(on) }

    /// The member answers the ringing call in the app's own screen. A call CallKit carries is answered through CallKit (which
    /// opens the audio); any other is declined.
    package func answer(video: Bool = false) {
        // One answer per call: a second tap (Voice only after Answer with video, a double tap) asks CallKit for nothing more.
        guard let c = current, !c.over, c.direction == .incoming else { return }
        // CallKit's answer was fulfilled while the microphone gate held it back: CallKit has its answer, so the machine answers now.
        if c.answerHeldBack, !c.answerSent {
            current?.answerSent = true
            if video { machine.answerWithVideo() } else { machine.answer() }
            return
        }
        guard !c.answerTold else { return }
        if c.kit {
            current?.answerTold = true
            current?.answerWithVideo = video
            send(.answer(c.uuid)) { [weak self] in self?.machine.end(.failed, seq: c.seq) }
        }
        // A call CallKit does not carry cannot be answered: nothing else happens, and it rings out as missed.
    }

    // MARK: the machine's states to CallKit

    func apply(_ state: CallState, seq: Int = 0, memberEnded: Bool = false) {
        apply(CallTransition(seq: seq, state: state, memberEnded: memberEnded))
    }

    func apply(_ t: CallTransition) {
        switch t.state {
        case .idle: break
        case .live(let l): live(l, seq: t.seq)
        case .ended(let e): ended(e, seq: t.seq, memberEnded: t.memberEnded)
        }
    }

    private func live(_ l: CallState.Live, seq: Int) {
        if let c = current, !c.over, c.seq != seq { replaced(c) }
        if current == nil || current?.over == true { begin(l, seq: seq) }
        guard let c = current, c.seq == seq else { return }
        if c.direction == .incoming, l.phase != .incoming, l.phase != .starting, !c.kit {
            refuse()
        } else if c.kit {
            phaseReports(l, c)
            videoReports(l, c)
            current?.ringing = l.phase == .ringing
            muteReports(l, c)
        }
        current?.machineMuted = l.muted
        videoSpeaker(l, c)
        updateTones()
    }

    /// A call that has video (media flowing, the call's media video) starts on the speaker unless a headset or another external route has
    /// the audio: asked once each time the call has video, so adding video to a voice call does it too, dropping it leaves the route as
    /// it is, and the member's own Speaker choice is not undone by the next state of the same call.
    private func videoSpeaker(_ l: CallState.Live, _ c: Tracked) {
        guard c.kit else { return }
        let video = l.media == .video && l.phase == .active
        if video, !c.videoSpeaker {
            current?.videoSpeaker = true
            audio.preferSpeaker()
        } else if !video, c.videoSpeaker {
            current?.videoSpeaker = false
            audio.videoDropped()
        }
    }

    /// A machine answered anyway (no screen should) for a call CallKit does not carry has no audio: it is ended here, once, with
    /// `call.end{failed}` (the answer is out, so the caller is told at once, not after its connect timer).
    private func refuse() {
        guard current?.refused == false else { return }
        current?.refused = true
        machine.end(.failed, seq: current?.seq ?? -1)
    }

    /// The tracked call was replaced by another before its end was seen: it is let go in CallKit first.
    private func replaced(_ c: Tracked) {
        current?.over = true
        updateTones()
        if c.kit, !c.endedInKit { provider.reportCall(uuid: c.uuid, endedAt: clock.now(), reason: .failed) }
    }

    private func begin(_ l: CallState.Live, seq: Int) {
        var c = Tracked(seq: seq, connectionId: l.connectionId, direction: l.direction)
        c.video = l.media == .video
        audio.prepare()
        switch l.direction {
        case .outgoing:
            let uuid = c.uuid
            send(.start(uuid, handle: c.handle, video: c.video)) { [weak self] in
                // CallKit refused the call: it has no audio, so it is not placed.
                guard self?.current?.uuid == uuid else { return }
                self?.current?.kit = false
                self?.machine.end(.failed, seq: seq)
            }
        case .incoming:
            if isForeground() { report(c) } else { c.kit = false }
        }
        current = c
    }

    private func report(_ c: Tracked) {
        let told = update(c)
        let uuid = c.uuid
        reporting.insert(uuid)
        launch { [weak self] in
            guard let self else { return }
            let result = await provider.reportNewIncomingCall(uuid: uuid, update: told)
            reporting.remove(uuid)
            let endReason = endReasons.removeValue(forKey: uuid)
            // Refused (Do Not Disturb, a block list, an error): respected. The call carries no audio and rings out as missed.
            if result != .reported {
                if current?.uuid == uuid, current?.over == false { current?.kit = false }
                return
            }
            // The media changed while the report was on its way: CallKit has the old one.
            if let now = current, now.uuid == uuid, !now.over, now.video != c.video {
                provider.reportCall(uuid: uuid, updated: update(now))
            }
            // Reported, but the call ended or was replaced while the report was on its way: CallKit dropped the end it was told
            // meanwhile (it did not know the call yet), so it is told again, or the phone rings with nothing to answer.
            if current?.uuid == uuid {
                guard let c = current, c.over, !c.endedInKit else { return }
                provider.reportCall(uuid: uuid, endedAt: clock.now(), reason: c.endReason ?? .failed)
            } else {
                provider.reportCall(uuid: uuid, endedAt: clock.now(), reason: endReason ?? .failed)
            }
        }
    }

    /// The call as CallKit is told: the generic name (``CallKitName/generic``; the member's name is shown only in the app's own
    /// screens) and the call's own opaque handle.
    private func update(_ c: Tracked) -> CallKitUpdate { CallKitUpdate(handle: c.handle, name: CallKitName.generic, hasVideo: c.video) }

    /// (C4) The call's media as CallKit has it: `hasVideo` follows ``CallState/Live/media`` (video turned on or dropped, a video offer
    /// answered voice only), reported only when it changes and only for a call CallKit carries and knows.
    private func videoReports(_ l: CallState.Live, _ c: Tracked) {
        let video = l.media == .video
        guard video != c.video else { return }
        current?.video = video
        // A report still on its way is followed up when it is answered (``report(_:)``).
        guard !reporting.contains(c.uuid), var updated = current else { return }
        updated.video = video
        provider.reportCall(uuid: c.uuid, updated: update(updated))
    }

    private func phaseReports(_ l: CallState.Live, _ c: Tracked) {
        switch l.phase {
        case .starting, .calling, .ringing, .incoming: break
        case .connecting: toldAnswered()
        case .active:
            toldAnswered()
            // Connected is reported when media flows (`active`), not at the answer.
            if c.direction == .outgoing, !c.connectedTold {
                current?.connectedTold = true
                provider.reportOutgoingCall(uuid: c.uuid, connectedAt: clock.now())
            }
        }
    }

    /// The mute the machine published, when it differs from the last one and from what CallKit has.
    private func muteReports(_ l: CallState.Live, _ c: Tracked) {
        guard l.muted != c.machineMuted, l.muted != c.kitMuted else { return }
        let before = c.kitMuted
        let uuid = c.uuid
        current?.kitMuted = l.muted
        // A refused mute leaves CallKit with what it had.
        send(.mute(uuid, l.muted)) { [weak self] in if self?.current?.uuid == uuid { self?.current?.kitMuted = before } }
    }

    /// An incoming call answered in the app's own screen without ``answer()``: CallKit is told, so that it opens the audio.
    private func toldAnswered() {
        guard let c = current, c.direction == .incoming, !c.answerTold else { return }
        current?.answerTold = true
        send(.answer(c.uuid)) { [weak self] in self?.machine.end(.failed, seq: c.seq) }
    }

    private func ended(_ e: CallState.Ended, seq: Int, memberEnded: Bool) {
        guard var c = current, c.seq == seq, !c.over else { return }
        c.over = true
        c.endReason = e.reason.callKitReason
        if reporting.contains(c.uuid) { endReasons[c.uuid] = c.endReason }
        current = c
        updateTones()
        audio.callEnded()
        guard c.kit, !c.endedInKit else { return }
        let uuid = c.uuid
        let reason = e.reason.callKitReason
        let report: @MainActor @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            provider.reportCall(uuid: uuid, endedAt: clock.now(), reason: reason)
        }
        if memberEnded {
            // The member's own act here: asked of CallKit as a hang-up (reported as it is if CallKit refuses).
            send(.end(uuid), onRefused: report)
        } else {
            report()
        }
    }

    /// Asks CallKit for [action]; [onRefused] runs if it refuses.
    private func send(_ action: CallKitAction, onRefused: @escaping @MainActor () -> Void) {
        launch { [weak self] in
            do { try await self?.control.request(action) } catch { onRefused() }
        }
    }

    /// The handle CallKit has for the tracked call (for the tests).
    var trackedHandle: String? { current?.handle }

    /// Tasks still running (for the tests).
    var pendingTasks: Int { tasks.count }

    private func launch(_ body: @escaping @MainActor () async -> Void) {
        let id = nextTask
        nextTask += 1
        tasks[id] = Task { @MainActor [weak self] in
            await body()
            self?.tasks[id] = nil
        }
    }

    /// The ring-back plays while the outgoing call rings and the audio session is CallKit's.
    private func updateTones() {
        tones.ringBack(audioActive && current?.ringing == true && current?.over == false && current?.direction == .outgoing)
    }

    // MARK: CallKit to the machine

    package func performStart(uuid: UUID) -> Bool {
        guard let c = current, c.uuid == uuid, c.direction == .outgoing, !c.over else { return false }
        provider.reportCall(uuid: uuid, updated: update(c))
        provider.reportOutgoingCall(uuid: uuid, startedConnectingAt: clock.now())
        return true
    }

    package func performAnswer(uuid: UUID) -> Bool {
        guard let c = current, c.uuid == uuid, c.direction == .incoming, !c.over, c.kit else { return false }
        current?.answerTold = true
        // The microphone gate: not allowed, so the answer is not sent, but CallKit's action is **fulfilled** (a failed answer makes iOS 27
        // end the call on the system's screen as "Call failed", and the caller sees it unanswered). What follows:
        // - app in front: the call keeps ringing in the app (CallKit shows it as answered, with no media), whose screen asks for the
        //   microphone; the app's own Answer, behind the same gate, sends the answer (CallKit is not asked again); the app's Decline, the
        //   ring timeout and the caller's hang-up end it like any other ringing call, and CallKit is told of that end;
        // - app not in front (locked, or in the background, where nothing can ask): the call is ended in CallKit at once and stops
        //   ringing here as missed, with nothing sent, so that no silent "active" call is left in CallKit while the caller rings on;
        // - End on CallKit's own screen: it declines the call (``endedByKit(_:reset:)``).
        guard mayAnswer(c.seq) else {
            // Held back only when the gate is what holds a still-ringing call (the machine may already be answering): else just fulfilled.
            guard case .live(let l) = machine.state, l.phase == .incoming else { return true }
            current?.answerHeldBack = true
            if !isForeground() {
                current?.endedInKit = true
                // The end is reported after the action is fulfilled (the caller of this method fulfills it when it returns). The
                // closure holds what it needs, not the coordinator: a coordinator let go meanwhile (the vault locked) must not leave the
                // call in CallKit. It is told as unanswered, the missed call it is, not as a failed one.
                let uuid = c.uuid, seq = c.seq
                let (provider, clock, machine) = (provider, clock, machine)
                launch {
                    provider.reportCall(uuid: uuid, endedAt: clock.now(), reason: .unanswered)
                    machine.ringStopped(seq: seq)
                }
            }
            return true
        }
        // CallKit's own screen answers voice only; the app's own **Answer with video** answers with video (``answer(video:)``).
        if c.answerWithVideo { machine.answerWithVideo() } else { machine.answer() }
        return true
    }

    /// Fulfilled for any call, tracked or not: ending a call CallKit holds that the app has let go (a replaced call) is harmless.
    package func performEnd(uuid: UUID) -> Bool {
        if let c = current, c.uuid == uuid, !c.over {
            current?.endedInKit = true
            endedByKit(c)
        }
        return true
    }

    /// CallKit ended the call [c]: [reset] says the provider was reset (``providerDidReset()``), else it is the member's End on the system's
    /// screen. A ringing incoming call is declined, any other call hung up (the call CallKit names, not a newer one). Owner decision: End
    /// after CallKit's Accept was held back by the microphone gate **declines** (a decline is sent, the caller stops ringing). Only a
    /// reset of the provider, which the member did not do, stops that ring as missed with nothing sent (``CallMachine/ringStopped(seq:)``;
    /// so does the not-in-front case in ``performAnswer(uuid:)``).
    private func endedByKit(_ c: Tracked, reset: Bool = false) {
        if reset, c.answerHeldBack, case .live(let l) = machine.state, l.phase == .incoming {
            machine.ringStopped(seq: c.seq)
        } else {
            machine.hangUp(seq: c.seq)
        }
    }

    package func performMute(uuid: UUID, muted: Bool) -> Bool {
        guard let c = current, c.uuid == uuid, !c.over else { return false }
        current?.kitMuted = muted
        if case .live(let l) = machine.state, l.muted != muted { machine.setMuted(muted) }
        return true
    }

    /// An action for [uuid] timed out: the tracked call, if it is that one, ends as failed. CallKit is told of the end by the
    /// transition, as for any end (a report for a call it has already ended is harmless). A call still ringing here is not ended by
    /// a failure: it rings out as missed.
    package func actionTimedOut(uuid: UUID) {
        guard let c = current, c.uuid == uuid, !c.over else { return }
        machine.end(.failed, seq: c.seq)
    }

    // MARK: the audio session

    package func audioDidActivate() {
        // A late activation (after a stop, or for a call CallKit does not carry) must not open the microphone with no call.
        guard current?.over == false, current?.kit == true else { return }
        audioActive = true
        audio.didActivate()
        updateTones()
    }

    package func audioDidDeactivate() {
        audioActive = false
        updateTones()
        audio.didDeactivate()
    }

    package func providerDidReset() {
        if let c = current, c.kit, !c.over {
            current?.endedInKit = true
            endedByKit(c, reset: true)
        }
        audioDidDeactivate()
    }
}
