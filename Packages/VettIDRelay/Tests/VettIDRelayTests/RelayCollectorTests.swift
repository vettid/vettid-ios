import Foundation
import Testing
@testable import VettIDRelay

/// More cases of the mailbox collector against fakes (``MailboxCollectorTests``).
extension MailboxCollectorTests {
    final class PauseClock: @unchecked Sendable {
        let lock = NSLock()
        var t = Date(timeIntervalSince1970: 1_000_000)
        var value: Date { lock.withLock { t } }
        var uptime: TimeInterval { value.timeIntervalSince1970 }
        func advance(_ s: TimeInterval) { lock.withLock { t = t.addingTimeInterval(s) } }
    }

    /// A socket this side ended for an unanswered ping is collected by long-poll for the refusal pause (5 s), not for the
    /// fallback's five minutes.
    @Test func aSocketEndedForAPingFallsBackForTheRefusalPause() async throws {
        let ended = RelayStream.closeError(code: 1001, pingEnd: .unanswered, error: URLError(.networkConnectionLost)) as? RelayError
        #expect(ended?.code == "http_ping")
        let clock = PauseClock()
        let src = FakeSource([.messages([Self.msg("01P")]), .messages([Self.msg("01Q")])], stream: FakeStream([], end: ended))
        let got = Recorder<String>()
        await #expect(throws: RelayError.self) {
            let collector = MailboxCollector(
                source: src, mode: .webSocket, uptime: { clock.uptime }, sleep: { clock.advance($0) }, random: { $0.lowerBound }
            )
            try await collector.run {
                got.add($0.msgID)
                if $0.msgID == "01P" { clock.advance(6) } // the long-poll round takes longer than the refusal pause
            }
        }
        // The socket is tried again after the 5 s pause (a second open); under the fallback's 300 s it would not be.
        #expect(got.all == ["01P", "01Q"] && src.streamOpens == 2)
        // The pause is the refusal's: the socket is tried again after 5 s, not 300 s.
        #expect(MailboxCollector(source: src, random: { $0.lowerBound }).socketPause(ended ?? RelayError(status: 503, code: "x"), 0) == 5)
    }

    /// A session that held for a while before it failed does not count as another refusal in a row.
    @Test func aLongSessionResetsTheRefusalsInARow() {
        #expect(MailboxCollector.refusalsForPause(5, lasted: 0.1) == 5)
        #expect(MailboxCollector.refusalsForPause(5, lasted: MailboxCollector.minSession) == 0)
        #expect(MailboxCollector.refusalsForPause(5, lasted: 60) == 0)
        let c = MailboxCollector(source: FakeSource([]), random: { $0.lowerBound })
        let lost = RelayError(status: 503, code: "http_503")
        #expect(c.socketPause(lost, MailboxCollector.refusalsForPause(6, lasted: 3_600)) == 5, "after hours on the socket: 5 s, not 300 s")
        #expect(c.socketPause(lost, 6) == 300)
    }

    /// A network that keeps dropping the socket (each ended by an unanswered ping, after a minute each) backs off to the
    /// fallback period: a ping end never resets the refusals in a row, however long the session held.
    @Test func aPingEndKeepsTheRefusalsInARow() {
        #expect(MailboxCollector.refusalsForPause(6, lasted: 3_600, keepsCount: true) == 6)
        let c = MailboxCollector(source: FakeSource([]), random: { $0.lowerBound })
        let ping = RelayError(status: 503, code: "http_ping")
        var refusals = 0
        var pauses: [TimeInterval] = []
        for _ in 0..<8 {
            refusals = MailboxCollector.refusalsForPause(refusals, lasted: 60, keepsCount: true)
            pauses.append(c.socketPause(ping, refusals))
            refusals += 1
        }
        #expect(pauses == [5, 10, 20, 40, 80, 160, 300, 300])
    }

    /// The same through the collector: three sessions of a minute, each ended by a ping; the second socket is tried after
    /// 5 s of long-poll, the third after 10 s (with the count reset, both would come after 5 s).
    @Test func socketsEndedByPingsBackOffInTheCollector() async throws {
        let gaps = await socketGaps(sessions: 3, held: 60, end: RelayError(status: 503, code: "http_ping"))
        #expect(gaps.count == 2 && gaps[0] > 5 && gaps[0] <= 6 && gaps[1] > 10 && gaps[1] <= 11, "\(gaps)")
    }

    /// The times the sockets' messages were handled, with [sessions] sockets that each hold [held] seconds (their message's
    /// handling) and then end with [end] (nil: closed normally); every long-poll round takes 1 s, and each pause's jitter
    /// is its largest with [fullJitter], else none. Gaps between them less [held] are the pauses, rounded up to the next
    /// whole round.
    func socketGaps(sessions: Int, held: TimeInterval, end: Error?, fullJitter: Bool = false) async -> [TimeInterval] {
        await socketGaps(Array(repeating: (held, end), count: sessions), fullJitter: fullJitter)
    }

    /// ``socketGaps(sessions:held:end:fullJitter:)`` with each socket's own hold and end: the gaps less the hold of the
    /// socket before each.
    func socketGaps(_ sessions: [(held: TimeInterval, end: Error?)], fullJitter: Bool = false) async -> [TimeInterval] {
        let clock = PauseClock()
        let sockets = sessions.indices.map { FakeStream([Self.msg("01S\($0)")], end: sessions[$0].end) }
        let polls = (0..<2_000).map { SourceStep.messages([Self.msg("01P\($0)")]) }
        let src = FakeSource(polls, stream: sockets[0], later: Array(sockets.dropFirst()))
        let opened = Recorder<Date>()
        let collector = MailboxCollector(
            source: src, mode: .webSocket, uptime: { clock.uptime }, sleep: { clock.advance($0) },
            random: { fullJitter ? $0.upperBound : $0.lowerBound }
        )
        await #expect(throws: RelayError.self) {
            try await collector.run {
                if $0.msgID.hasPrefix("01S"), let i = Int($0.msgID.dropFirst(3)) {
                    opened.add(clock.value)
                    clock.advance(sessions[i].held)
                } else {
                    clock.advance(1)
                }
            }
        }
        let times = opened.all
        return times.indices.dropFirst().map { times[$0].timeIntervalSince(times[$0 - 1]) - sessions[$0 - 1].held }
    }

    /// A session that held a minute and then closed normally (a relay restart) is collected by long-poll for the first
    /// refusal pause (5 s) and its jitter before the socket is tried again: not reopened at once, and reopened after it.
    @Test func aSessionClosedNormallyAfterItHeldPausesTheSocket() async throws {
        let gaps = await socketGaps(sessions: 3, held: 60, end: nil, fullJitter: true)
        #expect(gaps.count == 2 && gaps.allSatisfy { $0 > 6.25 && $0 <= 7.25 }, "5 s and 1.25 s of jitter each time: \(gaps)")
        #expect(MailboxCollector(source: FakeSource([]), random: { $0.lowerBound }).socketPause(MailboxCollector.normalClose, 0) == 5)
    }

    /// A relay that closes normally every few seconds backs off: a session shorter than ``MailboxCollector/heldSession``
    /// adds to the pauses in a row.
    @Test func aRelayThatKeepsClosingBacksOff() async throws {
        let gaps = await socketGaps(sessions: 4, held: 3, end: nil)
        #expect(gaps.count == 3 && gaps[0] > 5 && gaps[0] <= 6 && gaps[1] > 10 && gaps[1] <= 11 && gaps[2] > 20 && gaps[2] <= 21, "\(gaps)")
    }

    /// A ping end after a session longer than the fallback period starts the refusals in a row again: an occasional
    /// one in a long run is paused 5 s each time, not more each time.
    @Test func aPingEndAfterAVeryLongSessionResetsTheRefusals() async throws {
        let gaps = await socketGaps(sessions: 3, held: 400, end: RelayError(status: 503, code: "http_ping"))
        #expect(gaps.count == 2 && gaps.allSatisfy { $0 > 5 && $0 <= 6 }, "\(gaps)")
    }

    /// The relay's close code 4404 wins over this side's ping end: the collection ends with `mailbox_unknown`, and is not
    /// carried on by long-poll as a ping end would be.
    @Test func aMailboxUnknownCloseWinsOverAPingEnd() async throws {
        let gone = RelayError(status: 404, code: RelayError.mailboxUnknown)
        let lost = URLError(.networkConnectionLost)
        let ended = RelayStream.closeError(code: RelayStream.closeMailboxUnknown, pingEnd: .unanswered, error: lost)
        #expect(ended as? RelayError == gone)
        let src = FakeSource([.messages([Self.msg("01L")])], stream: FakeStream([], end: ended))
        let got = Recorder<String>()
        await #expect(throws: gone) {
            try await MailboxCollector(source: src, mode: .webSocket, sleep: { _ in }).run { got.add($0.msgID) }
        }
        #expect(got.all.isEmpty, "no long-poll after the mailbox's end")
    }

    /// A relay that restarts closes every session with 1001 (going away), and one that sheds a session with 1013: both
    /// take the jittered pause of a normal close, not the fixed fallback period, so the phones don't all reopen together.
    @Test func aRelayGoingAwayTakesTheJitteredPause() async throws {
        let lost = URLError(.networkConnectionLost)
        for code in [RelayStream.goingAway, RelayStream.tryAgainLater] {
            let e = RelayStream.closeError(code: code, error: lost) as? RelayError
            #expect(e?.code == "closed_\(code)" && e?.isClosedByRelay == true && e?.retryable == true, "\(code)")
            #expect(e?.status == 503, "a 5xx, so that the vault counts it as a cut")
        }
        #expect(RelayStream.closeError(code: RelayStream.normalClosure, error: lost) == nil)
        let ownEnd = RelayStream.closeError(code: RelayStream.goingAway, pingEnd: .unanswered, error: lost) as? RelayError
        #expect(ownEnd?.code == "http_ping", "this side's own ping end still wins")
        let end = RelayStream.closeError(code: RelayStream.goingAway, error: lost)
        let gaps = await socketGaps(sessions: 3, held: 60, end: end, fullJitter: true)
        #expect(gaps.count == 2 && gaps.allSatisfy { $0 > 6.25 && $0 <= 7.25 }, "5 s and 1.25 s of jitter each time: \(gaps)")
    }

    /// A session the relay closed going away (1001) or to back off (1013) is told as a failed round (`onFailed`), so that
    /// what the relay leased and never wrote is counted as cut; a normal close (1000) is not. Neither is a failure of the
    /// path: the long-poll that follows is not held back by a retry delay.
    @Test func aRelayCloseIsToldAsAFailedRound() async throws {
        let lost = URLError(.networkConnectionLost)
        for code in [RelayStream.goingAway, RelayStream.tryAgainLater, RelayStream.normalClosure] {
            let clock = PauseClock()
            let failed = Recorder<String>()
            let slept = Recorder<TimeInterval>()
            let recovered = Recorder<Int>()
            let end = RelayStream.closeError(code: code, error: lost)
            let src = FakeSource([.messages([Self.msg("01P")])], stream: FakeStream([Self.msg("01S")], end: end))
            await #expect(throws: RelayError.self) {
                try await MailboxCollector(
                    source: src, mode: .webSocket, uptime: { clock.uptime }, sleep: { slept.add($0); clock.advance($0) },
                    random: { $0.lowerBound }, onRecovered: { recovered.add(1) },
                    onFailed: { e, _ in failed.add((e as? RelayError)?.code ?? "\(e)") }
                ).run { if $0.msgID == "01S" { clock.advance(60) } }
            }
            let told = failed.all.filter { $0.hasPrefix(RelayError.closedPrefix) }
            #expect(told == (code == RelayStream.normalClosure ? [] : ["closed_\(code)"]), "\(code): \(failed.all)")
            #expect(slept.all.isEmpty, "\(code): no retry delay before the long-poll: \(slept.all)")
            #expect(recovered.all.isEmpty, "\(code): no failure of the path to recover from")
        }
    }

    /// A socket the relay closes at once, normally or going away, is no sign the relay is back: after a transport failure
    /// the recovery is told only once a round got through, not at that close.
    @Test func aSocketClosedAtOnceIsNoRecovery() async throws {
        let lost = URLError(.networkConnectionLost)
        for end in [nil, RelayStream.closeError(code: RelayStream.goingAway, error: lost)] {
            let clock = PauseClock()
            let events = Recorder<String>()
            let first = FakeStream([], end: lost)
            let src = FakeSource([.messages([Self.msg("01P")])], stream: first, later: [FakeStream([Self.msg("01S")], end: end)])
            await #expect(throws: RelayError.self) {
                try await MailboxCollector(
                    source: src, mode: .webSocket, fallback: 8, uptime: { clock.uptime }, sleep: { _ in clock.advance(10) },
                    random: { $0.lowerBound }, onRecovered: { events.add("recovered") }
                ).run { events.add($0.msgID) }
            }
            #expect(events.all == ["01S", "01P", "recovered"], "\(String(describing: end)): \(events.all)")
        }
    }

    /// A relay that keeps closing with 1001 every few seconds backs off as one that closes normally does.
    @Test func aRelayThatKeepsGoingAwayBacksOff() async throws {
        let end = RelayStream.closeError(code: RelayStream.goingAway, error: URLError(.networkConnectionLost))
        let gaps = await socketGaps(sessions: 4, held: 3, end: end)
        #expect(gaps.count == 3 && gaps[0] > 5 && gaps[0] <= 6 && gaps[1] > 10 && gaps[1] <= 11 && gaps[2] > 20 && gaps[2] <= 21, "\(gaps)")
    }

    /// A transport failure (a relay gone without a close frame) pauses the socket for the fallback period and the jitter.
    @Test func aTransportFailurePauseIsJittered() {
        #expect(MailboxCollector(source: FakeSource([]), random: { $0.lowerBound }).transportPause() == 300)
        #expect(MailboxCollector(source: FakeSource([]), random: { $0.upperBound }).transportPause() == 305)
        #expect(MailboxCollector(source: FakeSource([]), fallback: 8, random: { $0.upperBound }).transportPause() == 10)
    }

    /// A tick more than 5 s late (the app was suspended) ends the socket as late, and that end does not add to the
    /// pauses in a row: sessions of a minute each ended so pause 5 s each time, not 5 s, 10 s, 20 s.
    @Test func aLateTickPingEndDoesNotAddToThePauses() async throws {
        #expect(!RelayStream.tickIsLate(.seconds(RelayStream.pingInterval)))
        #expect(!RelayStream.tickIsLate(.seconds(RelayStream.pingInterval + RelayStream.lateTick)))
        #expect(RelayStream.tickIsLate(.seconds(RelayStream.pingInterval + RelayStream.lateTick) + .milliseconds(1)))
        let lost = URLError(.networkConnectionLost)
        let late = RelayStream.closeError(code: 0, pingEnd: .late, error: lost)
        #expect((late as? RelayError)?.code == RelayError.pingLate)
        let gaps = await socketGaps(sessions: 4, held: 60, end: late)
        #expect(gaps.count == 3 && gaps.allSatisfy { $0 > 5 && $0 <= 6 }, "\(gaps)")
    }

    /// The ping state's late flag: a late tick's end is late; so is an on-time tick's end of a ping a late tick sent (the
    /// common resume: the late tick finds nothing outstanding and sends one), and a failed send of such a ping; an on-time
    /// tick's end of an on-time ping is not. The first end is kept: a failed send after a late end doesn't clear it.
    @Test func thePingStateTellsALateEnd() {
        let lateTick = PingState()
        #expect(lateTick.tick(late: false) == .send)
        #expect(lateTick.tick(late: true) == .end)
        lateTick.end(late: true)
        #expect(lateTick.endedByUs && lateTick.endedLate)
        lateTick.end()
        #expect(lateTick.endedLate, "a later end changes nothing")

        let sentLate = PingState()
        #expect(sentLate.tick(late: true) == .send)
        #expect(sentLate.tick(late: false) == .end)
        sentLate.end(late: false)
        #expect(sentLate.endedLate, "the unanswered ping was sent at a late tick")

        let failedLate = PingState()
        #expect(failedLate.tick(late: true) == .send)
        failedLate.end()
        #expect(failedLate.endedLate, "the failed ping was sent at a late tick")

        let onTime = PingState()
        #expect(onTime.tick(late: true) == .send)
        onTime.answered()
        #expect(onTime.tick(late: false) == .send)
        #expect(onTime.tick(late: false) == .end)
        onTime.end(late: false)
        #expect(onTime.endedByUs && !onTime.endedLate, "the late tick's ping was answered")
        #expect(!PingState().endedLate && !PingState().endedByUs)
    }

    /// A late tick's ping end adds nothing to the pauses in a row: after it, a real refusal still pauses 5 s (not 10 s),
    /// and the one after that 10 s.
    @Test func aLateEndThenARefusalPausesFromTheStart() async throws {
        let late = RelayStream.closeError(code: 0, pingEnd: .late, error: URLError(.networkConnectionLost))
        let refused = RelayError(status: 503, code: "http_503")
        let gaps = await socketGaps([(60, late), (0, refused), (0, refused), (0, nil)])
        #expect(gaps.count == 3 && gaps[0] > 5 && gaps[0] <= 6 && gaps[1] > 5 && gaps[1] <= 6 && gaps[2] > 10 && gaps[2] <= 11, "\(gaps)")
    }

    /// A session that held a minute and then failed on the transport starts the pauses in a row over: two short refusals
    /// pause 5 s and 10 s, the transport failure the fallback period, and the refusal after it 5 s again (not 20 s).
    @Test func aHeldSessionLostOnTheTransportStartsThePausesOver() async throws {
        let refused = RelayError(status: 503, code: "http_503")
        let lost = URLError(.networkConnectionLost)
        let gaps = await socketGaps([(0, refused), (0, refused), (60, lost), (0, refused), (0, nil)])
        #expect(gaps.count == 4 && gaps[0] > 5 && gaps[0] <= 6 && gaps[1] > 10 && gaps[1] <= 11, "\(gaps)")
        #expect(gaps[2] >= 300 && gaps[3] > 5 && gaps[3] <= 6, "\(gaps)")
    }

    /// The ping end is read from the ping state as one value, whatever order its writers came in: a late tick's end stays
    /// late when its ping's failure comes after it, and an on-time tick's end of a ping a late tick sent is late.
    @Test func theCloseReadsThePingStatesFirstEnd() {
        let lost = URLError(.networkConnectionLost)
        let lateTick = PingState()
        #expect(lateTick.tick(late: false) == .send)
        #expect(lateTick.tick(late: true) == .end)
        lateTick.end(late: true)
        lateTick.end()
        #expect(lateTick.ending == .late)
        #expect((RelayStream.closeError(code: RelayStream.goingAway, pingEnd: lateTick.ending, error: lost) as? RelayError)?.code
            == RelayError.pingLate)
        let resumed = PingState()
        #expect(resumed.tick(late: true) == .send)
        #expect(resumed.tick(late: false) == .end)
        resumed.end(late: false)
        #expect((RelayStream.closeError(code: 0, pingEnd: resumed.ending, error: lost) as? RelayError)?.code == RelayError.pingLate)
        let onTime = PingState()
        #expect(onTime.tick(late: false) == .send)
        onTime.end()
        #expect((RelayStream.closeError(code: 0, pingEnd: onTime.ending, error: lost) as? RelayError)?.code == "http_ping")
        #expect(RelayStream.closeError(code: RelayStream.normalClosure, pingEnd: PingState().ending, error: lost) == nil)
    }

    /// A socket the relay closes with 1001 or 1013 before it delivered anything is a failed round all the same: `onFailed`
    /// with nothing handed and a 503 (a cut for the vault), then the request's end, in that order.
    @Test func aRelayCloseBeforeAnyFrameIsAFailedRound() async throws {
        for code in [RelayStream.goingAway, RelayStream.tryAgainLater] {
            let events = Recorder<String>()
            let end = RelayStream.closeError(code: code, error: URLError(.networkConnectionLost))
            let src = FakeSource([], stream: FakeStream([], end: end))
            await #expect(throws: RelayError.self) {
                try await MailboxCollector(
                    source: src, mode: .webSocket, sleep: { _ in },
                    onRequest: { events.add($0 ? "out" : "in") },
                    onFailed: { e, handed in
                        let r = e as? RelayError
                        events.add("failed \(r?.code ?? "\(e)") \(r?.status ?? 0) handed=\(handed)")
                    }
                ).run { _ in }
            }
            #expect(Array(events.all.prefix(3)) == ["out", "failed closed_\(code) 503 handed=false", "in"], "\(code): \(events.all)")
        }
    }

    /// The edges: a normal close after exactly ``MailboxCollector/heldSession`` starts the pauses over, one just short
    /// of it adds to them; a ping end just short of the fallback period keeps the count, one after exactly it resets it.
    @Test func thePauseCountEdges() async throws {
        let c = MailboxCollector(source: FakeSource([]), uptime: { 0 }, random: { $0.lowerBound })
        var refusals = 3
        _ = c.closedNormally(lasted: MailboxCollector.heldSession, refusals: &refusals)
        #expect(refusals == 1, "reset to 0, then this pause counted")
        refusals = 3
        _ = c.closedNormally(lasted: MailboxCollector.heldSession - 0.001, refusals: &refusals)
        #expect(refusals == 4)
        let ping = RelayError(status: 503, code: "http_ping")
        let short = await socketGaps(sessions: 3, held: c.fallback - 0.001, end: ping)
        #expect(short.count == 2 && short[0] > 5 && short[0] <= 6 && short[1] > 10 && short[1] <= 11, "\(short)")
        let held = await socketGaps(sessions: 3, held: c.fallback, end: ping)
        #expect(held.count == 2 && held.allSatisfy { $0 > 5 && $0 <= 6 }, "\(held)")
    }

    /// A slow upgrade refusal (3 s each, a late 429) is no session that held: repeated, the pause still backs off to 300 s.
    @Test func aSlowUpgradeRefusalStillBacksOff() {
        let c = MailboxCollector(source: FakeSource([]), random: { $0.lowerBound })
        let refusal = RelayError(status: 429, code: "http_429")
        var refusals = 0
        var pause: TimeInterval = 0
        for _ in 0..<10 {
            refusals = MailboxCollector.refusalsForPause(refusals, lasted: 3, keepsCount: true)
            pause = c.socketPause(refusal, refusals)
            refusals += 1
        }
        #expect(pause == 300)
        #expect(MailboxCollector.refusalsForPause(4, lasted: 3, keepsCount: true) == 4)
        #expect(MailboxCollector.refusalsForPause(4, lasted: 3, keepsCount: false) == 0, "a real session of 3 s does reset")
    }

    /// The ack over the socket comes after the handler returned (the message is stored first).
    @Test func theSocketAckComesAfterTheHandlerReturned() async throws {
        let stream = FakeStream([Self.msg("01K")], end: RelayError(status: 404, code: RelayError.mailboxUnknown))
        let src = FakeSource([], stream: stream)
        let ackedWhenHandled = Recorder<Int>()
        await #expect(throws: RelayError.self) {
            try await MailboxCollector(source: src, mode: .webSocket, sleep: { _ in }).run { _ in
                ackedWhenHandled.add(stream.acked.count)
                try await Task.sleep(for: .milliseconds(50))
                ackedWhenHandled.add(stream.acked.count)
            }
        }
        #expect(ackedWhenHandled.all == [0, 0], "no ack while the handler runs")
        #expect(stream.acked == ["01K"], "acked once it returned")
    }

    /// RELAY-PROTOCOL §7.2's backoff with jitter: every socket pause is lengthened at random by up to a quarter of it (at
    /// most 5 s), never shortened, so the relay's retry_after stays the floor.
    @Test func everySocketPauseIsJitteredAboveItsFloor() {
        let low = MailboxCollector(source: FakeSource([]), random: { $0.lowerBound })
        let high = MailboxCollector(source: FakeSource([]), random: { $0.upperBound })
        let told = RelayError(status: 429, code: "http_429", retryAfterSeconds: 7)
        #expect(low.socketPause(told, 0) == 7 && high.socketPause(told, 0) == 8.75)
        let shed = RelayError(status: 503, code: "http_503")
        #expect(low.socketPause(shed, 0) == 5 && high.socketPause(shed, 0) == 6.25)
        #expect(low.socketPause(shed, 20) == 300 && high.socketPause(shed, 20) == 305, "at most 5 s more")
        #expect(high.socketPause(MailboxCollector.normalClose, 1) == 12.5)
    }

    /// Every failed round is told (`onFailed`) before the request is marked ended, the terminal one too; the rounds that
    /// succeed are not.
    @Test func everyFailedRoundIsTold() async throws {
        let src = FakeSource([
            .error(URLError(.networkConnectionLost)), .messages([]), .error(RelayError(status: 503, code: "internal")),
        ])
        let told = Recorder<String>()
        let ended = Recorder<Bool>()
        await #expect(throws: RelayError.self) {
            try await MailboxCollector(
                source: src, sleep: { _ in }, onRequest: { ended.add($0) },
                onFailed: { e, _ in told.add((e as? RelayError)?.code ?? "transport \(ended.all.last == true)") }
            ).run { _ in }
        }
        #expect(told.all == ["transport true", "internal", RelayError.mailboxUnknown], "\(told.all)")
    }

    /// A round handed messages whose ack is refused (a 4xx) mid-batch tells it was handed them: the rest stays leased.
    @Test func aRoundHandedMessagesTellsSoWhenItFails() async throws {
        let src = FakeSource([.messages([Self.msg("01A"), Self.msg("01B")])])
        src.ackError = RelayError(status: 403, code: "forbidden")
        let told = Recorder<Bool>()
        await #expect(throws: RelayError.self) {
            try await MailboxCollector(source: src, sleep: { _ in }, onFailed: { _, handed in told.add(handed) }).run { _ in }
        }
        #expect(told.all == [true], "\(told.all)")
    }

    /// Over the stream, a send time is taken when it opens and as each message is pushed, marked as the stream's (it may
    /// push, and lease, at any time while open).
    @Test func aStreamTellsASendTimeForEachPush() async throws {
        let end = RelayError(status: 404, code: RelayError.mailboxUnknown)
        let src = FakeSource([], stream: FakeStream([Self.msg("01A"), Self.msg("01B")], end: end))
        let sent = Recorder<TimeInterval?>()
        await #expect(throws: RelayError.self) {
            try await MailboxCollector(source: src, mode: .webSocket, sleep: { _ in }, onSent: { sent.add($0) }).run { _ in }
        }
        #expect(sent.all == [nil, nil, nil], "the open and two pushes: \(sent.all)")
    }
}
