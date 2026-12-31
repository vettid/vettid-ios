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
        d.collectDrained()
        #expect(d.vaultKeysNotice == nil)
        a.clock.value = a.clock.value.addingTimeInterval(2 * 3600)
        #expect(d.vaultKeysNotice == .unconfirmed)
        // The same device without that collect (a phone that was off for the day) says nothing.
        let fresh = try await aged()
        try await refuseOne(fresh)
        fresh.clock.value = fresh.clock.value.addingTimeInterval(25 * 3600)
        #expect(fresh.device.vaultKeysNotice == nil)
        fresh.device.collectDrained()
        #expect(fresh.device.vaultKeysNotice == .unconfirmed)
    }

    @Test func theDayLongWarningIsOffWhileAnAnswerUnderTheCurrentIkWaits() async throws {
        let a = try await aged()
        let d = a.device
        try await refuseOne(a)
        // The vault's next rekey is answered (under the current ik) and waits for its hs.fin.
        let good = try a.vault.rekey(d)
        try await d.handle(a.vault.msg(good.envelope))
        _ = try await relay.nextDeposit()
        a.clock.value = a.clock.value.addingTimeInterval(25 * 3600)
        d.collectDrained()
        #expect(d.mem.withLock { d.awaiting.count } == 1)
        #expect(d.vaultKeysNotice == nil)
        // With no answer waiting, it shows.
        d.mem.withLock { d.awaiting.removeAll() }
        #expect(d.vaultKeysNotice == .unconfirmed)
    }

    @Test func anEstablishedRekeyEndsTheClock() async throws {
        let a = try await aged()
        let d = a.device
        try await refuseOne(a)
        let good = try a.vault.rekey(d)
        try await d.handle(a.vault.msg(good.envelope))
        try await finish(good, a.vault, d)
        #expect(vault(d)?.rekeyRefusedMs == nil)
        a.clock.value = a.clock.value.addingTimeInterval(48 * 3600)
        d.collectDrained()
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
        d.collectDrained()
        #expect(try #require(vault(d)?.rekeyRefusedMs) <= started + 1000)
    }
}
// swiftlint:enable line_length
