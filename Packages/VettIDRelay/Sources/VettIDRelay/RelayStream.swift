import Foundation
import VettIDCrypto

/// A collect session that delivers messages until it ends (RELAY-PROTOCOL §6.4).
public protocol CollectStream: Sendable {
    /// The messages; the sequence finishes when the session closes normally (1000) and throws a ``RelayError`` when it
    /// ends otherwise (`mailbox_unknown` for close code 4404, ``RelayError/closedByRelay(_:)`` for 1001 and 1013,
    /// `http_ping` or `http_ping_late` for one this side ended for an unanswered ping, `http_<status>` for a refused
    /// upgrade) or a transport error when it fails.
    var messages: AsyncThrowingStream<RelayMessage, Error> { get }
    /// Acks a message over the session; false if it is closed.
    func ack(_ msgID: String) async -> Bool
    func close()
}

/// A WebSocket collect session (§6.4) on `URLSessionWebSocketTask`: server frames are messages with the same lease as
/// long-poll; the client acks with `{"ack": msg_id}`. A malformed frame is dropped (the lease brings the message back).
/// Mirrors vettid-android `RelayStream`.
public final class RelayStream: CollectStream, @unchecked Sendable {
    public static let normalClosure = 1000
    /// The close of a relay that shuts down (vettid-relay closes every session with it on a restart or a deploy).
    public static let goingAway = 1001
    /// RELAY-PROTOCOL §7.2: a session closed with 1013 (`rate_limited`) backs off before it is opened again.
    public static let tryAgainLater = 1013
    public static let closeMailboxUnknown = 4404
    static let pingInterval: TimeInterval = 25

    public let messages: AsyncThrowingStream<RelayMessage, Error>
    private let task: URLSessionWebSocketTask

    /// [received]: called with a frame's `msg_id` as it is read from the socket, before it waits in the buffer for the consumer: the
    /// relay leased it then.
    public init(session: URLSession, request: URLRequest, received: @escaping @Sendable (String) -> Void = { _ in }) {
        let task = session.webSocketTask(with: request)
        self.task = task
        let pings = PingState()
        messages = AsyncThrowingStream { continuation in
            let reader = Task {
                while true {
                    let frame: URLSessionWebSocketTask.Message
                    do {
                        frame = try await task.receive()
                    } catch {
                        let response = task.response as? HTTPURLResponse
                        let headers = (response?.allHeaderFields ?? [:]).reduce(into: [String: String]()) { out, kv in
                            if let k = kv.key as? String, let v = kv.value as? String { out[k] = v }
                        }
                        continuation.finish(throwing: Self.closeError(
                            code: task.closeCode.rawValue, upgradeStatus: response?.statusCode ?? 0, upgradeHeaders: headers,
                            pingEnd: pings.ending, error: error
                        ))
                        return
                    }
                    let text: String? = switch frame {
                    case .string(let s): s
                    case .data(let d): String(bytes: d, encoding: .utf8)
                    @unknown default: nil
                    }
                    guard let text, let o = try? StrictJson.parseObject(Array(text.utf8)), let m = try? RelayMessage.parse(o) else {
                        continue
                    }
                    received(m.msgID)
                    continuation.yield(m)
                }
            }
            // (Chosen; not in the spec: RELAY-PROTOCOL says nothing of pings.) A ping every 25 s while the session is open keeps a
            // connection that an idle timeout on the path would drop alive, and tells a dead one by the failed ping.
            let keepalive = Self.keepalive(task, pings)
            continuation.onTermination = { _ in
                reader.cancel()
                keepalive.cancel()
            }
        }
        task.resume()
    }

