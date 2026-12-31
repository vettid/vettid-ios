import Foundation
import Testing
import VettIDCrypto
import VettIDRelay
@testable import VettIDVault

/// When the warning of a conflict of the vault's keys ends (chosen; not in the spec): when the vault's own new link is followed
/// after a replacement of its keys asked from this phone (its `ok` ends nothing by itself). The same second successor, refused again, does not raise it again, across restarts; a
/// different one does; the day of refused rekeys runs on.
extension VaultDeviceTests {
    private func record(_ d: VaultDevice) -> VaultRecord? { d.mem.withLock { d.st.vault } }

    private struct Conflicted {
        let device: VaultDevice
        let vault: FakeVault
        let first: NextKey
        let second: NextKey
    }

    private func conflicted(_ store: InMemoryDeviceStateStore, _ secrets: DeviceSecrets) async throws -> Conflicted {
        let (d, v) = try await pairedDevice(store: store, secrets: secrets)
        let (k1, k2) = (try NextKey(), try NextKey())
        try await d.handle(try rotate(v, try link(v.ik, k1)))
        try await d.handle(try rotate(v, try link(v.ik, k2)))
        #expect(d.vaultKeysNotice == .conflict)
        return Conflicted(device: d, vault: v, first: k1, second: k2)
    }

    /// The replacement is asked and answered `ok`, and the vault's own new link from the key held follows, as it does seconds later.
    private func replacedAndFollowed(_ c: Conflicted, held: NextKey? = nil, on d: VaultDevice? = nil) async throws {
        let device = d ?? c.device
        await device.keysReplaceSent(id: "r1", ts: Date())
        await device.keysReplaceAnswered(id: "r1", ok: true)
        try await device.handle(try rotate(c.vault, try link((held ?? c.first).ik, try NextKey())))
    }

    @Test func aReplacementOfTheKeysFromThisPhoneEndsTheConflictByTheVaultsLinkAndTheOkBeginsTheDayAnew() async throws {
        let (store, secrets) = (InMemoryDeviceStateStore(), try DeviceSecrets.generate())
        let c = try await conflicted(store, secrets)
        let (d, v) = (c.device, c.vault)
        // A day of refused rekeys is running too.
        let (k5, k6) = (try NextKey(), try NextKey())
        try await d.handle(v.msg(try rekey(v, d, as: k6, links: [try link(v.ik, k5)]).envelope))
        #expect(record(d)?.rekeyRefusedMs != nil)
        await d.keysReplaceSent(id: "r1", ts: Date())
        await d.keysReplaceAnswered(id: "r1", ok: true)
        // The `ok` ends nothing by itself; the vault's own link, followed after it, ends the conflict.
        #expect(d.vaultKeysNotice == .conflict)
        try await d.handle(try rotate(v, try link(c.first.ik, try NextKey())))
        #expect(record(d)?.keyConflict == nil && d.vaultKeysNotice == nil)
        #expect(record(d)?.rekeyRefusedMs == nil) // the `ok` began the day anew
        // Kept across a restart.
        d.stop()
        let again = try #require(try VaultDevice.load(config(store), secrets: secrets))
        #expect(record(again)?.keyConflict == nil && record(again)?.rekeyRefusedMs == nil)
        again.stop()
    }

    @Test func theSameSecondSuccessorAfterAClearDoesNotWarnAgainButADifferentOneDoes() async throws {
        let (store, secrets) = (InMemoryDeviceStateStore(), try DeviceSecrets.generate())
        let c = try await conflicted(store, secrets)
        let (d, v, k2) = (c.device, c.vault, c.second)
        try await replacedAndFollowed(c)
        // The same old and new key again (a fresh signature): refused, nothing raised.
        try await d.handle(try rotate(v, try link(v.ik, k2)))
        #expect(d.vaultKeysNotice == nil && record(d)?.keyConflict == nil)
        // Also after a restart.
        d.stop()
        let again = try #require(try VaultDevice.load(config(store), secrets: secrets))
        try await again.handle(try rotate(v, try link(v.ik, k2)))
        #expect(again.vaultKeysNotice == nil && record(again)?.keyConflict == nil)
        // A different second successor of the same key raises it again.
        let k3 = try NextKey()
        try await again.handle(try rotate(v, try link(v.ik, k3)))
        #expect(again.vaultKeysNotice == .conflict && record(again)?.keyConflict?.second == Base64s.encodeStd(k3.ik.publicKey))
        again.stop()
    }

    // MARK: a conflict during a replacement, a lost answer, a failed save

    /// The conflict a replacement was asked for is the only one the vault's own link ends: one said while the replacement was out stays.
    @Test func aConflictSaidWhileAReplacementIsOutIsNotEndedByItsOk() async throws {
        let (d, v) = try await pairedDevice()
        await d.keysReplaceSent(id: "r1", ts: Date()) // none standing: nothing asked for
        let (k1, k2) = (try NextKey(), try NextKey())
        try await d.handle(try rotate(v, try link(v.ik, k1)))
        try await d.handle(try rotate(v, try link(v.ik, k2)))
        #expect(d.vaultKeysNotice == .conflict)
        await d.keysReplaceAnswered(id: "r1", ok: true)
        #expect(d.vaultKeysNotice == .conflict && record(d)?.keyConflict != nil)
    }

