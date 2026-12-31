import Foundation
import Testing
import VettIDCrypto
import VettIDRelay
@testable import VettIDVault

/// What rule C finds in a rekey under an older epoch, in a message whatever its order, with the seen store full; the marks of a
/// replacement of the vault's keys (VAULT-MESSAGING §3.4.1 rule C; the marks are chosen, not in the spec).
extension VaultDeviceTests {
    private func record(_ d: VaultDevice) -> VaultRecord? { d.mem.withLock { d.st.vault } }
    private func b64(_ k: Ed25519PrivateKey) -> String { Base64s.encodeStd(k.publicKey) }

    // MARK: an older epoch

    /// A rekey under an epoch that is neither current nor confirmed is dropped, but a second successor in its links is recorded.
    @Test func aSecondSuccessorInARekeyUnderAnOlderEpochIsRecorded() async throws {
        let (d, v) = try await pairedDevice()
        let (k1, k2) = (try NextKey(), try NextKey())
        // The rekey is made under the first epoch, and arrives after two established rekeys: neither current nor confirmed.
        let old = try Initiator.create(InitiatorConfig(
            purpose: .rekey, ctx: "", identity: k2.ik, staticKem: k2.kem.publicKey, relay: v.principal.relay,
            rotations: [try link(v.ik, k2)], responderIk: d.identityKey, responderEk: nil, responderRelayKey: d.relayAddr.pk,
            current: try #require(v.keyring.current()), policy: .vaultToDevice, now: nil
        ))
        for _ in 0..<2 {
            let ini = try v.rekey(d)
            try await d.handle(v.msg(ini.envelope))
            try await finish(ini, v, d)
        }
        try await d.handle(try rotate(v, try link(v.ik, k1)))
        try await d.handle(v.msg(old.envelope))
        #expect(record(d)?.keyConflict == KeyConflict(old: b64(v.ik), first: b64(k1.ik), second: b64(k2.ik)))
        #expect(try d.vaultIdentityKey() == k1.ik.publicKey)
    }

    // MARK: the order of a message, and the store being full

    @Test func aMessageWhoseLinksComeBeforeTheKeyTheyStartAtStillFindsTheConflict() async throws {
        let (d, v) = try await pairedDevice()
        let (k1, a, b) = (try NextKey(), try NextKey(), try NextKey())
        let links = [try link(k1.ik, a), try link(k1.ik, b), try link(v.ik, k1)]
        let verdict = try d.mem.withLock { try d.judgeLinksLocked(links, follow: false) }
        #expect(verdict.conflict == KeyConflict(old: b64(k1.ik), first: b64(a.ik), second: b64(b.ik)))
    }

    @Test func twoSuccessorsAreAConflictWithTheSeenStoreFull() async throws {
        let (d, v) = try await pairedDevice()
        // 32 seen links from keys of the vault's chain fill the store.
        var keys = [try NextKey()]
        var chain = [try link(v.ik, keys[0])]
        for i in 1..<32 {
            keys.append(try NextKey())
            chain.append(try link(keys[i - 1].ik, keys[i]))
        }
        try d.mem.withLock { d.recordLinksLocked(try d.judgeLinksLocked(chain, follow: false)) }
        #expect(record(d)?.seenLinks?.count == 32)
        let (x, y) = (try NextKey(), try NextKey())
        let last = keys[31]
        let verdict = try d.mem.withLock { try d.judgeLinksLocked([try link(last.ik, x), try link(last.ik, y)], follow: false) }
        #expect(verdict.conflict?.second == Base64s.encodeStd(y.ik.publicKey) && verdict.seen.count == 32)
    }

    // MARK: the marks of a replacement

    private struct Standing {
        let device: VaultDevice
        let vault: FakeVault
        let first: NextKey
    }

    private func conflicted() async throws -> Standing {
        let (d, v) = try await pairedDevice()
        let (k1, k2) = (try NextKey(), try NextKey())
        try await d.handle(try rotate(v, try link(v.ik, k1)))
        try await d.handle(try rotate(v, try link(v.ik, k2)))
        #expect(d.vaultKeysNotice == .conflict)
        return Standing(device: d, vault: v, first: k1)
    }

    /// A request that never went out leaves no mark: its answer is "not sent", and a later link ends nothing.
    @Test func aRequestHeldBeforeItWentOutLeavesNoMark() async throws {
        let c = try await conflicted()
        let (d, v, k1) = (c.device, c.vault, c.first)
        // The mark is set only when the request itself goes out; one held by the gate is answered false at once.
        await d.keysReplaceSent(id: "r1", ts: Date())
        await d.keysReplaceAnswered(id: "r1", ok: false)
        #expect(record(d)?.replacing == nil)
        try await d.handle(try rotate(v, try link(k1.ik, try NextKey())))
        #expect(d.vaultKeysNotice == .conflict)
    }

