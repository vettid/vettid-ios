import Foundation
import Testing
@testable import VettIDRelay

extension MailboxCollectorTests {
    /// A round handed fewer messages than it asked for, each handled and acked, tells the mailbox was read to its end; a full
    /// batch, a message left for redelivery, or a handler that fails does not.
    @Test func aShortBatchHandledAndAckedTellsTheMailboxWasDrained() async throws {
        let drained = Recorder<String>()
        func collector(_ src: FakeSource, max: Int) -> MailboxCollector {
            MailboxCollector(source: src, max: max, uptime: { 42 }, onDrained: { drained.add("drained at \($0)") })
        }
        _ = try await collector(FakeSource([.messages([Self.msg("01A")])]), max: 2).pollOnce { _ in }
        #expect(drained.all == ["drained at 42.0"])
        _ = try await collector(FakeSource([.messages([])]), max: 2).pollOnce { _ in }
        #expect(drained.all.count == 2)
        _ = try await collector(FakeSource([.messages([Self.msg("01B"), Self.msg("01C")])]), max: 2).pollOnce { _ in }
        _ = try await collector(FakeSource([.messages([Self.msg("01D")])]), max: 2).pollOnce { _ in throw LeaveUnacked("early") }
        do {
            _ = try await collector(FakeSource([.messages([Self.msg("01E")])]), max: 2).pollOnce { _ in throw URLError(.timedOut) }
        } catch {}
        #expect(drained.all.count == 2)
    }

    /// A stream message is reported as leased when it is taken (and, by a source that tells it, when it is read from the session),
    /// closed when it is acked, left open when the handler leaves it unacked; the session's end is reported however it ends.
    @Test func streamLeasesAreReportedAndTheSessionsEndToo() async throws {
        let events = Recorder<String>()
        let stream = FakeStream([Self.msg("01A"), Self.msg("01B")], end: RelayError(status: 404, code: RelayError.mailboxUnknown))
        let src = FakeSource([], stream: stream)
        let collector = MailboxCollector(
            source: src, mode: .webSocket, sleep: { _ in },
            onLeased: { events.add("\($1 ? "open" : "closed") \($0)") }, onStreamEnd: { events.add("end") }
        )
        await #expect(throws: RelayError(status: 404, code: RelayError.mailboxUnknown)) {
            try await collector.run { m in if m.msgID == "01B" { throw LeaveUnacked("later") } }
        }
        #expect(events.all == ["open 01A", "closed 01A", "open 01B", "end"])
    }
}
