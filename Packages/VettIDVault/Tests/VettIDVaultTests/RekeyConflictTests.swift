import Foundation
import Testing
@testable import VettIDVault
import VettIDCrypto
import VettIDRelay

// Fixtures stay on one line each.
// swiftlint:disable line_length

/// Rule C between a vault and its own device (VAULT-MESSAGING §3.4.1): a second successor of one of the vault's keys is a
/// conflict that is recorded and shown, the first successor stays and nothing suspends; chains of several key changes work
/// over rekeys and `identity.rotate` in any order; and the day-long warning of rekeys that cannot be confirmed.
extension VaultDeviceTests {
    private func b64(_ b: [UInt8]) -> String { Base64s.encodeStd(b) }

    private func vault(_ d: VaultDevice) -> VaultRecord? { d.mem.withLock { d.st.vault } }

    // MARK: a conflict

    @Test func aSecondSuccessorIsARecordedConflictAndNothingSuspends() async throws {
        let store = InMemoryDeviceStateStore()
        let secrets = try DeviceSecrets.generate()
        let (d, v) = try await pairedDevice(store: store, secrets: secrets)
        let (k1, k2, k3) = (try NextKey(), try NextKey(), try NextKey())
        #expect(d.vaultKeysNotice == nil)
        try await d.handle(try rotate(v, try link(v.ik, k1)))
        // Another valid successor of the first key, by an identity.rotate and then by a rekey: refused, the first stays.
        try await d.handle(try rotate(v, try link(v.ik, k2)))
        #expect(try d.vaultIdentityKey() == k1.ik.publicKey)
        let want = KeyConflict(old: b64(v.ik.publicKey), first: b64(k1.ik.publicKey), second: b64(k2.ik.publicKey))
        #expect(vault(d)?.keyConflict == want)
        #expect(d.vaultKeysNotice == .conflict)
        try await d.handle(v.msg(try rekey(v, d, as: k2, links: [try link(v.ik, k2)]).envelope))
        #expect(await relay.noDeposit(within: 0.2))
        #expect(try d.vaultIdentityKey() == k1.ik.publicKey)
        // The first conflict stays recorded; nothing is suspended: the first line goes on.
        try await d.handle(try rotate(v, try link(k1.ik, k3)))
        #expect(try d.vaultIdentityKey() == k3.ik.publicKey)
        #expect(vault(d)?.keyConflict == want && d.vaultKeysNotice == .conflict)
        // Never back to a key already left.
        try await d.handle(try rotate(v, try link(k3.ik, k1)))
        #expect(try d.vaultIdentityKey() == k3.ik.publicKey)
        // Kept across a restart.
        d.stop()
        let again = try #require(try VaultDevice.load(config(store), secrets: secrets))
        #expect(again.vaultKeysNotice == .conflict && vault(again)?.keyConflict == want)
        again.stop()
    }

    @Test func aSecondSuccessorByARekeyIsARecordedConflictToo() async throws {
        let (d, v) = try await pairedDevice()
        let (k1, k2) = (try NextKey(), try NextKey())
        let ini = try rekey(v, d, as: k1, links: [try link(v.ik, k1)])
        try await d.handle(v.msg(ini.envelope))
        try await finish(ini, v, d)
        try await d.handle(v.msg(try rekey(v, d, as: k2, links: [try link(v.ik, k2)]).envelope))
        #expect(await relay.noDeposit(within: 0.2))
        #expect(try d.vaultIdentityKey() == k1.ik.publicKey)
        #expect(vault(d)?.keyConflict?.second == b64(k2.ik.publicKey) && d.vaultKeysNotice == .conflict)
    }

