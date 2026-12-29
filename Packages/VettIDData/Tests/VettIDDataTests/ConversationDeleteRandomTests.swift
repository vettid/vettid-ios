import Foundation
import Testing
import VettIDCrypto
@testable import VettIDData
@testable import VettIDVault

/// A small seeded generator (SplitMix64): the same runs on every machine.
struct SeededRandom {
    private var state: UInt64

    init(seed: Int) { state = UInt64(truncatingIfNeeded: seed) &* 0x9E37_79B9_7F4A_7C15 &+ 1 }

    private mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// 0 up to [n], exclusive.
    mutating func int(_ n: Int) -> Int { Int(next() % UInt64(n)) }

    mutating func int(_ from: Int, _ until: Int) -> Int { from + int(until - from) }

    mutating func bool() -> Bool { int(2) == 1 }
}

/// Seeded random runs of a whole conversation's delete (VAULT-MESSAGING 0.101.4 §7.5): messages missed or swapped, another
/// device deleting, older pages, re-reads, deletes of one message, lost and `not_found` answers, changes while a delete runs.
/// Only what was displayed, came by the first load or as it arrived, or is below the oldest loaded message is ever deleted; a
/// success leaves nothing that was seen. Mirrors the random test of vettid-android `ConversationDeleteTest`.
@MainActor
@Suite struct ConversationDeleteRandomTests {
    static let runs = 1_500

    @Test func randomRunsDeleteNothingUnseen() async throws {
        var ends: [FailureKind?: Int] = [:]
        for seed in 1...Self.runs {
            let run = RandomRun(seed: seed)
            if let end = try await run.run() { ends[end.kind, default: 0] += 1 }
        }
        for k in [nil, FailureKind.conflict, .noResponse] {
            #expect((ends[k] ?? 0) > Self.runs / 20, "\(ends)")
        }
    }
}

@MainActor
private final class RandomRun {
    struct End { var kind: FailureKind? }

    let seed: Int
    var r: SeededRandom
    let vault = DeleteVault()
    let m: MessagesManager
    var next = 0
    var displayed = Set<String>()
    /// The ordinary ways here: the first load, older pages, what arrived, and what a read put below all that was here.
    var received = Set<String>()

    init(seed: Int) {
        self.seed = seed
        r = SeededRandom(seed: seed)
        let v = vault, c = ConnectionInfo(id: "c1", name: "Sam", state: .active)
        m = MessagesManager(ops: { v }, quietOps: { v }, connections: { [c] })
    }

    func shown() -> [String] { m.messages("c1").map(\.messageID) }

    func add() -> String {
        let id = "s\(seed)-\(next)"
        next += 1
        vault.vault.append(DeleteVault.msg(id))
        return id
    }

    func age(_ id: String) -> Int { Int(id.split(separator: "-").last ?? "0") ?? 0 }

    func event(_ type: String, _ body: String) {
        m.onEvent(VaultMessage(inner: Inner(id: Ulid.new(), type: type, ts: Date(), body: Array(body.utf8))))
    }

    func arrive(_ id: String) {
        received.insert(id)
        event(
            "message.new",
            #"{"connection_id":"c1","message_id":"\#(id)","direction":"in","text":"t","sent_at":"2026-12-27T12:00:00Z","#
                + #""delivered":false,"read":false}"#
        )
    }

    func otherDevice() {
        if vault.vault.isEmpty { return }
        if r.bool() {
            vault.vault.remove(at: r.int(vault.vault.count))
        } else {
            vault.vault.removeSubrange(0..<r.int(vault.vault.count))
        }
    }

    func look() {
        let held = shown()
        if held.isEmpty { return }
        let at = r.int(held.count)
        let rows = Array(held[at..<min(held.count, at + 2)])
        displayed.formUnion(rows)
        m.displayed("c1", ids: rows)
    }

    /// Makes a change and notes which of the messages it brought came in an ordinary way.
    func step() async {
        let held = shown()
        let oldest = m.seen("c1", shown: Set(held))?.oldestLoaded.map(age) ?? 0
        await change()
        await m.settleRereads()
        let now = shown()
        let lastHeld = now.lastIndex { held.contains($0) } ?? -1
        for (i, id) in now.enumerated() where !held.contains(id) && (i > lastHeld || age(id) < oldest) { received.insert(id) }
    }

    func change() async { // swiftlint:disable:this cyclomatic_complexity
        switch r.int(9) {
        case 0: arrive(add())
        case 1: for _ in 0..<r.int(1, 9) { _ = add() }
        case 2: otherDevice()
        case 3: try? await m.loadOlder("c1")
        case 4: event("sync.event", #"{"kind":"conversation.changed","connection_id":"c1"}"#)
        case 5: for id in [add(), add()].reversed() { arrive(id) }
        case 6: if let first = shown().first { try? await m.delete("c1", messageID: first) }
        default: look()
        }
    }

    func run() async throws -> End? {
        for _ in 0..<r.int(1, 9) { _ = add() }
        try await m.load("c1")
        received.formUnion(shown())
        look()
        for _ in 0..<r.int(12) { await step() }
        guard let s = m.seen("c1", shown: displayed) else { return nil }
        let shown = displayed
        for _ in 0..<r.int(3) { await step() }
        return End(kind: try await delete(s, shown))
    }

    func delete(_ s: SeenConversation, _ shown: Set<String>) async throws -> FailureKind? {
        let meanwhile: @MainActor () async -> Void = { [self] in
            if r.int(4) == 0 {
                if r.bool() { otherDevice() } else { arrive(add()) }
            }
        }
        var before: [String] = []
        var taken = Set<String>()
        vault.onRead = { await meanwhile() }
        vault.onDelete = { [self] in
            await meanwhile()
            before = vault.vault.map(\.messageID)
        }
        let answer = r.int(5)
        vault.onDeleted = { [self] in
            taken.formUnion(Set(before).subtracting(vault.vault.map(\.messageID)))
            if answer == 0 { throw DeleteVault.notFound() }
            if answer == 1 { throw VaultFailure(.noResponse) }
        }
        var failure: FailureKind?
        do {
            try await m.deleteConversation(s)
        } catch let e as VaultFailure {
            failure = e.kind
        }
        let oldest = s.oldestLoaded.map(age) ?? 0
        let unseen = taken.filter { !(shown.contains($0) || received.contains($0) && s.seen.contains($0) || age($0) < oldest) }
        #expect(unseen.isEmpty, "seed \(seed): \(unseen)")
        if failure == nil {
            let left = vault.vault.map(\.messageID).filter { s.seen.contains($0) || shown.contains($0) }
            #expect(left.isEmpty, "seed \(seed): seen and left \(left)")
        }
        return failure
    }
}