    /// The ping every ``pingInterval``; a ping still unanswered at the next tick, or one that fails, ends the socket, so that
    /// `receive()` fails and the collector falls back. (After the app resumes from the background a late tick can end a
    /// live socket whose ping was never sent or answered in time; the only cost is a reconnect, and such an end is told as
    /// late, ``tickIsLate(_:)``, so that it does not add to the collector's pauses in a row.)
    private static func keepalive(_ task: URLSessionWebSocketTask, _ pings: PingState) -> Task<Void, Never> {
        // `ContinuousClock`, not `SuspendingClock`: it counts the time the phone was asleep, which is what tells a late tick.
        let clock = ContinuousClock()
        let start = clock.now
        return Task {
            await keepalive(
                pings, elapsed: { clock.now - start },
                sleep: { try? await Task.sleep(nanoseconds: UInt64($0 * 1e9)) },
                ping: { answer in task.sendPing { answer($0) } },
                end: { task.cancel(with: .goingAway, reason: nil) }
            )
        }
    }

    /// The keepalive's loop on its seams: [elapsed], the time on a clock that only moves forward; [sleep] for one interval;
    /// [ping], which sends a ping and calls back with its error (nil: answered); [end], which ends the socket. It returns
    /// when the session is to end (after [end]) or when cancelled.
    static func keepalive(
        _ pings: PingState,
        elapsed: @escaping @Sendable () -> Duration,
        sleep: @Sendable (TimeInterval) async -> Void,
        ping: @Sendable (@escaping @Sendable (Error?) -> Void) -> Void,
        end: @escaping @Sendable () -> Void
    ) async {
        while !Task.isCancelled {
            let slept = elapsed()
            await sleep(pingInterval)
            if Task.isCancelled { return }
            switch pings.tick(late: tickIsLate(elapsed() - slept)) {
            case .send: break
            case .end:
                end()
                return
            case .alreadyEnded:
                // Ended for a failed ping since the last tick: the socket was ended then.
                return
            }
            let sentAt = elapsed()
            ping { error in
                guard error != nil else {
                    pings.answered()
                    return
                }
                // A failure told more than a late tick's slack after its send can only have come after a suspension (the
                // next tick would have ended the session first otherwise): it is a late end. The socket is ended once, by
                // whichever end comes first.
                if pings.end(late: tickIsLate(elapsed() - sentAt)) { end() }
            }
        }
    }

    public func ack(_ msgID: String) async -> Bool {
        guard task.closeCode == .invalid else { return false }
        do {
            try await task.send(.string(JsonBuilder().string("ack", msgID).build()))
            return true
        } catch {
            return false
        }
    }

    public func close() { task.cancel(with: .normalClosure, reason: nil) }

    /// Whether a keepalive tick came [elapsed] after the one before late enough that the app was suspended in between: more
    /// than ``lateTick`` over the interval it slept (chosen; not in the spec). Its unanswered ping says nothing of the network.
    static func tickIsLate(_ elapsed: Duration) -> Bool { elapsed > .seconds(pingInterval + lateTick) }

    /// How much later than its interval a keepalive tick may come and still be on time.
    static let lateTick: TimeInterval = 5

