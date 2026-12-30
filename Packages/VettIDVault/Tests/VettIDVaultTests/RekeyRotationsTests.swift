import Foundation
import Testing
@testable import VettIDVault
import VettIDCrypto
import VettIDRelay

// swiftlint:disable line_length

/// The vault's rekeys of this device after the vault replaced its identity keys (VAULT-MESSAGING §3.4.1 S8, "A device or
/// agent and its vault's links", 0.101.11): the rekey's `rotations` are checked against the stored `ik`, followed when the
/// `hs.init` is answered, and every answer pinned to another `ik` is dropped in the same write.
extension VaultDeviceTests {
    /// A vault key after the fake vault's own: identity and KEM keys.
    private struct NextKey {
        let ik = Ed25519PrivateKey.generate()
        let kem: KemPrivateKey
        init() throws { kem = try KemPrivateKey.generate() }
    }

    private func link(_ old: Ed25519PrivateKey, _ new: NextKey) throws -> Rotation {
        try Rotation.create(old: old, new: new.ik, newKem: new.kem.publicKey)
    }

    /// The vault's rekey `hs.init` under its new keys, with [links].
    private func rekey(_ v: FakeVault, _ d: VaultDevice, as key: NextKey, links: [Rotation], kem: KemPublicKey? = nil) throws -> Initiator {
        try Initiator.create(InitiatorConfig(
            purpose: .rekey, ctx: "", identity: key.ik, staticKem: kem ?? key.kem.publicKey, relay: v.principal.relay, rotations: links,
            responderIk: d.identityKey, responderEk: nil, responderRelayKey: d.relayAddr.pk, current: v.keyring.current(),
            policy: .vaultToDevice, now: nil
        ))
    }

