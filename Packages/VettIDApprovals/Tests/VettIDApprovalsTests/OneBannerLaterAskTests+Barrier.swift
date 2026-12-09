import Foundation
import Testing
@testable import VettIDApprovals
@testable import VettIDData

/// Owed banners (IOS-PLAN 0.1.96 §4.12): a passed check's replay barrier, the settings wait checked again after it, the 3 s
/// of a batch's later ask, what is kept as delivered, and the ledger's order.
extension OneBannerLaterAskTests {
    // MARK: - The replay barrier

    /// The real order: the check passes (the barrier up), the approvals are merged before the feed's full read, then the
    /// replay posts and its notification is handed over. The owed banner never shows: the replay's banner is the one banner.
    @Test func theBarrierFromTheCheckGivesOneBanner() async {
        let gate = TestGate()
        let b = heldBanner(gate)
        defer { gate.open() }
        b.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
        b.update(entries: [Self.a1], mayShow: false, text: { $0.key })
        b.replayBarrier(true)
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current == nil, "the approvals merged before the feed's full read: still waiting")
        b.replaying(kind: Self.signin, ref: "a1", itemID: "i1")
        b.replayBarrier(false)
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current == nil, "its posting is waited for")
        var replay = Note(kind: Self.signin, ref: "a1", connectionID: "c1")
        replay.replay = true
        #expect(await answerNow(b, replay) == .usual)
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current == nil && b.dueKeys.isEmpty, "delivered: one banner")
    }

    /// A failed `pending.list` read brings the barrier down: the shell is asked for an update, and the owed banner shows.
    @Test func aFailedReadEndsTheBarrierAndTheOwedBannerShows() async {
        let b = banner()
        b.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
        b.update(entries: [Self.a1], mayShow: false, text: { $0.key })
        b.replayBarrier(true)
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current == nil)
        let revision = b.revision
        b.replayBarrier(false)
        #expect(b.revision > revision, "the next update is asked for")
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1")
    }

    /// A lock or a reset ends the barrier with what was in flight.
    @Test func aResetEndsTheBarrier() async {
        let b = banner()
        b.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
        b.update(entries: [Self.a1], mayShow: false, text: { $0.key })
        b.replayBarrier(true)
        b.reset()
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1")
    }

    // MARK: - The settings wait, checked again after it

    /// A banner handed over while the settings read is under way: whatever happened to the request meanwhile (the feed
    /// cleared, its notification removed, the banner blocked, the ask ended) gives none, and nothing is delivered.
    @Test func whatChangedDuringTheSettingsWaitGivesNone() async {
        final class Settings: @unchecked Sendable { var shows: Bool? }
        final class Live { var blocked = false, posted = true }
        let cases: [(String, @MainActor (ArrivalBanner, Live) -> Void)] = [
            ("cleared", { b, _ in b.feedCleared() }),
            ("removed", { _, l in l.posted = false }),
            ("blocked", { _, l in l.blocked = true }),
            ("ended", { b, _ in b.update(entries: [Self.b1], mayShow: false, text: { $0.key }) }),
        ]
        for (name, change) in cases {
            let settings = Settings(), live = Live(), gate = TestGate(), reading = Flag()
            let b = banner(bannersShow: { settings.shows })
            b.choices.owed.settingsRead = {
                reading.on = true
                try? await gate.wait()
                settings.shows = true
            }
            b.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
            b.update(entries: [Self.a1, Self.b1], mayShow: false, text: { $0.key })
            #expect(b.choices.choices["auth:a1"] == .system, "\(name)")
            let task = Task {
                await b.choices.answer(
                    Note(kind: Self.signin, ref: "a1", connectionID: "c1"), blocked: { live.blocked }, active: { true },
                    posted: { live.posted }
                )
            }
            guard started(await waitUntil { reading.on }, task, "\(name): the settings wait") else {
                gate.open()
                return
            }
            change(b, live)
            gate.open()
            #expect(await task.value == .remove, "\(name)")
            #expect(!b.choices.isDelivered("auth:a1"), "\(name): nothing delivered")
        }
    }

    // MARK: - The 3 s of a batch's later ask

    /// A batch's later ask whose notification is handed over more than 3 s after its posting: late by its own ask's key (not
    /// the batch's first ask, delivered), so `[]`, and its owed in-app banner follows.
    @Test func aLaterAsksLateHandoffIsJudgedByItsOwnKey() async {
        let b = banner()
        await firstAsk(b, inApp: false)
        b.itemsChanged(Self.batch(2))
        b.update(entries: [Self.a1, Self.a2], mayShow: false, text: { $0.key })
        #expect(b.dueKeys == ["auth:a2"])
        b.choices.owed.now = { Samples.t0.addingTimeInterval(3.5) }
        var late = Self.later()
        late.postedAt = Samples.t0
        #expect(await answerNow(b, late) == .remove)
        b.update(entries: [Self.a1, Self.a2], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a2", "the owed banner")
    }

    // MARK: - What is kept as delivered

    /// A wipe or a vault lock forgets the delivered marks with the ledger.
    @Test func forgettingTheLedgerForgetsWhatWasDelivered() async {
        let b = banner(bannersShow: { true })
        b.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
        #expect(await ranOut(b, "a1") == .usual)
        b.update(entries: [Self.a1], mayShow: false, text: { $0.key })
        #expect(b.choices.isDelivered("auth:a1") && b.dueKeys.isEmpty)
        b.forget()
        // The list dropped with the vault takes the choice (and its reservation) with it; the key's own mark is forgotten.
        b.update(entries: [], mayShow: false, forgets: 1, loaded: false, text: { $0.key })
        #expect(!b.choices.isDelivered("auth:a1"))
    }

    /// At the cap, a key still open or owed is not evicted; the oldest other one is.
    @Test func theCapKeepsOpenAndOwedKeys() {
        let c = BannerChoices()
        c.listed([Self.a1], forgets: 0)
        c.owed.isOwed = { $0 == "auth:o1" }
        c.markDelivered(["auth:a1", "auth:o1"] + (0..<BannerChoices.deliveredCap).map { "k\($0)" })
        #expect(c.isDelivered("auth:a1") && c.isDelivered("auth:o1"))
        #expect(!c.isDelivered("k0") && !c.isDelivered("k1") && c.isDelivered("k2"))
    }

    // MARK: - The order

    /// A banner taken down before it could be seen goes back to its arrival place: of two with the same `exp`, the older
    /// still shows first.
    @Test func aBannerTakenDownKeepsItsArrivalOrder() async {
        let b = banner()
        let exp = Samples.t0.addingTimeInterval(60)
        let first = Self.signin("a1", exp: exp), second = Self.signin("b1", conn: "c2", exp: exp)
        b.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
        b.update(entries: [first], mayShow: false, text: { $0.key })
        b.arrived(kind: Self.signin, ref: "b1", itemID: "i2")
        b.update(entries: [first, second], mayShow: false, text: { $0.key })
        b.update(entries: [first, second], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1")
        b.update(entries: [first, second], mayShow: false, text: { $0.key })
        #expect(b.dueKeys == ["auth:a1", "auth:b1"], "back in its place")
        b.update(entries: [first, second], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1")
    }
}
