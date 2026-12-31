import Foundation
import Testing
@testable import VettIDVault
import VettIDCrypto
import VettIDRelay

// swiftlint:disable line_length

/// vettid-vault's `rekey_rotations.json` (§3.4.1 S8 and "A device or agent and its vault's links", 0.101.11) through the
/// device itself: each `init_*` case's links and keys in a rekey of a live session, with an answer waiting under the key
/// the device holds. The file's bytes are fixed to another session's keys; VettIDCrypto checks them
/// (`RekeyRotationsVectorsTests` there), this checks the device's rules: the links followed past those it followed, a chain
/// that breaks or returns to a left key, `from.ik` and `from.kem` the links must reach, `hs.fin` verified under the key
/// reached, and the answers pinned to another `ik` dropped in the same write.
extension VaultDeviceTests {
    /// `identity_rotate.json`'s key [i] (1 to 4): its ik seed is 31 x 0xe0 and i, its KEM seed 31 x 0xe1 and i.
    private func fileKey(_ i: Int) throws -> NextKey {
        func seed(_ b: UInt8) -> [UInt8] { [UInt8](repeating: b, count: 31) + [UInt8(i)] }
        return NextKey(ik: try Ed25519PrivateKey.fromSeed(seed(0xe0)), kem: try KemPrivateKey.fromSeed(seed(0xe1)))
    }

    private func rotateNotice(_ v: FakeVault, _ chain: [Rotation]) throws -> RelayMessage {
        let all = chain.map { $0.marshal() }.joined(separator: ",")
        return try v.seal("identity.rotate", #"{"rotation":\#(chain.last!.marshal()),"rotations":[\#(all)]}"#)
    }

    /// The answer that waited for its hs.fin under the key the device held.
    private struct Waiting {
        let name: String
        let store: InMemoryDeviceStateStore
        let answer: Initiator
        let resp: [UInt8]
    }

    /// A case that completes: the links followed at the answer, before any hs.fin; what waited under another ik gone in the
    /// same write (and kept when the ik did not change); hs.fin verified under the key reached.
    private func completes(_ c: JsonObject, _ d: VaultDevice, _ v: FakeVault, _ ini: Initiator, _ w: Waiting) async throws {
        let name = w.name
        let resp = try await relay.nextDeposit().payload
        let moved = try !(c.array("followed").isEmpty)
        #expect(try d.vaultIdentityKey() == (try Base64s.decodeStd(try c.string("final_ik_b64"))), "\(name): the key reached")
        #expect(try savedState(w.store).vault?.awaiting.count == (moved ? 1 : 2), "\(name): answers kept")
        if moved {
            let old = try w.answer.handleResp(w.resp, collectSender: d.relayAddr.pk, now: Date())
            try await d.handle(v.msg(old.fin))
            #expect(await relay.noDeposit(within: 0.2), "\(name): the old answer's hs.fin finds nothing")
        }
        let res = try ini.handleResp(resp, collectSender: d.relayAddr.pk, now: Date())
        v.keyring.activate(res.epoch, now: Date())
        try await d.handle(v.msg(res.fin)) // sig_I verifies under the key reached
        try await expectConfirm(v, res.epoch)
    }

    /// A refused case: no hs.resp, no key moved, no link followed, nothing dropped.
    private func refuses(_ d: VaultDevice, _ stored: [UInt8], _ known: Int, _ w: Waiting) async throws {
        let name = w.name
        #expect(await relay.noDeposit(within: 0.2), "\(name): no hs.resp")
        #expect(try d.vaultIdentityKey() == stored, "\(name): no key moved")
        #expect(try savedState(w.store).vault?.awaiting.count == 1, "\(name): nothing dropped")
        #expect(try savedState(w.store).vault?.followedLinks?.count == (known == 0 ? nil : known), "\(name): no link followed")
    }

    @Test func theSharedRekeyCasesAreAnsweredOrRefusedAsTheFileSays() async throws {
        func load(_ name: String) throws -> JsonObject {
            let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("VettIDCrypto/Tests/VettIDCryptoTests/Resources/vectors/\(name)")
            return try StrictJson.parseObject(Array(try Data(contentsOf: url)))
        }
        let vault = try load("keys.json").obj("vault")
        let k0 = NextKey(
            ik: try Ed25519PrivateKey.fromSeed(try Bytes.unhex(try vault.string("ik_seed_hex"))),
            kem: try KemPrivateKey.fromSeed(try Bytes.unhex(try vault.string("kem_seed_hex")))
        )
        let all = [k0] + (try (1...4).map { try fileKey($0) })
        let cases = try load("rekey_rotations.json").array("cases").map { try $0.asObject() }.filter { try $0.string("name").hasPrefix("init_") }
        #expect(cases.count == 9)
        for c in cases {
            let name = try c.string("name")
            func links(_ k: String) throws -> [Rotation] { try (c.optArray(k) ?? []).map { try Rotation.parse(try $0.asObject()) } }
            let store = InMemoryDeviceStateStore()
            let (d, v) = try await pairedDevice(store: store, vaultKeys: (k0.ik, k0.kem))
            let known = try links("responder_known")
            if !known.isEmpty { try await d.handle(try rotateNotice(v, known)) }
            let stored = try Base64s.decodeStd(try c.string("responder_stored_vault_ik_b64"))
            #expect(try d.vaultIdentityKey() == stored, "\(name): the stored ik")

            // An answer waits for its hs.fin under the key the device holds.
            let holder = try #require(all.first { $0.ik.publicKey == stored })
            let waiting = try rekey(v, d, as: holder, links: [])
            try await d.handle(v.msg(waiting.envelope))
            let waitingResp = try await relay.nextDeposit().payload
            #expect(try savedState(store).vault?.awaiting.count == 1, "\(name): an answer waits")

            let from = try StrictJson.parseObject(Array(try c.string("hs_init_body").utf8)).obj("from")
            let keys = try #require(all.first { Base64s.encodeStd($0.ik.publicKey) == (try? from.string("ik")) }, "\(name): from.ik")
            let kem = try #require(all.first { Base64s.encodeStd($0.kem.publicKey.bytes) == (try? from.string("kem")) }, "\(name): from.kem")
            let ini = try rekey(v, d, as: keys, links: try links("init_rotations"), kem: kem.kem.publicKey)
            try await d.handle(v.msg(ini.envelope))

            let after = Waiting(name: name, store: store, answer: waiting, resp: waitingResp)
            if try c.bool("valid") {
                try await completes(c, d, v, ini, after)
            } else {
                try await refuses(d, stored, known.count, after)
            }
        }
    }
}

// swiftlint:enable line_length
