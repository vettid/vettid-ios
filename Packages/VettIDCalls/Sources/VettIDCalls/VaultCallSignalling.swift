import Foundation
import VettIDCrypto
import VettIDVault

/// ``CallSignalling`` on the vault. **This is where a call's checks are asked for**: ``CallMachine`` trusts what comes out of
/// ``events()``, so nothing reaches it that has not been through ``CallGateway/incoming(_:pinnedFingerprint:suites:)`` or
/// ``CallGateway/accept(_:event:)`` (the signature, identity, SDP and suite checks of `VaultApi`). The rules, each one line below:
///
/// 1. An offer rings only if its connection is one the app knows, and it verifies against **that connection's identity as the
///    app shows it** (``pinned``) and against the suites this device can do. Otherwise it is dropped: no ring, nothing sent
///    (``refused`` counts it).
/// 2. An answer is used only if it is for a call this device placed and verifies against the identity of the connection **that
///    call was placed to**. Otherwise the call is over: ``SignalEvent/answerRejected(callId:)``.
/// 3. Key material is this object's to destroy: an `OutgoingCall`'s ephemeral key when its call ends in any way, `CallKeys` as
///    soon as their copies are on their way to the engine.
/// 4. **Nothing that goes wrong with one event ends the listening.** Whatever a check or the vault client throws (not only a
///    failed check: a locked vault, a relay error), the event is refused and counted, and the next one is handled.
///
/// The only implementation of ``CallSignalling`` outside tests.
@MainActor
package final class VaultCallSignalling: CallSignalling {
    private let gateway: any CallGateway
    /// The fingerprint of the connection's pinned identity key, as its details show it; nil for no such connection.
    private let pinned: @MainActor (_ connectionId: String) async -> String?
    /// What this device's media engines can do (``MediaEngineFactory/suites``).
    private let suites: [MediaSuite]
    /// Reads the app's connections again. The list is in memory and is filled after the vault opens: the offer that was waiting
    /// in the mailbox at unlock can be handled before it. So a connection that is not found is looked for once more after this.
    private let refreshConnections: @MainActor () async -> Void
    /// Whether an offer may ring now: the vault is open on this phone (asked for every offer; it may wait a moment for an unlock
    /// that is just completing, and says false if none comes). The vault's events are listened to from before the unlock is
    /// complete, so an offer can arrive in the moments before the app shows the open vault: it rings only once it does, never
    /// over the unlock screen.
    private let mayRing: @MainActor () async -> Bool
    /// (C2) The connection's identity key as this device's vault gives it (`connection.get`), for a form 2 start: the callee
    /// this device names in `m2`, fixed for the call (VAULT-MESSAGING 0.88.16 §10.10). Nil for no such connection.
    private let peerKey: @MainActor (_ connectionId: String) async -> [UInt8]?
    /// (C2) Whether the vault is C2, as the `call.list` probe found it.
    private let vaultIsC2: @MainActor () -> Bool
    private let clock: any CallClock

    /// (C2) Whether this device's vault is C2: form 2 starts, keep-alives.
    package var formTwo: Bool { vaultIsC2() }

    private var placed: [(callId: String, call: OutgoingCall)] = []
    private var ringingCalls: [(callId: String, call: IncomingCall)] = []
    /// (C4) Calls this device is in (its answer was accepted here, or it sent its own): the connection each is with, whether
    /// this device placed it and the peer device that signed its offer or answer, which a `call.update` is checked and signed
    /// with. Forgotten when the call ends. At most ``maxKept`` (chosen; not in the spec: one call at a time is the rule).
    private var activeCalls: [ActiveCall] = []
    /// (C4) The calls that ended here lately (`call.end` from the vault, or this device's own), so that a call whose answer
    /// was being handled when it ended is not remembered as active afterwards. Bounded (chosen; not in the spec).
    private var recentlyEnded: [String] = []
    /// Calls being started whose id is not known here yet (``start(connectionId:sdp:suites:)`` has not returned).
    private var starting = 0
    /// Answers that arrived for no known call while one was being started: looked at again when it is.
    private var heldAnswers: [(callId: String, message: VaultMessage)] = []
    /// Calls ended (`call.end`, by the vault or here) for no placed call while one was being started: the call being started may
    /// be one of them, and its ephemeral key is then destroyed as soon as it is known (rule 3).
    private var endedWhileStarting: [(callId: String, end: CallLostError.End?)] = []
    /// Starts whose `call.start` was sent since the process started: each one's number.
    private var startsBegun = 0
    /// More ends than ``maxEndedKept`` came while starts were in flight, so an id may have been lost: the starts numbered up
    /// to this one (those whose `call.start` had gone then) keep no call they return. A later one cannot be the lost end's
    /// call, since the vault ended that one before this one's `call.start` was sent.
    private var lostForStartsUpTo = 0
    private var sink: AsyncThrowingStream<SignalEvent, Error>.Continuation?
    /// Which listen ``sink`` feeds, so that an older one ending does not drop a newer one.
    private var listen = 0
    private var late: [SignalEvent] = []

    /// Offers and answers that did not pass their checks since the process started (diagnostics; no detail is kept).
    package private(set) var refused = 0
    /// Of those, the ones refused because something failed (the vault client, the relay), not because a check did.
    package private(set) var errors = 0

    /// One call at a time: anything beyond a few is left over from calls that ended without a word.
    private static let maxKept = 4
    /// Ids and the vault's ends, and only while a start is in flight. Unlike ``heldAnswers`` (which keeps the first ones: an
    /// answer that overtook a start comes right after it), the newest are kept. When an older one is dropped,
    /// ``lostForStartsUpTo`` still covers its id but not its end. If it was the started call's, that call is lost without its
    /// end: it shows the end the machine holds for it among its early events, if any, and otherwise fails (and is ended
    /// `failed` at the vault, which has ended it already and ignores that). It takes more ends of other calls than this
    /// during one start, as when a mailbox is replayed after a reconnect.
    private static let maxEndedKept = 16
    /// What reading the connections again may take inside the ordered flow of events.
    private static let refreshTimeout = Duration.seconds(3)

    package init(
        gateway: any CallGateway, pinned: @escaping @MainActor (String) async -> String?, suites: [MediaSuite],
        refreshConnections: @escaping @MainActor () async -> Void = {}, mayRing: @escaping @MainActor () async -> Bool = { true },
        peerKey: @escaping @MainActor (String) async -> [UInt8]? = { _ in nil }, vaultIsC2: @escaping @MainActor () -> Bool = { false },
        clock: any CallClock = SystemCallClock()
    ) {
        self.peerKey = peerKey
        self.vaultIsC2 = vaultIsC2
        self.gateway = gateway
        self.pinned = pinned
        self.suites = suites
        self.refreshConnections = refreshConnections
        self.mayRing = mayRing
        self.clock = clock
    }

    package func events() -> AsyncThrowingStream<SignalEvent, Error> {
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: SignalEvent.self)
        sink = continuation
        listen += 1
        let thisListen = listen
        let held = late
        late.removeAll()
        for e in held { continuation.yield(e) }
        let source = gateway.events()
        let pump = Task { [weak self] in
            for await e in source {
                guard let self, let mapped = await map(e) else { continue }
                continuation.yield(mapped)
            }
            continuation.finish()
        }
        continuation.onTermination = { [weak self] _ in
            pump.cancel()
            Task { @MainActor in self?.ended(thisListen) }
        }
        return stream
    }

    private func map(_ e: CallEvent) async -> SignalEvent? {
        switch e {
        case .offer: return await offer(e)
        case .answer: return await answer(e)
        case .ringing(let callId): return .ringing(callId: callId)
        case .ice(let i): return .ice(callId: i.callId, candidates: i.candidates)
        case .update: return await update(e)
        case .ended(let ended):
            forget(ended.callId, end: CallLostError.End(reason: ended.reason, supersededBy: ended.supersededBy))
            return .end(callId: ended.callId, reason: ended.reason, supersededBy: ended.supersededBy)
        }
    }

    /// An event for the listener, outside the flow of the gateway's events (an answer that overtook `call.start`).
    private func emitLate(_ e: SignalEvent) {
        guard let sink else { return late.append(e) }
        // A listen that ended (the relay reconnected) and was not listened to again yet: kept for the next one.
        if case .terminated = sink.yield(e) {
            self.sink = nil
            late.append(e)
        }
    }

    /// The listen numbered `which` has ended: what comes outside the flow is kept until the next one.
    private func ended(_ which: Int) {
        if which == listen { sink = nil }
    }

    /// The connection's identity, looked for a second time after the list has been read again (see ``refreshConnections``). The
    /// reading is given ``refreshTimeout`` and no more: the events are handled in order, and a slow vault must not hold the next
    /// ones (a hang-up, the candidates) behind one unknown connection.
    private func identity(_ connectionId: String) async throws -> String {
        if let p = await pinned(connectionId) { return p }
        await within(Self.refreshTimeout, refreshConnections)
        guard let p = await pinned(connectionId) else { throw CallMessageError("no such connection") }
        return p
    }

    /// Runs [body] for at most [limit]: whichever of the two ends first lets this go on, and the other is cancelled.
    private func within(_ limit: Duration, _ body: @escaping @MainActor () async -> Void) async {
        let (done, finished) = AsyncStream.makeStream(of: Void.self)
        let work = Task {
            await body()
            finished.yield()
        }
        let timeout = Task { [clock] in
            try? await clock.sleep(for: limit)
            finished.yield()
        }
        var it = done.makeAsyncIterator()
        _ = await it.next()
        timeout.cancel()
        work.cancel()
    }

    /// Rule 4: [e] is counted, and whether it was a check that refused or something that failed.
    private func count(_ e: Error) {
        refused += 1
        if !(e is CallMessageError) { errors += 1 }
    }

    /// Rule 1.
    private func offer(_ e: CallEvent) async -> SignalEvent? {
        guard case .offer(let message) = e else { return nil }
        let call: IncomingCall
        do {
            // No connection named, or the vault not open on this phone: no ring.
            guard let connectionId = e.connectionId, await mayRing() else { throw CallMessageError("not an offer to ring for") }
            call = try await gateway.incoming(message, pinnedFingerprint: try await identity(connectionId), suites: suites)
        } catch is CancellationError {
            return nil
        } catch {
            count(error)
            return nil
        }
        ringingCalls.append((call.callId, call))
        while ringingCalls.count > Self.maxKept { ringingCalls.removeFirst() }
        return .offer(CallOffer(
            callId: call.callId, connectionId: call.connectionId, sdp: call.sdp, exp: call.exp, ringFor: .rounded(seconds: call.ringFor),
            servers: call.ice.servers, suite: call.negotiated.chosen, formTwo: call.formTwo,
            media: CallMediaKind(rawValue: call.media) ?? .audio
        ))
    }

    /// Rule 2.
    private func answer(_ e: CallEvent) async -> SignalEvent? {
        guard case .answer(let message) = e, let callId = e.answerCallId else { return nil }
        return await check(answer: message, callId: callId)
    }

    private func check(answer message: VaultMessage, callId: String) async -> SignalEvent? {
        // Taken out first: one answer is checked per call, and a duplicate finds nothing (it cannot end a call another answer
        // was accepted for).
        guard let call = take(placed: callId) else {
            // The vault can pass the answer on before its answer to `call.start` has been read here.
            if starting > 0, heldAnswers.count < Self.maxKept { heldAnswers.append((callId, message)) }
            return nil
        }
        defer {
            // Answered or refused, the ephemeral key has done its work (rule 3).
            call.destroy()
        }
        do {
            // The connection must still be one the app knows; the answer is checked against the identity the call was placed to.
            _ = try await identity(call.connectionId)
            let accepted = try await gateway.accept(call, event: message)
            let keys = try handOver(accepted.keys)
            remember(
                callId: accepted.callId, connectionId: call.connectionId, caller: true, peerDeviceIk: accepted.peerDeviceIk,
                formTwo: accepted.formTwo
            )
            return .answer(CallAnswer(
                callId: accepted.callId, sdp: accepted.sdp, keys: keys,
                media: CallMediaKind(rawValue: CallMedia.answeredMedia(accepted.sdp)) ?? .audio
            ))
        } catch is CancellationError {
            return nil
        } catch {
            count(error)
            return .answerRejected(callId: call.callId)
        }
    }

    private func take(placed callId: String) -> OutgoingCall? {
        guard let i = placed.firstIndex(where: { $0.callId == callId }) else { return nil }
        return placed.remove(at: i).call
    }

    /// Rule 3: copies for the engine (which wipes them), and the originals destroyed here. A failure is a ``CallSecurityError``.
    private func handOver(_ keys: CallKeys) throws -> MediaKeys {
        defer { keys.destroy() }
        var copies: [[UInt8]] = []
        do {
            copies.append(try keys.send())
            copies.append(try keys.receive())
            copies.append(try keys.sendVideo())
            copies.append(try keys.receiveVideo())
        } catch {
            for i in copies.indices { Bytes.wipe(&copies[i]) }
            // Keys that cannot be handed to the engine are a call that cannot be encrypted (VAULT-MESSAGING 0.100.27).
            throw CallSecurityError("key hand-over")
        }
        return MediaKeys(suite: keys.suite, send: copies[0], receive: copies[1], sendVideo: copies[2], receiveVideo: copies[3])
    }

    /// [end]: the vault's end for the call, nil for one ended here.
    private func forget(_ callId: String, end: CallLostError.End? = nil) {
        if let call = take(placed: callId) {
            call.destroy()
        } else if starting > 0, let i = endedWhileStarting.firstIndex(where: { $0.callId == callId }) {
            // Ended twice: the vault's end is what the call shows, over one made here (none).
            if endedWhileStarting[i].end == nil { endedWhileStarting[i].end = end }
        } else if starting > 0 {
            // The vault can end the call (`busy`) before its answer to `call.start` has been read here.
            endedWhileStarting.append((callId, end))
            if endedWhileStarting.count > Self.maxEndedKept {
                endedWhileStarting.removeFirst()
                lostForStartsUpTo = startsBegun
            }
        }
        ringingCalls.removeAll { $0.callId == callId }
        activeCalls.removeAll { $0.callId == callId }
        recentlyEnded.append(callId)
        if recentlyEnded.count > Self.maxEndedKept { recentlyEnded.removeFirst() }
    }

    private struct ActiveCall {
        let callId: String
        let connectionId: String
        let caller: Bool
        let peerDeviceIk: [UInt8]
        let formTwo: Bool
    }

    /// A call that ended while its answer was being handled is not active.
    private func remember(callId: String, connectionId: String, caller: Bool, peerDeviceIk: [UInt8], formTwo: Bool) {
        guard !recentlyEnded.contains(callId) else { return }
        activeCalls.removeAll { $0.callId == callId }
        activeCalls.append(ActiveCall(
            callId: callId, connectionId: connectionId, caller: caller, peerDeviceIk: peerDeviceIk, formTwo: formTwo
        ))
        while activeCalls.count > Self.maxKept { activeCalls.removeFirst() }
    }

    /// (C4) A `call.update`: used only for a call this device is in, and only if it verifies against the identity of the
    /// connection **that call is with** (rule 6: `peer_ik` is the key the app shows). Otherwise it is dropped and counted, and
    /// nothing reaches the call. Part 2 of calls C4 gives the verified update to the call.
    private func update(_ e: CallEvent) async -> SignalEvent? {
        guard case .update(let message) = e, let callId = e.updateCallId,
              let call = activeCalls.first(where: { $0.callId == callId }) else {
            // Not a call this device is in: no more is said of it.
            return nil
        }
        // A form 1 call has no `caller_ik` and `callee_ik` to sign under (§10.10 "Who may send it"): an update for one is dropped.
        guard call.formTwo else { return nil }
        do {
            let fingerprint = try await identity(call.connectionId)
            // The call may have ended while the identity was read: nothing is delivered to a call that is no longer active.
            guard activeCalls.contains(where: { $0.callId == callId && $0.formTwo }) else { return nil }
            let verified = try gateway.verifyUpdate(message, pinnedFingerprint: fingerprint, caller: call.caller)
            // `device_ik` must be the device that signed the call's offer or answer (VAULT-MESSAGING §10.10 "Signature").
            guard !call.peerDeviceIk.isEmpty, Bytes.constantTimeEquals(verified.deviceIk, call.peerDeviceIk) else {
                throw CallMessageError("update from another device")
            }
            return .update(verified)
        } catch is CancellationError {
            return nil
        } catch {
            count(error)
            return nil
        }
    }

    package func callIsFormTwo(callId: String) -> Bool { activeCalls.first { $0.callId == callId }?.formTwo ?? false }

    // swiftlint:disable:next function_parameter_count
    package func update(
        callId: String, seq: Int, role: CallUpdateRole, media: String, sdp: String, innerID: String?
    ) async throws -> CallUpdateReply {
        guard let call = activeCalls.first(where: { $0.callId == callId }) else {
            throw CallMessageError("no active call to update")
        }
        // A form 1 call has no `caller_ik` and `callee_ik` to sign under: the vault answers `bad_request` (§10.10 "Who may
        // send it"), so nothing is sent.
        guard call.formTwo else { throw CallUpdateRefused.formOneCall }
        let fingerprint: String
        do { fingerprint = try await identity(call.connectionId) } catch is CallMessageError {
            throw CallMessageError("the connection is not known")
        }
        // The key the update's signature names the call's members by is the one the connection shows, read from one record.
        guard let key = await peerKey(call.connectionId), let shown = try? IkFingerprint.format(key),
              Bytes.constantTimeEquals(Array(shown.utf8), Array(fingerprint.utf8)) else {
            throw CallSecurityError("the connection's key is not the one shown")
        }
        return try await gateway.update(
            callId: callId, seq: seq, role: role, media: media, sdp: sdp, peerIk: key, caller: call.caller, innerID: innerID
        )
    }

    package func start(connectionId: String, sdp: String, suites: [MediaSuite], media: CallMediaKind) async throws -> PlacedCall {
        try await start(connectionId: connectionId, sdp: sdp, suites: suites, media: media, wanted: { true }, placing: { _ in })
    }

    package func start( // swiftlint:disable:this function_parameter_count
        connectionId: String, sdp: String, suites: [MediaSuite], media: CallMediaKind, wanted: @escaping @MainActor () -> Bool,
        placing: @escaping @MainActor (String) -> Void
    ) async throws -> PlacedCall {
        starting += 1
        let call: OutgoingCall
        let endedAlready: Bool
        var rememberedEnd: CallLostError.End?
        do {
            let fingerprint: String
            do {
                fingerprint = try await identity(connectionId)
            } catch is CallMessageError {
                // A connection the app does not know: no call is placed.
                throw CallRefusedError(code: "not_found")
            }
            let mine: Int
            (call, mine) = try await placeOnce(connectionId, fingerprint, sdp, suites, media, wanted, placing)
            let remembered = endedWhileStarting.first { $0.callId == call.callId }
            rememberedEnd = remembered?.end
            endedAlready = remembered != nil || mine <= lostForStartsUpTo
            if endedAlready {
                // Ended before this start returned, or it may have been: not kept, and its key destroyed now.
                call.destroy()
            } else {
                placed.append((call.callId, call))
                while placed.count > Self.maxKept { placed.removeFirst().call.destroy() }
            }
        } catch let e as VaultOpError {
            endStart()
            throw CallRefusedError(code: e.code)
        } catch is CallMessageError {
            endStart()
            throw CallSecurityError("call.start")
        } catch {
            endStart()
            throw error
        }
        let held = endStart()
        if endedAlready {
            // It can no longer be answered. The machine ends it from its own held end for it if it has one (it may not: it holds
            // the oldest events, this the newest ends), and otherwise at the vault, showing it failed now rather than ringing
            // out. (More than ``maxEndedKept`` ends of other calls, a mailbox replayed after a reconnect for one, fail a good
            // call too: its key is gone either way.)
            throw CallLostError(callId: call.callId, end: rememberedEnd)
        }
        // An answer that overtook the vault's answer to `call.start`: checked now, as any answer.
        for h in held where h.callId == call.callId {
            if let a = await check(answer: h.message, callId: h.callId) { emitLate(a) }
        }
        return PlacedCall(callId: call.callId, exp: call.exp, servers: call.ice.servers, formTwo: call.formTwo)
    }

    /// (C2) A device that knows its vault to be C2 starts in form 2 too, naming the connection's key; nil for an S10 vault.
    /// Without that key no call is placed: form 1 alone would leave a relay by a shared connection undetected. The key and the
    /// fingerprint the call is pinned to ([shownAs]) are read apart, so they must be of one record: a key whose fingerprint is
    /// not the one shown (the list changed in between) places no call.
    private func formTwoKey(_ connectionId: String, shownAs fingerprint: String) async throws -> [UInt8]? {
        guard formTwo else { return nil }
        guard let k = await peerKey(connectionId) else {
            throw CallSecurityError("C2 vault without the connection's identity key: no call placed")
        }
        guard let f = try? IkFingerprint.format(k), Bytes.constantTimeEquals(Array(f.utf8), Array(fingerprint.utf8)) else {
            throw CallSecurityError("the connection's key is not the one shown: no call placed")
        }
        return k
    }

    /// The `call.start` of one tap, and the number of the start that placed it. (C2, VAULT-MESSAGING §10.10 "Signed
    /// key-exchange shares") A form 2 start refused `bad_request` is placed once more, with a new `call_id`, after this device
    /// has refreshed both keys it names (this vault's, read again by the start; the connection's, from the vault's list read
    /// again): an `identity.rotate` during the first start. Only once, in form 2 again, and only while the call is still
    /// [wanted]; a second refusal ends the call as the first would have.
    private func placeOnce( // swiftlint:disable:this function_parameter_count
        _ connectionId: String, _ fingerprint: String, _ sdp: String, _ suites: [MediaSuite], _ media: CallMediaKind,
        _ wanted: @escaping @MainActor () -> Bool, _ placing: @MainActor (String) -> Void
    ) async throws -> (OutgoingCall, Int) {
        // A hang-up or a lock meanwhile: `call.start` is not deposited again (0.97.0 §10.10 "Placing a call").
        let mayResend: @Sendable () async -> Bool = { await wanted() }
        let peerIk = try await formTwoKey(connectionId, shownAs: fingerprint)
        // One deadline for the tap: a re-place has only what is left of the first start's wait.
        let began = clock.elapsedMs()
        // Numbered just before `call.start` goes: an end lost before this cannot be this call's.
        startsBegun += 1
        let first = startsBegun
        do {
            // Hung up or locking before the call had its id: nothing is placed, so there is nothing to end.
            guard wanted() else { throw CallNotWantedError() }
            let callId = try gateway.newCallId()
            placing(callId)
            let call = try await gateway.start(
                connectionId: connectionId, callId: callId, pinnedFingerprint: fingerprint, sdp: sdp, suites: suites,
                media: media, peerIk: peerIk, timeout: nil, mayResend: mayResend
            )
            return (call, first)
        } catch let e as VaultOpError where peerIk != nil && e.code == "bad_request" {
            // After an `identity.rotate` the connection is shown by its new key: both are read again, together.
            guard let (shown, again) = try await refreshed(connectionId, wanted) else { throw e }
            // The first start's 30 s, less what it and the refresh took: none left, the call ends as the first refusal says.
            let left = CallLimits.startTimeout - Double(clock.elapsedMs() - began) / 1000
            guard left > 0 else { throw e }
            // Hung up or locking while the connection's key was read again (after the last check of the refresh): no second
            // `call.start`, as for the first.
            guard wanted() else { throw CallNotWantedError() }
            startsBegun += 1
            let mine = startsBegun
            let callId = try gateway.newCallId()
            placing(callId)
            let call = try await gateway.start(
                connectionId: connectionId, callId: callId, pinnedFingerprint: shown, sdp: sdp, suites: suites, media: media, peerIk: again,
                timeout: left, mayResend: mayResend
            )
            return (call, mine)
        }
    }

    /// The connection's fingerprint and key for the form 2 re-place, read after the connections are read again (at most
    /// ``refreshTimeout``); nil when the call is no longer [wanted], before or after the refresh. Never nil for a connection or
    /// key that is gone: then no call is placed at all, and never one in form 1.
    private func refreshed(_ connectionId: String, _ wanted: @MainActor () -> Bool) async throws -> (String, [UInt8])? {
        guard wanted() else { return nil }
        await within(Self.refreshTimeout, refreshConnections)
        guard wanted() else { return nil }
        // Gone meanwhile (removed, or ended by the other member): no call is placed, shown as for a connection the app does not
        // know, as on the first start (`not_found`: unavailable), not as a call that could not be encrypted.
        guard let shown = await pinned(connectionId) else { throw CallRefusedError(code: "not_found") }
        guard let k = try await formTwoKey(connectionId, shownAs: shown) else {
            throw CallSecurityError("the connection's identity key is gone: no call placed")
        }
        return (shown, k)
    }

    @discardableResult
    private func endStart() -> [(callId: String, message: VaultMessage)] {
        starting -= 1
        let held = heldAnswers
        if starting == 0 {
            heldAnswers.removeAll()
            endedWhileStarting.removeAll()
            lostForStartsUpTo = 0
        }
        return held
    }

    package func answer(callId: String, sdp: String, suites: [MediaSuite]) async throws -> MediaKeys {
        guard let i = ringingCalls.firstIndex(where: { $0.callId == callId }) else {
            throw CallSecurityError("no verified offer for this call")
        }
        let call = ringingCalls.remove(at: i).call
        // The suite was fixed when the offer was checked; an engine that cannot do it must not answer.
        guard suites.contains(call.negotiated.chosen) else { throw CallSecurityError("the engine cannot do the negotiated suite") }
        do {
            // An offer in form 2 proves the vault C2 for this call, whatever the probe has found yet.
            let keys = try handOver(try await gateway.answer(call, sdp: sdp, keepalive: formTwo || call.formTwo))
            remember(
                callId: call.callId, connectionId: call.connectionId, caller: false, peerDeviceIk: call.peerDeviceIk,
                formTwo: call.formTwo
            )
            return keys
        } catch is CallMessageError {
            throw CallSecurityError("call.answer")
        }
    }

    package func ringing(callId: String) async throws { try await gateway.ringing(callId) }

    package func keepalive(callId: String) async throws { try await gateway.keepalive(callId) }

    package func ice(callId: String, candidates: [CallCandidate]) async throws { try await gateway.ice(callId, candidates) }

    package func end(callId: String, reason: String) async throws {
        forget(callId)
        try await gateway.end(callId, reason: reason)
    }
}
