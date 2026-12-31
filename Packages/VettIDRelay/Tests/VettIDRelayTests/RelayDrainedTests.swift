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
}