    /// An answer lost: the mark stays, also across a restart, and the link of the vault followed from the key held ends the
    /// conflict. The vault's refusal takes the mark away, and then no link ends it.
    @Test func aLostAnswerThenTheVaultsLinkEndsTheConflictAndARefusalTakesTheMarkAway() async throws {
        let (store, secrets) = (InMemoryDeviceStateStore(), try DeviceSecrets.generate())
        let c = try await conflicted(store, secrets)
        let (d, v) = (c.device, c.vault)
        await d.keysReplaceSent(id: "r1", ts: Date())
        #expect(record(d)?.replacing == record(d)?.keyConflict && record(d)?.replacing != nil)
        d.stop()
        let again = try #require(try VaultDevice.load(config(store), secrets: secrets))
        #expect(record(again)?.replacing != nil && again.vaultKeysNotice == .conflict)
        // The vault replaced its keys: a link from the key held (the first successor, k1) is followed.
        #expect(Base64s.encodeStd(c.first.ik.publicKey) == record(again)?.ik)
        try await again.handle(try rotate(v, try link(c.first.ik, try NextKey())))
        #expect(again.vaultKeysNotice == nil && record(again)?.replacing == nil)
        again.stop()
        // A refusal by the vault: the mark is gone, and the same link ends nothing.
        let (store2, secrets2) = (InMemoryDeviceStateStore(), try DeviceSecrets.generate())
        let c2 = try await conflicted(store2, secrets2)
        await c2.device.keysReplaceSent(id: "r1", ts: Date())
        await c2.device.keysReplaceAnswered(id: "r1", ok: false)
        #expect(record(c2.device)?.replacing == nil)
        try await c2.device.handle(try rotate(c2.vault, try link(c2.first.ik, try NextKey())))
        #expect(c2.device.vaultKeysNotice == .conflict)
    }

    /// A save that fails never fails the replacement: the marks are kept in memory and the vault's link ends the conflict all the same.
    @Test func aFailedSaveBetweenTheConflictAndTheAckDoesNotFailTheReplacement() async throws {
        let store = FlakyStore()
        let (d, v) = try await pairedDevice(store: store)
        let (k1, k2) = (try NextKey(), try NextKey())
        try await d.handle(try rotate(v, try link(v.ik, k1)))
        try await d.handle(try rotate(v, try link(v.ik, k2)))
        #expect(d.vaultKeysNotice == .conflict)
        store.arm()
        await d.keysReplaceSent(id: "r1", ts: Date())
        await d.keysReplaceAnswered(id: "r1", ok: true)
        store.disarm()
        // The marks are kept in memory: the vault's link then ends the conflict.
        #expect(d.vaultKeysNotice == .conflict)
        try await d.handle(try rotate(v, try link(k1.ik, try NextKey())))
        #expect(d.vaultKeysNotice == nil)
    }

    // MARK: rule C over a whole message

    /// A link that does not verify, before a good one: the good one still counts for rule C (a link that does not verify counts for
    /// nothing, and the message is refused).
    @Test func aLinkWithABadSignatureBeforeAGoodOneStillFindsTheConflict() async throws {
        let c = try await conflicted(InMemoryDeviceStateStore(), try DeviceSecrets.generate())
        let (d, v) = (c.device, c.vault)
        try await replacedAndFollowed(c) // k2's conflict said and cleared
        let (k3, k4) = (try NextKey(), try NextKey())
        let bad = try corrupted(try link(v.ik, k3))
        let good = try link(v.ik, k4)
        #expect(throws: CryptoError.self) { try d.followRotation(try chain(good, [bad, good])) }
        #expect(record(d)?.keyConflict?.second == Base64s.encodeStd(k4.ik.publicKey))
    }

    /// Two conflicts in one message: one said before is passed, the other one still raises the warning.
    @Test func aConflictSaidBeforeDoesNotHideAnotherInTheSameMessage() async throws {
        let c = try await conflicted(InMemoryDeviceStateStore(), try DeviceSecrets.generate())
        let (d, v) = (c.device, c.vault)
        let k3 = try NextKey()
        try await d.handle(try rotate(v, try link(c.first.ik, k3))) // k1 -> k3 followed
        await d.keysReplaceSent(id: "r1", ts: Date())
        await d.keysReplaceAnswered(id: "r1", ok: true)
        try await d.handle(try rotate(v, try link(k3.ik, try NextKey()))) // the vault's own link: (v.ik -> k2) said and cleared
        let k4 = try NextKey()
        let again = try link(v.ik, c.second) // said before
        let other = try link(c.first.ik, k4) // a second successor of k1 (k3 was followed)
        #expect(throws: CryptoError.self) { try d.followRotation(try chain(other, [again, other])) }
        let (old, first, second) = (c.first.ik.publicKey, k3.ik.publicKey, k4.ik.publicKey)
        let b64 = Base64s.encodeStd
        #expect(record(d)?.keyConflict == KeyConflict(old: b64(old), first: b64(first), second: b64(second)))
    }

    private func chain(_ last: Rotation, _ all: [Rotation]) throws -> JsonObject {
        let list = all.map { $0.marshal() }.joined(separator: ",")
        return try StrictJson.parseObject(Array(#"{"rotation":\#(last.marshal()),"rotations":[\#(list)]}"#.utf8))
    }

    /// The link with its two signatures swapped: well formed, and it does not verify.
    private func corrupted(_ r: Rotation) throws -> Rotation {
        let m = r.marshal()
        func value(_ name: String) throws -> String {
            let key = "\"\(name)\":\""
            let start = try #require(m.range(of: key)).upperBound
            return String(m[start...].prefix { $0 != "\"" })
        }
        let (a, b) = (try value("sig_old"), try value("sig_new"))
        let swapped = m.replacingOccurrences(of: a, with: "@@").replacingOccurrences(of: b, with: a).replacingOccurrences(of: "@@", with: b)
        return try Rotation.parse(try StrictJson.parseObject(Array(swapped.utf8)))
    }
}