    /// A refusal puts back the mark that stood before: an earlier request without an answer may have been carried out.
    @Test func aRefusalRestoresAnEarlierUnansweredRequestsMark() async throws {
        let c = try await conflicted()
        let (d, v, k1) = (c.device, c.vault, c.first)
        let at = Date()
        await d.keysReplaceSent(id: "r1", ts: at) // no answer
        let marked = record(d)?.replacingMs
        await d.keysReplaceSent(id: "r2", ts: at.addingTimeInterval(5))
        await d.keysReplaceAnswered(id: "r2", ok: false)
        #expect(record(d)?.replacing == record(d)?.keyConflict && record(d)?.replacingMs == marked && marked != nil)
        try await d.handle(try rotate(v, try link(k1.ik, try NextKey())))
        #expect(d.vaultKeysNotice == nil)
    }

    /// An `ok` ends nothing by itself: the mark stays, and a refusal for the same id afterwards puts nothing back.
    @Test func anOkEndsNothingByItself() async throws {
        let c = try await conflicted()
        let d = c.device
        await d.keysReplaceSent(id: "r1", ts: Date())
        await d.keysReplaceAnswered(id: "r1", ok: true)
        #expect(d.vaultKeysNotice == .conflict && record(d)?.replacing != nil)
        await d.keysReplaceAnswered(id: "r1", ok: false)
        #expect(d.vaultKeysNotice == .conflict && record(d)?.replacing != nil)
    }

    /// The phone followed the copy's link first, so the vault's own is the conflict. An `ok` leaves it, and the phone cannot follow
    /// its own vault: the day of refused rekeys, once proved, shows the unconfirmed keys instead of the conflict.
    @Test func aConflictThatAnOkLeavesIsToldAsUnconfirmedOnceTheDayIsProved() async throws {
        let clock = Box(Date())
        let store = InMemoryDeviceStateStore()
        let (d, v) = try await pairedDevice(store: store, cfg: config(store, now: { clock.value }))
        let (kx, k1, k2) = (try NextKey(), try NextKey(), try NextKey())
        let (l0x, l01, l12) = (try link(v.ik, kx), try link(v.ik, k1), try link(k1.ik, k2))
        try await d.handle(try rotate(v, l0x)) // the copy's link, followed first
        try await d.handle(try rotate(v, l01)) // the vault's own: the conflict
        #expect(d.vaultKeysNotice == .conflict)
        await d.keysReplaceSent(id: "r1", ts: Date())
        await d.keysReplaceAnswered(id: "r1", ok: true)
        #expect(d.vaultKeysNotice == .conflict)
        // The vault's rekey with its whole chain is refused (the conflict is said already): the day starts.
        try await d.handle(v.msg(try rekey(v, d, as: k2, links: [l01, l12]).envelope))
        #expect(await relay.noDeposit(within: 0.2))
        #expect(record(d)?.rekeyRefusedMs != nil)
        clock.value = clock.value.addingTimeInterval(48 * 3600)
        #expect(d.vaultKeysNotice == .conflict)
        d.collectDrained(sentAt: .greatestFiniteMagnitude)
        #expect(d.vaultKeysNotice == .unconfirmed && record(d)?.keyConflict != nil)
    }

    /// A link seen before the request and followed after it ends nothing; one that was not among the seen links does.
    @Test func aLinkSeenBeforeTheRequestAndFollowedAfterItEndsNothing() async throws {
        let (d, v) = try await pairedDevice()
        let (k1, k2, k3) = (try NextKey(), try NextKey(), try NextKey())
        let l01 = try link(v.ik, k1)
        try await d.handle(try rotate(v, l01))
        // The vault's link from k1 is seen (in a refused rekey), not followed; then a second successor of v.ik is the conflict.
        let l12 = try link(k1.ik, k2)
        try await d.handle(v.msg(try rekey(v, d, as: try NextKey(), links: [l01, l12]).envelope))
        try await d.handle(try rotate(v, try link(v.ik, k3)))
        #expect(d.vaultKeysNotice == .conflict)
        #expect(record(d)?.seenLinks?.contains { $0.old == b64(k1.ik) && $0.new == b64(k2.ik) } == true)
        await d.keysReplaceSent(id: "r1", ts: Date())
        await d.keysReplaceAnswered(id: "r1", ok: true)
        try await d.handle(try rotate(v, l12)) // seen before the request, followed after it
        #expect(d.vaultKeysNotice == .conflict)
        try await d.handle(try rotate(v, try link(k2.ik, try NextKey()))) // not seen then
        #expect(d.vaultKeysNotice == nil)
    }