    /// The valid links of a rekey that is refused for another reason are kept as seen, and the first successor seen stays.
    @Test func aRefusedRekeysValidLinksAreSeenAndTheFirstStays() async throws {
        let (d, v) = try await pairedDevice()
        let (k1, k2) = (try NextKey(), try NextKey())
        let l01 = try link(v.ik, k1)
        // The last link's kem is not from.kem: refused, nothing followed, the link is seen.
        try await d.handle(v.msg(try rekey(v, d, as: k1, links: [l01], kem: k2.kem.publicKey).envelope))
        #expect(await relay.noDeposit(within: 0.2))
        #expect(try d.vaultIdentityKey() == v.ik.publicKey)
        #expect(vault(d)?.seenLinks?.map(\.new) == [b64(k1.ik.publicKey)] && vault(d)?.keyConflict == nil)
        // A different successor of the same key is a conflict against the one seen.
        try await d.handle(try rotate(v, try link(v.ik, k2)))
        #expect(vault(d)?.keyConflict == KeyConflict(old: b64(v.ik.publicKey), first: b64(k1.ik.publicKey), second: b64(k2.ik.publicKey)))
        #expect(try d.vaultIdentityKey() == v.ik.publicKey)
        // The one seen is still followed when it comes.
        try await d.handle(try rotate(v, l01))
        #expect(try d.vaultIdentityKey() == k1.ik.publicKey)
        #expect(vault(d)?.seenLinks?.isEmpty == true)
    }

    @Test func linksOfKeysUnrelatedToTheVaultAreNeitherAConflictNorSeen() async throws {
        let (d, v) = try await pairedDevice()
        let (k1, k2) = (try NextKey(), try NextKey())
        let (other1, other2) = (Ed25519PrivateKey.generate(), try NextKey())
        let a = try link(other1, k1)
        let b = try link(other1, k2)
        try await d.handle(try rotate(v, a))
        try await d.handle(try rotate(v, b))
        #expect(vault(d)?.keyConflict == nil && (vault(d)?.seenLinks ?? []).isEmpty)
        #expect(try d.vaultIdentityKey() == v.ik.publicKey)
        _ = other2
    }

    // MARK: chains