    /// What a session that ended with close [code] reports: nothing for a normal closure, ``RelayError/closedByRelay(_:)``
    /// for a relay going away (1001) or a session closed to back off (1013), `mailbox_unknown` for 4404, a
    /// refused upgrade ([upgradeStatus] ≥ 400) as the relay's error parser reads its status and headers (`Retry-After`,
    /// RELAY-PROTOCOL §7.2; the body of a refused upgrade is not available to `URLSessionWebSocketTask`, so the code is
    /// `http_<status>`), a transport error otherwise.
    static func closeError(
        code: Int, upgradeStatus: Int = 0, upgradeHeaders: [String: String] = [:], pingEnd: PingState.End? = nil, error: Error
    ) -> Error? {
        // The relay's own end of the mailbox wins over ours (a 4404 racing a failed ping still ends the collection).
        if code == closeMailboxUnknown { return RelayError(status: 404, code: RelayError.mailboxUnknown) }
        // A socket this side ended for an unanswered ping is no transport failure of the path to hold against the socket for
        // minutes: it is collected by long-poll for the pause of a refusal, as when a resume made a tick late (chosen; not in
        // the spec).
        // A late tick's end ([pingEnd] `.late`) is told apart: it does not count as another socket pause in a row.
        if let pingEnd {
            return RelayError(status: 503, code: pingEnd == .late ? RelayError.pingLate : "http_ping", message: "ping unanswered")
        }
        switch code {
        case normalClosure: return nil
        // A relay that restarts closes with 1001 and one that sheds a session with 1013: both are collected by long-poll for
        // the jittered pause of a normal close (``MailboxCollector/closedNormally(lasted:refusals:)``), so that the phones
        // of a restarting relay don't all reopen together. They are told as failed rounds all the same: the relay may have
        // leased a frame it never wrote before it closed, which comes back only when its lease ends.
        case goingAway, tryAgainLater: return RelayError.closedByRelay(code)
        default:
            if upgradeStatus >= 400 { return RelayClient.error(HTTPAnswer(status: upgradeStatus, headers: upgradeHeaders, body: [])) }
            return code == 0 ? (error as? URLError) ?? URLError(.networkConnectionLost) : URLError(.networkConnectionLost)
        }
    }
}

/// Whether the last ping of a session was answered (``RelayStream``'s keepalive), and whether a ping end has to do with
/// a late tick (``RelayStream/tickIsLate(_:)``).
final class PingState: @unchecked Sendable {
    private let lock = NSLock()
    private var outstanding = false
    private var sentLate = false
    private var ended = false
    private var late = false

    /// A keepalive tick, [late] or not, in one locked step: when the ping before it is still unanswered the session is to
    /// end, and why is recorded at once (``end(late:)``), so that an answer coming in between can't change the cause.
    /// Else a ping is marked sent, and whether its tick was late is kept.
    func tick(late: Bool = false) -> Tick {
        lock.withLock {
            if ended { return .alreadyEnded }
            if outstanding {
                _ = endLocked(late: late)
                return .end
            }
            outstanding = true
            sentLate = late
            return .send
        }
    }

    /// What a tick is to do: send a ping, end the session (this tick ended it), or nothing (it was already ended).
    enum Tick: Equatable, Sendable { case send, end, alreadyEnded }

    func answered() { lock.withLock { outstanding = false } }

    /// The session is being ended by this side for a ping. It is late when [late] (the tick that ends it came late) or when
    /// the ping it ends for was sent at a late tick (after a resume the first tick is late and finds nothing outstanding:
    /// the ping it sends is the one left unanswered). The first end is the one kept: a ping's failure that comes after a
    /// tick ended the session changes nothing. True when this call is the one that ended it (its caller ends the socket).
    @discardableResult func end(late: Bool = false) -> Bool { lock.withLock { endLocked(late: late) } }

    private func endLocked(late: Bool) -> Bool {
        guard !ended else { return false }
        ended = true
        self.late = late || (outstanding && sentLate)
        return true
    }

    /// Why this side ended the session for a ping, read as one value (nil: it did not).
    enum End: Equatable, Sendable { case unanswered, late }

    var ending: End? { lock.withLock { ended ? (late ? .late : .unanswered) : nil } }
    var endedByUs: Bool { ending != nil }
    var endedLate: Bool { ending == .late }
}

/// What a ``MailboxCollector`` collects from: a relay client, or a fake in tests.
public protocol MailboxSource: Sendable {
    /// [sent]: called right before each attempt goes out.
    func collect(wait: TimeInterval, max: Int, sent: @escaping @Sendable () -> Void) async throws -> [RelayMessage]
    func ack(_ msgID: String) async throws
    func openStream() throws -> CollectStream
    /// As ``openStream()``, [received] called with each message's id when it is read from the session (the lease begins then),
    /// not when the consumer takes it.
    func openStream(received: @escaping @Sendable (String) -> Void) throws -> CollectStream
}