    /// A link made before the request ends nothing; one after it (60 s allowed for the clocks) ends the conflict. The request is
    /// stamped with the vault's time as the phone knows it (the keys' clock), the one the link's `ts` is on.
    @Test func aLinkMadeBeforeTheRequestEndsNothingAndOneAfterItDoes() async throws {
        let c = try await conflicted()
        let (d, v, k1) = (c.device, c.vault, c.first)
        // The vault's clock, as the keys show it, is 120 s ahead of the link's `ts`.
        d.mem.withLock { d.noteKeyTimeLocked(Date().addingTimeInterval(120)) }
        await d.keysReplaceSent(id: "r1", ts: Date())
        try await d.handle(try rotate(v, try link(k1.ik, try NextKey())))
        #expect(d.vaultKeysNotice == .conflict && record(d)?.replacing != nil)
        // The same on the other side of the bound: 30 s before is within the 60 s.
        let c2 = try await conflicted()
        let (d2, v2, k1b) = (c2.device, c2.vault, c2.first)
        d2.mem.withLock { d2.noteKeyTimeLocked(Date().addingTimeInterval(30)) }
        await d2.keysReplaceSent(id: "r1", ts: Date())
        try await d2.handle(try rotate(v2, try link(k1b.ik, try NextKey())))
        #expect(d2.vaultKeysNotice == nil)
    }

    /// A phone 3 minutes ahead of the vault: the mark is on the vault's clock, so its own link still ends the conflict.
    @Test func aPhoneThreeMinutesAheadStillSeesTheVaultsLinkEndTheConflict() async throws {
        let store = InMemoryDeviceStateStore()
        let (d, v) = try await pairedDevice(store: store, cfg: config(store, now: { Date().addingTimeInterval(180) }))
        let (k1, k2) = (try NextKey(), try NextKey())
        try await d.handle(try rotate(v, try link(v.ik, k1)))
        try await d.handle(try rotate(v, try link(v.ik, k2)))
        #expect(d.vaultKeysNotice == .conflict)
        await d.keysReplaceSent(id: "r1", ts: Date().addingTimeInterval(180))
        await d.keysReplaceAnswered(id: "r1", ok: true)
        try await d.handle(try rotate(v, try link(k1.ik, try NextKey())))
        #expect(d.vaultKeysNotice == nil)
    }

    /// A conflict ended by a rekey's link (answered, and followed at the answer), not only by an `identity.rotate`.
    @Test func aRekeysLinkEndsTheConflictToo() async throws {
        let c = try await conflicted()
        let (d, v, k1) = (c.device, c.vault, c.first)
        await d.keysReplaceSent(id: "r1", ts: Date())
        await d.keysReplaceAnswered(id: "r1", ok: true)
        let k3 = try NextKey()
        try await d.handle(v.msg(try rekey(v, d, as: k3, links: [try link(k1.ik, k3)]).envelope))
        _ = try await relay.nextDeposit() // hs.resp
        #expect(try d.vaultIdentityKey() == k3.ik.publicKey)
        #expect(d.vaultKeysNotice == nil)
    }

    /// A request that was lost and never carried out leaves the conflict's text, though the day is proved; the `ok` turns it into the
    /// unconfirmed keys.
    @Test func anUnansweredRequestLeavesTheConflictTextEvenWithTheDayProved() async throws {
        let clock = Box(Date())
        let store = InMemoryDeviceStateStore()
        let (d, v) = try await pairedDevice(store: store, cfg: config(store, now: { clock.value }))
        let (kx, k1, k2) = (try NextKey(), try NextKey(), try NextKey())
        let (l01, l12) = (try link(v.ik, k1), try link(k1.ik, k2))
        try await d.handle(try rotate(v, try link(v.ik, kx)))
        try await d.handle(try rotate(v, l01))
        await d.keysReplaceSent(id: "r1", ts: Date()) // no answer
        try await d.handle(v.msg(try rekey(v, d, as: k2, links: [l01, l12]).envelope))
        #expect(record(d)?.rekeyRefusedMs != nil)
        clock.value = clock.value.addingTimeInterval(48 * 3600)
        d.collectDrained(sentAt: .greatestFiniteMagnitude)
        #expect(record(d)?.keysProved == true && d.vaultKeysNotice == .conflict)
        // The `ok` begins the day anew: what was refused before says nothing about the new keys.
        await d.keysReplaceAnswered(id: "r1", ok: true)
        #expect(d.vaultKeysNotice == .conflict && record(d)?.rekeyRefusedMs == nil && record(d)?.keysProved == nil)
    }

