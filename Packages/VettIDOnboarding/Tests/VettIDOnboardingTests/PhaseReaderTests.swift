import Foundation
import Testing
import VettIDData
import VettIDDataTesting
@testable import VettIDOnboarding

/// The app's read of the phase: the launch, the foreground and protected data read only a start that could not read it; the
/// member's "Try again" (the start screen's too) is always answered.
@MainActor
@Suite struct PhaseReaderTests {
    final class Phase { var value = AppPhase.starting; var reads = 0 }

    func reader(_ phase: Phase, gate: TestDeferred<Void>? = nil) -> PhaseReader {
        PhaseReader(phase: { phase.value }, refresh: {
            phase.reads += 1
            try? await gate?.value()
        })
    }

    @Test func theLaunchReadsOnlyWhileTheStartCouldNotBeRead() async {
        let phase = Phase()
        let r = reader(phase)
        await r.ask()
        #expect(phase.reads == 1)
        phase.value = .locked
        await r.ask()
        #expect(phase.reads == 1, "a known phase is not read again by the foreground")
    }

    /// The start screen's "Try again" is the member's: it reads whatever phase the first read ended on.
    @Test func theStartScreensTryAgainIsAlwaysAnswered() async {
        let phase = Phase()
        phase.value = .locked
        let r = reader(phase)
        await r.tryAgain()
        #expect(phase.reads == 1)
    }

    /// Reads that each wait for their own gate, counting how many run at once.
    @MainActor final class Reads {
        var value = AppPhase.starting
        var count = 0
        var inFlight = 0
        var most = 0
        var gates: [TestDeferred<Void>] = []

        func read() async {
            count += 1
            inFlight += 1
            most = max(most, inFlight)
            let gate = TestDeferred<Void>()
            gates.append(gate)
            try? await gate.value()
            inFlight -= 1
        }

        func reader() -> PhaseReader { PhaseReader(phase: { self.value }, refresh: { await self.read() }) }
    }

    /// The extra read for an ask made during a read happens only while the phase is still unread, and for the member always.
    /// Each step waits for the read to have begun (entry) and for the ask to have joined it (join), so a reader that read
    /// beside a read under way fails here for certain, whatever the order the tasks run in.
    @Test func theExtraReadFollowsTheAsker() async throws {
        let reads = Reads()
        let r = reads.reader()
        let first = Task { await r.ask() }
        try #require(await eventually { reads.count == 1 }, "entry: the first read began")
        let foreground = Task { await r.ask() }
        try #require(await eventually { r.joined == 1 }, "join: the second ask joined the read under way")
        #expect(reads.count == 1 && reads.most == 1)
        reads.value = .locked // the first read ended on a known phase
        reads.gates[0].complete(())
        await first.value
        await foreground.value
        #expect(reads.count == 1 && reads.most == 1, "a cold start whose first read ended on a locked vault is not read again")
        // A member's Try again during a read: answered with one more read, whatever the phase, after the first.
        let member = Reads()
        member.value = .locked
        let r2 = member.reader()
        let again = Task { await r2.tryAgain() }
        try #require(await eventually { member.count == 1 })
        let tap = Task { await r2.tryAgain() }
        try #require(await eventually { r2.joined == 1 })
        #expect(member.count == 1)
        member.gates[0].complete(())
        try #require(await eventually { member.count == 2 })
        #expect(member.most == 1, "the extra read runs after the first, never beside it")
        member.gates[1].complete(())
        await again.value
        await tap.value
        #expect(member.count == 2 && member.most == 1 && !r2.running)
    }

    /// Many asks during a read: each joins it, none reads beside it, and one more read follows.
    @Test func manyAsksDuringAReadAreOneMoreRead() async throws {
        let reads = Reads()
        let r = reads.reader()
        let first = Task { await r.ask() }
        try #require(await eventually { reads.count == 1 })
        let asks = (0..<3).map { _ in Task { await r.ask() } }
        try #require(await eventually { r.joined == 3 })
        #expect(reads.count == 1 && reads.most == 1)
        reads.gates[0].complete(())
        try #require(await eventually { reads.count == 2 })
        reads.gates[1].complete(())
        await first.value
        for ask in asks { await ask.value }
        #expect(reads.count == 2 && reads.most == 1 && !r.running)
    }
}