extension MailboxSource {
    public func openStream(received: @escaping @Sendable (String) -> Void) throws -> CollectStream { try openStream() }

    /// A collect with no use for its send time.
    public func collect(wait: TimeInterval, max: Int) async throws -> [RelayMessage] {
        try await collect(wait: wait, max: max, sent: {})
    }
}

/// The relay client as a ``MailboxSource``, streaming over [transport]'s session with its origin map.
public struct RelayMailbox: MailboxSource {
    public let client: RelayClient
    public let transport: HTTPTransport
    /// Whether a collect goes on a connection of its own (``RelayClient/collect(wait:max:attempts:sent:fresh:)``), asked
    /// for each.
    let fresh: @Sendable () -> Bool

    public init(client: RelayClient, transport: HTTPTransport, fresh: @escaping @Sendable () -> Bool = { false }) {
        self.client = client
        self.transport = transport
        self.fresh = fresh
    }

    /// One attempt: the collector retries its rounds itself, and a request whose answer was lost after the relay handed it
    /// messages must fail as such, not be retried into an empty answer while what it was handed stays leased.
    public func collect(wait: TimeInterval, max: Int, sent: @escaping @Sendable () -> Void) async throws -> [RelayMessage] {
        try await client.collect(wait: wait, max: max, attempts: 1, sent: sent, fresh: fresh())
    }
    public func ack(_ msgID: String) async throws { try await client.ack(msgID) }
    public func openStream() throws -> CollectStream { try openStream(received: { _ in }) }
    public func openStream(received: @escaping @Sendable (String) -> Void) throws -> CollectStream {
        RelayStream(
            session: transport.session, request: RelayClient.webSocket(transport.prepared(try client.streamRequest())), received: received
        )
    }
}

/// Thrown by a ``MailboxCollector`` handler for a message it cannot process yet but must not lose (a message of an
/// epoch whose `hs.fin` has not arrived, VAULT-MESSAGING §6.3): the collector does not ack it, so the relay delivers
/// it again after its lease.
public struct LeaveUnacked: Error, Sendable {
    public let reason: String

    public init(_ reason: String) { self.reason = reason }
}

/// Collects one mailbox until cancelled (RELAY-PROTOCOL §6.3, §6.4): each message goes to the handler, which processes
/// and persists it, and is acked only after the handler returns (at-least-once; the handler dedupes by msg_id). A
/// long-poll is re-issued immediately after every response. In ``Mode/webSocket`` the collector streams and falls back
/// to long-poll: for the refusal pause (5 s or the relay's retry_after, doubled per pause in a row up to [fallback], plus
/// a jitter) after a refused upgrade, a ping end or a normal close, and for [fallback] after a transport failure.
///
/// Transport errors, `429 rate_limited`, 5xx and a stale or replayed signature back off with jitter (0.25 s × 2ⁿ,
/// capped at 30 s). Terminal relay errors end ``run(_:)``: `mailbox_unknown` and every other client error. The owner
/// restarts it. Mirrors vettid-android `MailboxCollector`.
public struct MailboxCollector: Sendable {
    public enum Mode: Sendable { case longPoll, webSocket }

    static let base: TimeInterval = 0.25
    static let maxShift = 7
    static let maxDelay: TimeInterval = 30
    static let jitter: TimeInterval = 0.25
    /// A session that closes normally sooner than this after it opened counts as a failed connection.
    static let minSession: TimeInterval = 2
    /// A session the relay closes normally after holding at least this long starts the pauses in a row again; a shorter
    /// one adds to them, so that a relay that closes every few seconds backs off too. (Normal closes only: a failed
    /// session resets them after ``minSession``, a ping end after the fallback period.)
    static let heldSession: TimeInterval = 2 * RelayStream.pingInterval
    /// The most a socket pause is lengthened at random (and never more than a quarter of it), so that the phones a relay
    /// refused or closed don't all come back at the same moment (RELAY-PROTOCOL §7.2: backoff with jitter).
    static let pauseJitter: TimeInterval = 5