    /// A proved day behind a conflict, then the `ok`: the conflict's text stays; then the vault's link: no notice at all.
    @Test func aProvedDayBehindAConflictIsClearedByTheOkAndThenTheLinkEndsAll() async throws {
        let clock = Box(Date())
        let store = InMemoryDeviceStateStore()
        let (d, v) = try await pairedDevice(store: store, cfg: config(store, now: { clock.value }))
        let (k1, k2, k3) = (try NextKey(), try NextKey(), try NextKey())
        try await d.handle(try rotate(v, try link(v.ik, k1)))
        try await d.handle(try rotate(v, try link(v.ik, k2))) // the conflict
        try await d.handle(v.msg(try rekey(v, d, as: try NextKey(), links: [try link(v.ik, try NextKey())]).envelope))
        #expect(record(d)?.rekeyRefusedMs != nil)
        clock.value = clock.value.addingTimeInterval(48 * 3600)
        d.collectDrained(sentAt: .greatestFiniteMagnitude)
        #expect(record(d)?.keysProved == true)
        await d.keysReplaceSent(id: "r1", ts: clock.value)
        #expect(d.vaultKeysNotice == .conflict) // no ok yet
        await d.keysReplaceAnswered(id: "r1", ok: true)
        #expect(d.vaultKeysNotice == .conflict && record(d)?.rekeyRefusedMs == nil && record(d)?.keysProved == nil)
        try await d.handle(try rotate(v, try link(k1.ik, k3)))
        #expect(d.vaultKeysNotice == nil)
    }

    // MARK: small

    /// The same millisecond as the keys' move is late.
    @Test func aRekeyOfTheSameMillisecondAsTheKeysMoveIsLate() async throws {
        let at = Date()
        let (d, v) = try await pairedDevice()
        let late = try v.rekey(d, at: at)
        try await d.handle(try rotate(v, try link(v.ik, try NextKey())))
        // The keys moved in the very millisecond of the hs.init's `ts`: it is late, and starts no clock.
        d.mem.withLock { d.st.vault?.keysMovedMs = Self.msOf(at) }
        try await d.handle(v.msg(late.envelope))
        #expect(await relay.noDeposit(within: 0.2))
        #expect(record(d)?.rekeyRefusedMs == nil)
        // One millisecond earlier than the move: not late.
        d.mem.withLock { d.st.vault?.keysMovedMs = Self.msOf(at) - 1 }
        let later = try v.rekey(d, at: at.addingTimeInterval(0.01))
        try await d.handle(v.msg(later.envelope))
        #expect(await relay.noDeposit(within: 0.2))
        #expect(record(d)?.rekeyRefusedMs != nil)
    }

    /// The same ik with another KEM key is refused for the identity and starts the day.
    @Test func theSameIkWithAnotherKemKeyIsRefusedAndStartsTheDay() async throws {
        let (d, v) = try await pairedDevice()
        let k1 = try NextKey()
        let l01 = try link(v.ik, k1)
        try await d.handle(try rotate(v, l01))
        #expect(record(d)?.rekeyRefusedMs == nil)
        try await d.handle(v.msg(try rekey(v, d, as: k1, links: [l01], kem: try NextKey().kem.publicKey).envelope))
        #expect(await relay.noDeposit(within: 0.2))
        #expect(record(d)?.rekeyRefusedMs != nil)
    }

    /// The KEM key counts only when the rekey carries links (VAULT-MESSAGING §3.4: when `rotations` is non-empty, `from.kem` must
    /// equal the chain's final `new_kem`): with none, the known ik and another KEM key is answered, and no clock starts.
    @Test func aRekeyWithNoLinksAndAnotherKemKeyIsAnswered() async throws {
        let (d, v) = try await pairedDevice()
        let other = try NextKey()
        let ini = try Initiator.create(InitiatorConfig(
            purpose: .rekey, ctx: "", identity: v.ik, staticKem: other.kem.publicKey, relay: v.principal.relay,
            responderIk: d.identityKey, responderEk: nil, responderRelayKey: d.relayAddr.pk, current: v.keyring.current(),
            policy: .vaultToDevice, now: nil
        ))
        try await d.handle(v.msg(ini.envelope))
        _ = try await relay.nextDeposit() // hs.resp
        #expect(record(d)?.rekeyRefusedMs == nil)
    }
}