    /// Several key changes, over rekeys and identity.rotate in any order; a late or repeated message changes nothing.
    @Test func chainsOfSeveralKeyChangesWorkInAnyOrderAndLateCopiesChangeNothing() async throws {
        let (d, v) = try await pairedDevice()
        let (k1, k2, k3, k4) = (try NextKey(), try NextKey(), try NextKey(), try NextKey())
        let (l01, l12, l23, l34) = (try link(v.ik, k1), try link(k1.ik, k2), try link(k2.ik, k3), try link(k3.ik, k4))
        func notice(_ all: [Rotation]) throws -> RelayMessage {
            try v.seal("identity.rotate", #"{"rotation":\#(all[all.count - 1].marshal()),"rotations":[\#(all.map { $0.marshal() }.joined(separator: ","))]}"#)
        }
        // A rekey carries 0 -> 1 -> 2; then an identity.rotate with 2 -> 3 and the chain before it; then a rekey for 4.
        let first = try rekey(v, d, as: k2, links: [l01, l12])
        try await d.handle(v.msg(first.envelope))
        try await finish(first, v, d)
        #expect(try d.vaultIdentityKey() == k2.ik.publicKey)
        try await d.handle(try notice([l01, l12, l23]))
        #expect(try d.vaultIdentityKey() == k3.ik.publicKey)
        // Late and repeated copies: nothing changes (no key, no record, no conflict).
        let snapshot = vault(d)
        for late in [[l01], [l01, l12], [l12], [l01, l12, l23], [l23]] {
            try await d.handle(try notice(late))
        }
        let after = vault(d)
        #expect(try d.vaultIdentityKey() == k3.ik.publicKey)
        #expect(after?.followedLinks == snapshot?.followedLinks && after?.keyConflict == nil && after?.ik == snapshot?.ik)
        // A rekey under the newest key, its links all followed and the newest one new.
        let last = try rekey(v, d, as: k4, links: [l01, l12, l23, l34])
        try await d.handle(v.msg(last.envelope))
        try await finish(last, v, d)
        #expect(try d.vaultIdentityKey() == k4.ik.publicKey)
        #expect(vault(d)?.followedLinks?.count == 4 && vault(d)?.keyConflict == nil && d.vaultKeysNotice == nil)
    }

    // MARK: the form of identity.rotate

    @Test func rotationsThatAreAStringOrAnObjectAreRefusedAsFormatAndMoveNothing() async throws {
        let (d, v) = try await pairedDevice()
        let k1 = try NextKey()
        let l01 = try link(v.ik, k1)
        for text in [#""x""#, #"{"a":1}"#, "5", "true", "null"] {
            let o = try StrictJson.parseObject(Array(#"{"rotation":\#(l01.marshal()),"rotations":\#(text)}"#.utf8))
            do {
                try d.followRotation(o)
                Issue.record("rotations \(text): nothing thrown")
            } catch let e as CryptoError {
                #expect(e.kind == .format, "rotations \(text): \(e)")
            }
        }
        #expect(try d.vaultIdentityKey() == v.ik.publicKey)
    }

    /// The vector's `too_many` case (33 statements) as an identity.rotate: more than 32 links is a format refusal.
    @Test func theVectorsTooManyCaseIsAFormatRefusalAsAnIdentityRotate() async throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("VettIDCrypto/Tests/VettIDCryptoTests/Resources/vectors/identity_rotate.json")
        let doc = try StrictJson.parseObject(Array(try Data(contentsOf: url)))
        let c = try #require(try doc.array("cases").map { try $0.asObject() }.first { try $0.string("name") == "too_many" })
        let list = try c.array("rotations")
        #expect(list.count == 33)
        let rots = try list.map { try Rotation.parse(try $0.asObject()) }
        let (d, _) = try await pairedDevice()
        d.mem.withLock { d.st.vault?.ik = (try? c.string("start_ik_b64")) ?? "" }
        let body = try StrictJson.parseObject(Array(#"{"rotation":\#(rots[32].marshal()),"rotations":[\#(rots.map { $0.marshal() }.joined(separator: ","))]}"#.utf8))
        do {
            try d.followRotation(body)
            Issue.record("too_many: nothing thrown")
        } catch let e as CryptoError {
            #expect(e.kind == .format, "too_many: \(e)")
        }
        #expect(d.mem.withLock { d.st.vault?.ik } == (try c.string("start_ik_b64")))
    }

    // MARK: the day-long warning

    private struct Aged {
        let device: VaultDevice
        let vault: FakeVault
        let clock: Box<Date>
        let store: InMemoryDeviceStateStore
    }

    private func aged() async throws -> Aged {
        let clock = Box(Date())
        let store = InMemoryDeviceStateStore()
        let (d, v) = try await pairedDevice(store: store, cfg: config(store, now: { clock.value }))
        return Aged(device: d, vault: v, clock: clock, store: store)
    }

    /// A rekey signed under a key the links do not lead to: refused for the vault's identity.
    private func refuseOne(_ a: Aged) async throws {
        let (k1, k2) = (try NextKey(), try NextKey())
        try await a.device.handle(a.vault.msg(try rekey(a.vault, a.device, as: k2, links: [try link(a.vault.ik, k1)]).envelope))
        #expect(await relay.noDeposit(within: 0.2))
    }

    @Test func newKeysThatCannotBeConfirmedWarnOnlyAfterADayAndACollectReadToItsEnd() async throws {
        let a = try await aged()
        let d = a.device
        try await refuseOne(a)
        #expect(vault(d)?.rekeyRefusedMs != nil)
        // Not a day yet, and no collect has read the mailbox to its end.
        a.clock.value = a.clock.value.addingTimeInterval(23 * 3600)
        d.collectDrained(sentAt: .greatestFiniteMagnitude)
        #expect(d.vaultKeysNotice == nil)
        a.clock.value = a.clock.value.addingTimeInterval(2 * 3600)
        #expect(d.vaultKeysNotice == .unconfirmed)
        // The same device without that collect (a phone that was off for the day) says nothing.
        let fresh = try await aged()
        try await refuseOne(fresh)
        fresh.clock.value = fresh.clock.value.addingTimeInterval(25 * 3600)
        #expect(fresh.device.vaultKeysNotice == nil)
        fresh.device.collectDrained(sentAt: .greatestFiniteMagnitude)
        #expect(fresh.device.vaultKeysNotice == .unconfirmed)
    }

    /// A waiting answer under the current ik holds the warning off for a day at most (the desktop's `repairing`).
    @Test func theDayLongWarningIsOffWhileARecentAnswerUnderTheCurrentIkWaits() async throws {
        let a = try await aged()
        let d = a.device
        try await refuseOne(a)
        // The vault's next rekey is answered (under the current ik) and waits for its hs.fin.
        try await d.handle(a.vault.msg(try a.vault.rekey(d).envelope))
        _ = try await relay.nextDeposit()
        a.clock.value = a.clock.value.addingTimeInterval(25 * 3600)
        d.collectDrained(sentAt: .greatestFiniteMagnitude)
        func answerMade(hoursAgo: Double) {
            d.mem.withLock {
                let old = d.awaiting[0]
                let at = Self.msOf(a.clock.value.addingTimeInterval(-hoursAgo * 3600))
                d.awaiting[0] = VaultDevice.Awaiting(resp: old.resp, createdMs: at, initID: old.initID, respBytes: old.respBytes)
            }
        }
        answerMade(hoursAgo: 1)
        #expect(d.vaultKeysNotice == nil)
        answerMade(hoursAgo: 23)
        #expect(d.vaultKeysNotice == nil)
        // An answer a day old and still waiting no longer holds it off.
        answerMade(hoursAgo: 25)
        #expect(d.vaultKeysNotice == .unconfirmed)
        // With no answer waiting, it shows too.
        d.mem.withLock { d.awaiting.removeAll() }
        #expect(d.vaultKeysNotice == .unconfirmed)
    }

    private static func msOf(_ t: Date) -> Int64 { Int64((t.timeIntervalSince1970 * 1000).rounded(.down)) }

    @Test func anEstablishedRekeyEndsTheClock() async throws {
        let a = try await aged()
        let d = a.device
        try await refuseOne(a)
        let good = try a.vault.rekey(d)
        try await d.handle(a.vault.msg(good.envelope))
        try await finish(good, a.vault, d)
        #expect(vault(d)?.rekeyRefusedMs == nil)
        a.clock.value = a.clock.value.addingTimeInterval(48 * 3600)
        d.collectDrained(sentAt: .greatestFiniteMagnitude)
        #expect(d.vaultKeysNotice == nil)
    }

    /// A refusal that is no sign of keys that cannot be confirmed starts no clock; a refusal time ahead of the clock (set back)
    /// is brought back to now.
    @Test func otherRefusalsStartNoClockAndTheTimeIsNeverAheadOfTheClock() async throws {
        let a = try await aged()
        let d = a.device
        // A late hs.init under a former key of the vault's own chain, made before the message that moved the keys.
        let late = try a.vault.rekey(d)
        try await Task.sleep(nanoseconds: 1_200_000_000)
        let k1 = try NextKey()
        try await d.handle(try rotate(a.vault, try link(a.vault.ik, k1)))
        #expect(vault(d)?.keysMovedMs != nil)
        try await d.handle(a.vault.msg(late.envelope))
        #expect(await relay.noDeposit(within: 0.2))
        #expect(vault(d)?.rekeyRefusedMs == nil)
        // One made after the move, under the former key, starts it.
        try await d.handle(a.vault.msg(try a.vault.rekey(d).envelope))
        #expect(await relay.noDeposit(within: 0.2))
        let started = try #require(vault(d)?.rekeyRefusedMs)
        // The clock set back: the time comes back to now at the next collect.
        d.mem.withLock { d.st.vault?.rekeyRefusedMs = started + 10 * 24 * 3600 * 1000 }
        d.collectDrained(sentAt: .greatestFiniteMagnitude)
        #expect(try #require(vault(d)?.rekeyRefusedMs) <= started + 1000)
    }

    // MARK: the WebSocket probe

    /// (Chosen; not in the spec.) A phone that streams never gets a short batch; once the unconfirmed clock is at a day and nothing
    /// has marked the mailbox read to its end, one `wait=0` collect is made, when no stream message is unacked.
    @Test func theProbeIsMadeOnlyForAStreamingPhoneWithADayOfRefusedRekeysAndNothingRead() async throws {
        let clock = Box(Date()), up = Box<TimeInterval>(1000)
        let store = InMemoryDeviceStateStore()
        let cfg = DeviceConfig(
            name: "phone", relayURL: relay.baseURL, transport: HTTPTransport(session: relay.server.session, sleep: { _ in }),
            store: store, enrolledAttestation: .skipForTests, now: { clock.value }, collectMode: .webSocket, requestTimeout: 5, uptime: { up.value }
        )
        let (d, v) = try await pairedDevice(store: store, cfg: cfg)
        let a = Aged(device: d, vault: v, clock: clock, store: store)
        // No refused rekey: no probe. A long-poll phone: none either.
        #expect(d.keysProbeDelay() == nil)
        try await refuseOne(a)
        let delay = try #require(d.keysProbeDelay())
        #expect(delay > 23.9 * 3600 && delay <= 24 * 3600)
        clock.value = clock.value.addingTimeInterval(25 * 3600)
        #expect(d.keysProbeDelay() == 0)
        let poller = try await aged()
        try await refuseOne(poller)
        poller.clock.value = poller.clock.value.addingTimeInterval(25 * 3600)
        #expect(poller.device.keysProbeDelay() == nil)
        // A stream message still unacked: the probe is not made as a proof, and does not count.
        d.keysProbe.leased("01A", true)
        #expect(await d.probeKeysDrained() == false)
        #expect(d.vaultKeysNotice == nil)
        // Handled and acked: its short batch counts.
        relay.serveMailbox = true
        d.keysProbe.leased("01A", false)
        #expect(await d.probeKeysDrained() == true)
        #expect(d.vaultKeysNotice == VaultKeysNotice.unconfirmed)
        // Read to its end already: no probe is due.
        #expect(d.keysProbeDelay() == nil)
    }

    // MARK: a late hs.init that carries its links

    /// A late `hs.init` from a former key carrying links all followed before (`[K0 -> K1]`, the phone being at K2) counts as no
    /// links: no clock starts. One made after the keys moved does start it.
    @Test func aLateRekeyCarryingItsFollowedLinksStartsNoClock() async throws {
        let (d, v) = try await pairedDevice()
        let (k1, k2) = (try NextKey(), try NextKey())
        let (l01, l12) = (try link(v.ik, k1), try link(k1.ik, k2))
        try await d.handle(try rotate(v, l01))
        let late = try rekey(v, d, as: k1, links: [l01])
        try await Task.sleep(nanoseconds: 1_200_000_000)
        try await d.handle(try rotate(v, l12))
        #expect(try d.vaultIdentityKey() == k2.ik.publicKey)
        try await d.handle(v.msg(late.envelope))
        #expect(await relay.noDeposit(within: 0.2))
        #expect(vault(d)?.rekeyRefusedMs == nil && vault(d)?.keyConflict == nil)
        // The same links, made after the move: a vault still at K1 that cannot be confirmed.
        try await d.handle(v.msg(try rekey(v, d, as: k1, links: [l01]).envelope))
        #expect(await relay.noDeposit(within: 0.2))
        #expect(vault(d)?.rekeyRefusedMs != nil)
    }

    // MARK: seen links are recorded only after the checks that do not depend on them

    @Test func aRekeyRefusedBeforeItsLinksWereJudgedRecordsNothing() async throws {
        let (d, v) = try await pairedDevice()
        let k1 = try NextKey()
        let l01 = try link(v.ik, k1)
        // Refused for its relay sender (from.relay is not the key the message came from): the links are not looked at.
        let relayPk = Ed25519PrivateKey.generate().publicKey
        let other = RelayAddr(url: v.relayURL, mailbox: Mailbox.id(relayPk), pk: relayPk)
        let wrong = try Initiator.create(InitiatorConfig(
            purpose: .rekey, ctx: "", identity: k1.ik, staticKem: k1.kem.publicKey, relay: other, rotations: [l01],
            responderIk: d.identityKey, responderEk: nil, responderRelayKey: d.relayAddr.pk, current: v.keyring.current(),
            policy: .vaultToDevice, now: nil
        ))
        try await d.handle(v.msg(wrong.envelope))
        #expect(await relay.noDeposit(within: 0.2))
        #expect((vault(d)?.seenLinks ?? []).isEmpty && vault(d)?.rekeyRefusedMs == nil)
        // The same links in a rekey refused only after they were judged are seen.
        try await d.handle(v.msg(try rekey(v, d, as: k1, links: [l01], kem: try NextKey().kem.publicKey).envelope))
        #expect(vault(d)?.seenLinks?.count == 1)
    }

    // MARK: the seen links' rules

    @Test func theSeenListHoldsAtMost32AndNoLaterLinkIsAdded() async throws {
        let (d, v) = try await pairedDevice()
        var keys = [try NextKey()]
        var chain = [try link(v.ik, keys[0])]
        for i in 1..<32 {
            keys.append(try NextKey())
            chain.append(try link(keys[i - 1].ik, keys[i]))
        }
        let next = try NextKey()
        let more = try link(keys[31].ik, next)
        try d.mem.withLock {
            let first = try d.judgeLinksLocked(chain, follow: false)
            #expect(first.error == nil && first.seen.count == 32)
            d.recordLinksLocked(first)
            // A 33rd, from a key reached only through the seen links, finds the list full.
            let second = try d.judgeLinksLocked([more], follow: false)
            #expect(second.seen.count == 32 && !second.seen.contains { $0.new == Base64s.encodeStd(next.ik.publicKey) })
            // A different successor of a seen key is still a conflict.
            let other = try d.judgeLinksLocked([try link(v.ik, try NextKey())], follow: false)
            #expect(other.conflict?.first == Base64s.encodeStd(keys[0].ik.publicKey))
        }
    }

    @Test func theSeenListKeepsOneLinkPerOldKeyAndReachesKeysOnlyThroughSeenLinks() {
        func l(_ o: String, _ n: String) -> FollowedLink { FollowedLink(old: o, new: n, kem: "k\(n)") }
        // One per old key, the first stays.
        #expect(VaultDevice.pruneSeen([l("A", "B"), l("A", "C")], stored: "A", followed: []) == [l("A", "B")])
        // None from a key that has a followed successor, and none from a key the vault does not hold.
        #expect(VaultDevice.pruneSeen([l("A", "X"), l("Z", "Y")], stored: "B", followed: [l("A", "B")]).isEmpty)
        // Reached only through a seen link, however the list is ordered.
        #expect(VaultDevice.pruneSeen([l("C", "D"), l("B", "C"), l("A", "B")], stored: "A", followed: []) == [l("A", "B"), l("B", "C"), l("C", "D")])
        // A link of a key that is nowhere on the way stays out.
        #expect(VaultDevice.pruneSeen([l("B", "C"), l("Q", "R")], stored: "A", followed: []).isEmpty)
    }

    // MARK: read to its end

    /// A short batch counts only when its round was sent at least `drainAfter` after the collection started and after the last
    /// failed or cut collect; a collection begun again (a resume) starts over (RELAY-PROTOCOL §6.3 "A short batch").
    @Test func aShortBatchCountsOnlyAfterTheWindowAndAResumeStartsOver() async throws {
        let up = Box<TimeInterval>(1000)
        let store = InMemoryDeviceStateStore()
        let (d, _) = try await pairedDevice(store: store, cfg: config(store, uptime: { up.value }))
        let window = d.drainAfter
        #expect(window == 300 + 60 + d.collectorWait + 5)
        d.start()
        d.stop()
        // Right after the start: nothing.
        d.collectDrained(sentAt: up.value + 10)
        #expect(!d.mem.withLock { d.collectedAll })
        d.collectDrained(sentAt: up.value + window)
        #expect(d.mem.withLock { d.collectedAll })
        // A resume: reset, and the window counts from it.
        up.value += 5000
        d.start()
        d.stop()
        #expect(!d.mem.withLock { d.collectedAll })
        d.collectDrained(sentAt: up.value + window - 1)
        #expect(!d.mem.withLock { d.collectedAll })
        d.collectDrained(sentAt: up.value + window)
        #expect(d.mem.withLock { d.collectedAll })
    }

    @Test func aFailedCollectDelaysTheProofByTheWindow() async throws {
        let up = Box<TimeInterval>(1000)
        let store = InMemoryDeviceStateStore()
        let (d, _) = try await pairedDevice(store: store, cfg: config(store, uptime: { up.value }))
        let window = d.drainAfter
        d.start()
        d.stop()
        up.value += 5000
        d.collectorFailed(RelayError(status: 503, code: RelayError.internalError), of: d.mem.withLock { d.collectRound })
        d.collectDrained(sentAt: up.value + 100)
        #expect(!d.mem.withLock { d.collectedAll })
        d.collectDrained(sentAt: up.value + window)
        #expect(d.mem.withLock { d.collectedAll })
    }
}

// swiftlint:enable line_length