    let source: MailboxSource
    let mode: Mode
    let wait: TimeInterval
    /// How many messages one long-poll round asks for.
    let pollMax: Int
    let fallback: TimeInterval
    /// Seconds on a clock that only moves forward, the phone's sleep included: the sessions' lengths and the pauses' ends
    /// are read on it, so a change of the phone's date or time (backward too) neither keeps an old count of pauses in a
    /// row nor holds the socket off for longer (chosen; not in the spec).
    let uptime: @Sendable () -> TimeInterval
    let sleep: @Sendable (TimeInterval) async throws -> Void
    let random: @Sendable (ClosedRange<TimeInterval>) -> TimeInterval
    /// Called with true when a collect request goes out (a long-poll round, or a stream opened) and with false when it
    /// ended. A long poll answers at once when messages wait, so one that has been out a while found the mailbox empty.
    let onRequest: @Sendable (Bool) -> Void
    /// Called when a collect round succeeded after failed ones: the relay connection is back.
    let onRecovered: @Sendable () -> Void
    /// Called with the error of a collect round that failed (not one cancelled), before ``onRequest`` is called with false,
    /// and whether the round had been handed messages (some of them may stay leased, whatever the error).
    let onFailed: @Sendable (Error, Bool) -> Void
    /// Called when the relay may begin a lease of what it hands out: right before a long-poll round's request goes out
    /// (each attempt), with its `wait`, how long after it the relay may still hand something out; and with nil when a
    /// stream opens and as each frame is pushed (a stream may push, and lease, at any time while it is open, RELAY-PROTOCOL
    /// §6.4).
    let onSent: @Sendable (TimeInterval?) -> Void
    /// Called, with the round's send time on ``uptime``, after a long-poll round that was handed fewer messages than it asked for, each handled and acked: the mailbox was
    /// read to its end (a full batch may hide more). A WebSocket stream never says so (chosen; not in the spec).
    let onDrained: @Sendable (TimeInterval) -> Void
    /// Called with a stream frame's `msg_id` and true when it is received, and with false once it was handled and acked: one
    /// that is left unacked (``LeaveUnacked``) stays leased at the relay and is never closed.
    let onLeased: @Sendable (String, Bool) -> Void
    /// Called when a stream session ends, however it does (a normal close, an error, an ack that threw): what it leased and did not
    /// ack may be hidden at the relay for its visibility timeout.
    let onStreamEnd: @Sendable () -> Void

