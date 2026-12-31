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
    struct NextKey {
        let ik: Ed25519PrivateKey
        let kem: KemPrivateKey
        init() throws { (ik, kem) = (Ed25519PrivateKey.generate(), try KemPrivateKey.generate()) }
        init(ik: Ed25519PrivateKey, kem: KemPrivateKey) { (self.ik, self.kem) = (ik, kem) }
    }

    func link(_ old: Ed25519PrivateKey, _ new: NextKey) throws -> Rotation {
        try Rotation.create(old: old, new: new.ik, newKem: new.kem.publicKey)
    }

    /// The vault's rekey `hs.init` under its new keys, with [links].
    func rekey(_ v: FakeVault, _ d: VaultDevice, as key: NextKey, links: [Rotation], kem: KemPublicKey? = nil) throws -> Initiator {
        try Initiator.create(InitiatorConfig(
            purpose: .rekey, ctx: "", identity: key.ik, staticKem: kem ?? key.kem.publicKey, relay: v.principal.relay, rotations: links,
            responderIk: d.identityKey, responderEk: nil, responderRelayKey: d.relayAddr.pk, current: v.keyring.current(),
            policy: .vaultToDevice, now: nil
        ))
    }

    func rotate(_ v: FakeVault, _ l: Rotation) throws -> RelayMessage {
        try v.seal("identity.rotate", #"{"rotation":\#(l.marshal())}"#)
    }

    func finish(_ ini: Initiator, _ v: FakeVault, _ d: VaultDevice) async throws {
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

    func expectKind(_ kind: CryptoError.Kind, _ what: String, _ body: () throws -> Void) {
        do {
            try body()
            Issue.record("\(what): nothing thrown")
        } catch let e as CryptoError {
            #expect(e.kind == kind && "\(e)".contains(what), "\(what): \(e)")
        } catch {
            Issue.record("\(what): \(error)")
        }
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
        // Refused as a second successor, and as nothing else.
        let second = try link(v.ik, other)
        expectKind(.protocolViolation, "second successor") { _ = try d.mem.withLock { try d.resolveVaultLinksLocked([second]) } }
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

    private struct VectorCase {
        let c: JsonObject
        let name: String
        let start: String
        let links: [Rotation]
        let known: [Rotation]
    }

    private func vectorCases(_ names: [String]) throws -> (cases: [VectorCase], kems: [String: String]) {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("VettIDCrypto/Tests/VettIDCryptoTests/Resources/vectors/identity_rotate.json")
        let doc = try StrictJson.parseObject(Array(try Data(contentsOf: url)))
        var kems: [String: String] = [:]
        for k in try doc.array("keys") {
            let o = try k.asObject()
            kems[try o.string("ik_b64")] = try o.string("kem_b64")
        }
        let all = try doc.array("cases").map { try $0.asObject() }
        let cases = try names.map { name -> VectorCase in
            let c = try #require(try all.first { try $0.string("name") == name })
            func rots(_ k: String) throws -> [Rotation] { try (c.optArray(k) ?? []).map { try Rotation.parse(try $0.asObject()) } }
            return VectorCase(c: c, name: name, start: try c.string("start_ik_b64"), links: try rots("rotations"), known: try rots("known"))
        }
        return (cases, kems)
    }

    private func seeded(_ vc: VectorCase, _ kems: [String: String]) async throws -> VaultDevice {
        let (d, _) = try await pairedDevice()
        d.mem.withLock {
            d.st.vault?.ik = vc.start
            d.st.vault?.kem = kems[vc.start] ?? ""
            d.st.vault?.followedLinks = vc.known.map {
                FollowedLink(old: Base64s.encodeStd($0.oldIk), new: Base64s.encodeStd($0.newIk), kem: Base64s.encodeStd($0.newKem.bytes))
            }
        }
        return d
    }

    private static let vectorNames = ["missed_links", "back_to_earlier_key", "unfollowed_leading_links", "conflict_after_known", "conflict"]
    private static let vectorWhy = ["back_to_earlier_key": "rollback", "unfollowed_leading_links": "rotation chain", "conflict_after_known": "second successor"]

    /// The vector's cases with a state to start from (`known`): the device is seeded with what the file says it followed, and
    /// the verdict and the refusal are the file's. `identity_rotate.json` is the one VettIDCrypto checks (SOURCE.md there).
    @Test func theVectorsCasesWithKnownLinksGiveTheFilesVerdicts() async throws {
        let (cases, kems) = try vectorCases(Self.vectorNames)
        for vc in cases {
            let (c, name, start, links) = (vc.c, vc.name, vc.start, vc.links)
            let d = try await seeded(vc, kems)
            if try c.bool("valid") {
                let r = try d.mem.withLock { try d.resolveVaultLinksLocked(links) }
                #expect(Base64s.encodeStd(r.ik) == (try c.string("final_ik_b64")), "\(name)")
                #expect(r.kem.map { Base64s.encodeStd($0.bytes) } == (try c.string("final_kem_b64")), "\(name)")
                continue
            }
            let kind: CryptoError.Kind = try c.string("refusal") == "library" ? .signature : .protocolViolation
            if name == "conflict" {
                // Follow the first statement, then the second successor of key 0 arrives.
                try d.mem.withLock { d.adoptVaultLinksLocked(try d.resolveVaultLinksLocked(links)) }
                let second = try Rotation.parse(try c.obj("second_statement"))
                expectKind(kind, "second successor") { _ = try d.mem.withLock { try d.resolveVaultLinksLocked([second]) } }
            } else {
                expectKind(kind, try #require(Self.vectorWhy[name])) { _ = try d.mem.withLock { try d.resolveVaultLinksLocked(links) } }
            }
            let moved = try d.mem.withLock { try d.st.vault.map { $0.ik } }
            #expect(moved == (name == "conflict" ? Base64s.encodeStd(links[0].newIk) : start), "\(name): no key moved")
        }
    }

    /// The same cases through an `identity.rotate` that carries them: `rotation` is the last statement, `rotations` all.
    @Test func theVectorsCasesThroughAnIdentityRotateGiveTheSameVerdicts() async throws {
        let (cases, kems) = try vectorCases(Self.vectorNames)
        for vc in cases {
            let (c, name) = (vc.c, vc.name)
            let d = try await seeded(vc, kems)
            func body(_ chain: [Rotation]) throws -> JsonObject {
                let last = try #require(chain.last).marshal()
                return try StrictJson.parseObject(Array(#"{"rotation":\#(last),"rotations":[\#(chain.map { $0.marshal() }.joined(separator: ","))]}"#.utf8))
            }
            if try c.bool("valid") {
                try d.followRotation(try body(vc.links))
                #expect(d.mem.withLock { d.st.vault?.ik } == (try c.string("final_ik_b64")), "\(name)")
                #expect(d.mem.withLock { d.st.vault?.kem } == (try c.string("final_kem_b64")), "\(name)")
                continue
            }
            if name == "conflict" {
                try d.followRotation(try body(vc.links))
                let second = try Rotation.parse(try c.obj("second_statement"))
                #expect(throws: CryptoError.self, "\(name)") { try d.followRotation(try body([second])) }
                #expect(d.mem.withLock { d.st.vault?.ik } == Base64s.encodeStd(vc.links[0].newIk), "\(name): no key moved")
            } else {
                #expect(throws: CryptoError.self, "\(name)") { try d.followRotation(try body(vc.links)) }
                #expect(d.mem.withLock { d.st.vault?.ik } == vc.start, "\(name): no key moved")
            }
        }
    }

    @Test func anIdentityRotateCarriesTheLinksOfOneTheDeviceMissed() async throws {
        let (d, v) = try await pairedDevice()
        let (k1, k2, k3) = (try NextKey(), try NextKey(), try NextKey())
        let (l01, l12, l23) = (try link(v.ik, k1), try link(k1.ik, k2), try link(k2.ik, k3))
        func msg(_ last: Rotation, _ all: [Rotation]) throws -> RelayMessage {
            try v.seal("identity.rotate", #"{"rotation":\#(last.marshal()),"rotations":[\#(all.map { $0.marshal() }.joined(separator: ","))]}"#)
        }
        // The first identity.rotate (0 to 1) never came; the next carries both links.
        try await d.handle(try msg(l12, [l01, l12]))
        #expect(try d.vaultIdentityKey() == k2.ik.publicKey)
        // The last of rotations must be rotation: refused, nothing moves.
        try await d.handle(try msg(l23, [l12, l01]))
        try await d.handle(try msg(l01, [l01, l12, l23]))
        try await d.handle(try msg(l23, [l12]))
        #expect(try d.vaultIdentityKey() == k2.ik.publicKey)
        // A repeat of what was followed changes nothing; an empty list reads as absent.
        try await d.handle(try msg(l12, [l01, l12]))
        #expect(try d.vaultIdentityKey() == k2.ik.publicKey)
        try await d.handle(try msg(l23, []))
        #expect(try d.vaultIdentityKey() == k3.ik.publicKey)
        #expect(d.mem.withLock { d.st.vault?.followedLinks?.count } == 3)
    }

    /// The record is uncapped: a key left never comes back, however many follows came after.
    @Test func aKeyLeftIsRefusedAfterManyFollows() async throws {
        let (d, v) = try await pairedDevice()
        var old = v.ik
        for _ in 0..<70 {
            let next = try NextKey()
            let l = try link(old, next)
            try d.mem.withLock { d.adoptVaultLinksLocked(try d.resolveVaultLinksLocked([l])) }
            old = next.ik
        }
        #expect(d.mem.withLock { d.st.vault?.followedLinks?.count } == 70)
        let back = try Rotation.create(old: old, new: v.ik, newKem: v.kem.publicKey)
        expectKind(.protocolViolation, "rollback") { _ = try d.mem.withLock { try d.resolveVaultLinksLocked([back]) } }
    }

    /// Every link already followed: no key moves, and the rekey's from.kem is still compared, with the stored one.
    @Test func aRekeyOfLinksAllFollowedMustCarryTheStoredKem() async throws {
        let (d, v) = try await pairedDevice()
        let (k1, other) = (try NextKey(), try NextKey())
        let l01 = try link(v.ik, k1)
        try await d.handle(try rotate(v, l01))
        let bad = try rekey(v, d, as: k1, links: [l01], kem: other.kem.publicKey)
        try await d.handle(v.msg(bad.envelope))
        #expect(await relay.noDeposit(within: 0.2))
        let good = try rekey(v, d, as: k1, links: [l01])
        try await d.handle(v.msg(good.envelope))
        try await finish(good, v, d)
    }
}

// swiftlint:enable line_length