    private func rotate(_ v: FakeVault, _ l: Rotation) throws -> RelayMessage {
        try v.seal("identity.rotate", #"{"rotation":\#(l.marshal())}"#)
    }

    private func finish(_ ini: Initiator, _ v: FakeVault, _ d: VaultDevice) async throws {
        let res = try ini.handleResp(try await relay.nextDeposit().payload, collectSender: d.relayAddr.pk, now: Date())
        v.keyring.activate(res.epoch, now: Date())
        try await d.handle(v.msg(res.fin))
        try await expectConfirm(v, res.epoch)
    }

    @Test func aRekeyAfterAMissedKeyChangeIsAnsweredAndFollowsTheLinkWhenAnswered() async throws {
        let store = InMemoryDeviceStateStore()
        let (d, v) = try await pairedDevice(store: store)
        let k1 = try NextKey()
        let ini = try rekey(v, d, as: k1, links: [try link(v.ik, k1)])
        try await d.handle(v.msg(ini.envelope))
        let resp = try await relay.nextDeposit().payload
        // Followed at the answer, before any hs.fin (0.101.11).
        #expect(try d.vaultIdentityKey() == k1.ik.publicKey)
        let saved = try #require(try savedState(store).vault)
        #expect(saved.ik == Base64s.encodeStd(k1.ik.publicKey) && saved.kem == Base64s.encodeStd(k1.kem.publicKey.bytes))
        let res = try ini.handleResp(resp, collectSender: d.relayAddr.pk, now: Date())
        v.keyring.activate(res.epoch, now: Date())
        try await d.handle(v.msg(res.fin)) // sig_I verifies under the new ik; the epoch is active
        try await expectConfirm(v, res.epoch)
        #expect(try d.vaultIdentityKey() == k1.ik.publicKey)
    }

    @Test func aRefusedRekeyMovesNoKey() async throws {
        let store = InMemoryDeviceStateStore()
        let (d, v) = try await pairedDevice(store: store)
        let before = try d.vaultIdentityKey()
        let (k1, k2) = (try NextKey(), try NextKey())
        let good = try link(v.ik, k1)
        let bad = [
            // The chain starts at a key the device never held.
            try rekey(v, d, as: k1, links: [try link(Ed25519PrivateKey.generate(), k1)]),
            // The hs.init is signed under a key the links do not lead to.
            try rekey(v, d, as: k2, links: [good]),
            // The last link's kem is not from.kem.
            try rekey(v, d, as: k1, links: [good], kem: k2.kem.publicKey),
            // A link whose signature does not verify.
            try rekey(v, d, as: k1, links: [Rotation(oldIk: good.oldIk, newIk: good.newIk, newKem: good.newKem, sigOld: [UInt8](repeating: 1, count: 64), sigNew: [UInt8](repeating: 2, count: 64))]),
            // Another key without links: today's rule.
            try rekey(v, d, as: k1, links: [])
        ]
        for ini in bad {
            try await d.handle(v.msg(ini.envelope))
            #expect(await relay.noDeposit(within: 0.2))
            #expect(try d.vaultIdentityKey() == before)
        }
        let saved = try #require(try savedState(store).vault)
        #expect(saved.ik == Base64s.encodeStd(before) && saved.followedLinks == nil && saved.awaiting.isEmpty)
    }

    @Test func aRekeyAfterTheDeviceFollowedTheIdentityRotateStillWorks() async throws {
        let store = InMemoryDeviceStateStore()
        let (d, v) = try await pairedDevice(store: store)
        let (k1, k2) = (try NextKey(), try NextKey())
        let l01 = try link(v.ik, k1)
        try await d.handle(try rotate(v, l01))
        #expect(try d.vaultIdentityKey() == k1.ik.publicKey)
        // The rekey carries the whole chain since the epoch's signer: the followed link is skipped, the next one followed.
        let l12 = try link(k1.ik, k2)
        let ini = try rekey(v, d, as: k2, links: [l01, l12])
        try await d.handle(v.msg(ini.envelope))
        #expect(try d.vaultIdentityKey() == k2.ik.publicKey)
        try await finish(ini, v, d)
        // And one whose links were all followed already, signed under the stored key.
        let again = try rekey(v, d, as: k2, links: [l01, l12])
        try await d.handle(v.msg(again.envelope))
        try await finish(again, v, d)
        #expect(try d.vaultIdentityKey() == k2.ik.publicKey)
    }

    @Test func aSecondDifferentSuccessorOfAKeyTheDeviceLeftIsRefused() async throws {
        let store = InMemoryDeviceStateStore()
        let (d, v) = try await pairedDevice(store: store)
        let (k1, other) = (try NextKey(), try NextKey())
        try await d.handle(try rotate(v, try link(v.ik, k1)))
        let stored = try d.vaultIdentityKey()
        // By a rekey and by an identity.rotate, from the key the device left: nothing moves.
        let ini = try rekey(v, d, as: other, links: [try link(v.ik, other)])
        try await d.handle(v.msg(ini.envelope))
        #expect(await relay.noDeposit(within: 0.2))
        try await d.handle(try rotate(v, try link(v.ik, other)))
        #expect(try d.vaultIdentityKey() == stored)
        // Never back to a key already left.
        let back = try Rotation.create(old: k1.ik, new: v.ik, newKem: v.kem.publicKey)
        try await d.handle(try rotate(v, back))
        #expect(try d.vaultIdentityKey() == stored)
    }

    @Test func aChangeOfTheVaultsIkEndsTheAnswersPinnedToTheOldOne() async throws {
        let store = InMemoryDeviceStateStore()
        let (d, v) = try await pairedDevice(store: store)
        // An answer pinned to the vault's ik, waiting for its hs.fin.
        let first = try v.rekey(d)
        try await d.handle(v.msg(first.envelope))
        let firstResp = try await relay.nextDeposit().payload
        #expect(try savedState(store).vault?.awaiting.count == 1)
        // By an identity.rotate: dropped in the same write.
        let k1 = try NextKey()
        try await d.handle(try rotate(v, try link(v.ik, k1)))
        #expect(try savedState(store).vault?.awaiting.isEmpty == true)
        // Its hs.fin finds nothing: no epoch is taken over.
        let res = try first.handleResp(firstResp, collectSender: d.relayAddr.pk, now: Date())
        try await d.handle(v.msg(res.fin))
        #expect(await relay.noDeposit(within: 0.2))
    }

    @Test func aRekeyThatMovesTheIkEndsOtherAnswersAndKeepsItsOwn() async throws {
        let store = InMemoryDeviceStateStore()
        let (d, v) = try await pairedDevice(store: store)
        let first = try v.rekey(d)
        try await d.handle(v.msg(first.envelope))
        let firstResp = try await relay.nextDeposit().payload
        let k1 = try NextKey()
        let second = try rekey(v, d, as: k1, links: [try link(v.ik, k1)])
        try await d.handle(v.msg(second.envelope))
        let secondResp = try await relay.nextDeposit().payload
        #expect(try savedState(store).vault?.awaiting.count == 1)
        // The first one's hs.fin comes to nothing; the second one's activates.
        let r1 = try first.handleResp(firstResp, collectSender: d.relayAddr.pk, now: Date())
        try await d.handle(v.msg(r1.fin))
        #expect(await relay.noDeposit(within: 0.2))
        let r2 = try second.handleResp(secondResp, collectSender: d.relayAddr.pk, now: Date())
        v.keyring.activate(r2.epoch, now: Date())
        try await d.handle(v.msg(r2.fin))
        try await expectConfirm(v, r2.epoch)
    }
}

// swiftlint:enable line_length