    public init(
        source: MailboxSource,
        mode: Mode = .longPoll,
        wait: TimeInterval = RelayClient.defaultWait,
        max: Int = RelayClient.defaultMax,
        fallback: TimeInterval = 300,
        uptime: @escaping @Sendable () -> TimeInterval = MailboxCollector.monotonicNow,
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(nanoseconds: UInt64($0 * 1e9)) },
        random: @escaping @Sendable (ClosedRange<TimeInterval>) -> TimeInterval = { TimeInterval.random(in: $0) },
        onRequest: @escaping @Sendable (Bool) -> Void = { _ in },
        onRecovered: @escaping @Sendable () -> Void = {},
        onFailed: @escaping @Sendable (Error, Bool) -> Void = { _, _ in },
        onSent: @escaping @Sendable (TimeInterval?) -> Void = { _ in },
        onDrained: @escaping @Sendable (TimeInterval) -> Void = { _ in },
        onLeased: @escaping @Sendable (String, Bool) -> Void = { _, _ in },
        onStreamEnd: @escaping @Sendable () -> Void = {}
    ) {
        self.source = source
        self.mode = mode
        self.wait = wait
        self.pollMax = max
        self.fallback = fallback
        self.uptime = uptime
        self.sleep = sleep
        self.random = random
        self.onRequest = onRequest
        self.onRecovered = onRecovered
        self.onFailed = onFailed
        self.onSent = onSent
        self.onDrained = onDrained
        self.onLeased = onLeased
        self.onStreamEnd = onStreamEnd
    }

    /// Seconds since an arbitrary start, the phone's sleep included (`CLOCK_MONOTONIC`): the default ``uptime``.
    @Sendable public static func monotonicNow() -> TimeInterval { Double(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1e9 }

    /// Runs until cancelled or a terminal relay error.
    public func run(_ handle: @Sendable (RelayMessage) async throws -> Void) async throws {
        var failures = 0
        var socketRefusals = 0
        var pollUntil = -TimeInterval.infinity
        while true {
            try Task.checkCancellation()
            let useSocket = mode == .webSocket && uptime() > pollUntil
            let started = uptime()
            do {
                try await round(useSocket: useSocket, handle)
                if useSocket {
                    pollUntil = socketClosed(since: started, refusals: &socketRefusals, failures: &failures)
                } else {
                    recovered(&failures)
                }
            } catch let e as RelayError where useSocket && e.isClosedByRelay {
                // A session the relay closed going away or to back off: told as failed (``round(useSocket:_:)``), then
                // paused as a normal close is, and no failure of the path (chosen; not in the spec).
                pollUntil = socketClosed(since: started, refusals: &socketRefusals, failures: &failures)
            } catch let e as RelayError {
                // An upgrade the relay refused (its code is the status's, not a relay code: 4404 is `mailbox_unknown`) is
                // collected by long-poll for the pause, whatever its status: the long-poll then meets the refusal's real
                // cause (a stale signature, a missing mailbox) and treats it as it does. Quota refusals are the long-poll's.
                let refused = useSocket && e.code.hasPrefix("http_")
                guard e.retryable || refused else { throw e }
                if !refused { failures += 1 }
                if useSocket {
                    // RELAY-PROTOCOL §7.2: a client whose upgrade is answered 429 collects by long-poll and tries the
                    // WebSocket again no sooner than retry_after, with backoff (chosen; not in the spec: 5 s, the
                    // relay's own retry_after, doubled per refusal up to the fallback period, when the answer names none), plus a jitter
                    // (``socketPause(_:_:)``).
                    // A socket that held for a while before it ended is not another refusal in a row, unless this side ended
                    // it for an unanswered ping (chosen; not in the spec; ``refusalsForPause(_:lasted:keepsCount:)``).
                    pollUntil = refusalPause(e, refused: refused, lasted: uptime() - started, refusals: &socketRefusals)
                    // The long-poll that follows at once is the wait; it backs off itself if it fails too.
                    continue
                }
                try await sleep(retryDelay(failures, e.retryAfterSeconds))
            } catch is URLError {
                // Transport failures only: a handler's own error (storage, decoding) ends the run, as in vettid-android.
                try Task.checkCancellation()
                if useSocket { pollUntil = transportFailed(lasted: uptime() - started, refusals: &socketRefusals) }
                failures += 1
                try await sleep(retryDelay(failures, 0))
            }
        }
    }

    /// A socket session begun at [started] that the relay closed (normally, going away or to back off): until when it is
    /// collected by long-poll (``closedNormally(lasted:refusals:)``). A session the relay closes at once is no connection:
    /// the relay isn't back, so [failures] stand. One that held is a round that reached the relay, whatever its close: a 1001
    /// or 1013 close tells a recovery only through this, never on its own (it is told as a failed round first).
    private func socketClosed(since started: TimeInterval, refusals: inout Int, failures: inout Int) -> TimeInterval {
        let lasted = uptime() - started
        let until = closedNormally(lasted: lasted, refusals: &refusals)
        if lasted >= Self.minSession { recovered(&failures) }
        return until
    }

    /// Until when a socket that [e] ended after [lasted] is collected by long-poll, with [refusals] the pauses in a row before
    /// it, and after it. A late tick's ping end (the app was suspended, ``RelayStream/tickIsLate(_:)``) is not one: it
    /// counts as a session that held (the pauses in a row start over) and adds nothing to them, so the next refusal pauses
    /// 5 s as after any held session.
    func refusalPause(_ e: RelayError, refused: Bool, lasted: TimeInterval, refusals: inout Int) -> TimeInterval {
        let late = e.code == RelayError.pingLate
        refusals = Self.refusalsForPause(refusals, lasted: lasted, keepsCount: refused && lasted < fallback && !late)
        defer { if !late { refusals += 1 } }
        return uptime() + socketPause(e, refusals)
    }

    /// Until when a socket that a transport failure ended after [lasted] is collected by long-poll: the fallback period
    /// (``transportPause()``). A session that held before it failed starts the pauses in a row over, as any other does
    /// (``refusalsForPause(_:lasted:keepsCount:)``); the failure itself adds nothing to them.
    func transportFailed(lasted: TimeInterval, refusals: inout Int) -> TimeInterval {
        refusals = Self.refusalsForPause(refusals, lasted: lasted)
        return uptime() + transportPause()
    }

    /// A round that reached the relay: [failures] in a row end, told once.
    private func recovered(_ failures: inout Int) {
        if failures > 0 { onRecovered() }
        failures = 0
    }

    /// Until when a session the relay closed normally after [lasted] is collected by long-poll; [refusals] is the count of
    /// pauses in a row (chosen; not in the spec):
    /// - closed at once (under ``minSession``): no connection, so a refusal pause, so that a relay that accepts and closes
    ///   doesn't draw a reconnect loop;
    /// - after it held (a relay restart, a deploy): a refusal pause, whose jitter keeps the phones of a restarting relay
    ///   from all reopening together. After ``heldSession`` or more it is the first pause (5 s; a refusal next pauses
    ///   10 s); a shorter session adds to the pauses in a row, so a relay that keeps closing backs off.
    func closedNormally(lasted: TimeInterval, refusals: inout Int) -> TimeInterval {
        if lasted >= Self.heldSession { refusals = 0 }
        defer { refusals += 1 }
        return uptime() + socketPause(Self.normalClose, refusals)
    }

    /// The refusals in a row that count towards the pause: none after a session that lasted ``minSession`` or more and
    /// then failed. [keepsCount] (an `http_` answer that came sooner than the fallback period) never resets them: an
    /// upgrade the relay refused (the time is the handshake's, not a session's), or a socket this side ended for an
    /// unanswered ping (`http_ping`), so that a network that keeps dropping the socket backs off to the fallback period
    /// instead of reconnecting every few seconds. A ping end after a session longer than the fallback period does reset
    /// them, so that an occasional one in a long run doesn't add up; so would an upgrade refusal that took that long,
    /// which is harmless (the next refusal pauses 5 s again).
    static func refusalsForPause(_ refusals: Int, lasted: TimeInterval, keepsCount: Bool = false) -> Int {
        !keepsCount && lasted >= minSession ? 0 : refusals
    }

    /// How long the long-poll stands in for a WebSocket that a transport failure ended (a relay that went away without a
    /// close frame): the fallback period, plus the same jitter as every other socket pause, so that the phones of a relay
    /// that dropped them don't all reopen together (chosen; not in the spec).
    func transportPause() -> TimeInterval { fallback + random(0...min(Self.pauseJitter, fallback / 4)) }

    /// The pause of a session the relay closed normally: a refusal's without a retry_after (5 s, doubled per refusal).
    static let normalClose = RelayError(status: 503, code: "closed")

    /// How long the long-poll stands in for a WebSocket that a retryable relay answer ended: the backoff, plus a jitter of
    /// up to a quarter of it (at most ``pauseJitter``).
    func socketPause(_ e: RelayError, _ refusals: Int) -> TimeInterval {
        let base = TimeInterval(e.retryAfterSeconds > 0 ? min(e.retryAfterSeconds, RelayError.maxRetryAfterSeconds) : 5)
        // Never shorter than the relay's own retry_after (RELAY-PROTOCOL §7.2), whatever the fallback period; the jitter
        // only lengthens it.
        let pause = max(base, min(base * Double(1 << min(refusals, Self.maxShift)), fallback))
        return pause + random(0...min(Self.pauseJitter, pause / 4))
    }

    private func round(useSocket: Bool, _ handle: @Sendable (RelayMessage) async throws -> Void) async throws {
        onRequest(true)
        defer { onRequest(false) }
        let handed = Handed()
        do {
            if useSocket { try await stream(handle, handed) } else { _ = try await poll(handle, handed) }
        } catch {
            if !Task.isCancelled { onFailed(error, handed.value) }
            throw error
        }
    }

    /// One long-poll round: collects, handles and acks each message. Returns how many arrived.
    public func pollOnce(_ handle: @Sendable (RelayMessage) async throws -> Void) async throws -> Int {
        try await poll(handle, Handed())
    }

    private func poll(_ handle: @Sendable (RelayMessage) async throws -> Void, _ handed: Handed) async throws -> Int {
        let sentAt = uptime()
        let msgs = try await source.collect(wait: wait, max: pollMax, sent: { [onSent, wait] in onSent(wait) })
        if !msgs.isEmpty { handed.set() }
        var all = true
        for m in msgs {
            if try await handled(m, handle) { try await source.ack(m.msgID) } else { all = false }
        }
        if all, msgs.count < pollMax { onDrained(sentAt) }
        return msgs.count
    }

    private func stream(_ handle: @Sendable (RelayMessage) async throws -> Void, _ handed: Handed) async throws {
        onSent(nil)
        let s = try source.openStream(received: { [onLeased] in onLeased($0, true) })
        defer {
            s.close()
            onStreamEnd()
        }
        for try await m in s.messages {
            onSent(nil)
            handed.set()
            onLeased(m.msgID, true)
            guard try await handled(m, handle) else { continue }
            if !(await s.ack(m.msgID)) { try await source.ack(m.msgID) }
            onLeased(m.msgID, false)
        }
    }

    /// Hands [m] to [handle]; false when the handler left it for redelivery (``LeaveUnacked``).
    private func handled(_ m: RelayMessage, _ handle: @Sendable (RelayMessage) async throws -> Void) async throws -> Bool {
        do {
            try await handle(m)
            return true
        } catch is LeaveUnacked {
            return false
        }
    }

    func retryDelay(_ failures: Int, _ retryAfterSeconds: Int) -> TimeInterval {
        if retryAfterSeconds > 0 { return Double(min(retryAfterSeconds, RelayError.maxRetryAfterSeconds)) + random(0...Self.jitter) }
        let cap = min(Self.base * Double(1 << min(failures, Self.maxShift)), Self.maxDelay)
        return random((cap / 2)...cap)
    }
}

/// Whether a collect round was handed messages (``MailboxCollector``).
final class Handed: @unchecked Sendable {
    private let lock = NSLock()
    private var on = false
    var value: Bool { lock.withLock { on } }
    func set() { lock.withLock { on = true } }
}

extension RelayError {
    /// The code of a socket this side ended for a ping left unanswered across a suspension (``RelayStream/tickIsLate(_:)``):
    /// no relay code, and no refusal in a row.
    static let pingLate = "http_ping_late"

    /// The end of a socket the relay closed with [code], 1001 (going away) or 1013 (back off): `closed_<code>`, no relay
    /// code and no refused upgrade.
    public static func closedByRelay(_ code: Int) -> RelayError {
        RelayError(status: 503, code: "\(closedPrefix)\(code)", message: "closed by the relay")
    }

    static let closedPrefix = "closed_"

    var isClosedByRelay: Bool { code.hasPrefix(Self.closedPrefix) }
}
