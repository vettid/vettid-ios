import Foundation
import Testing
@testable import VettIDCrypto

/// vettid-vault's `rekey_rotations.json` (VAULT-MESSAGING §6.5, §3.4.1 S8 and "A device or agent and its vault's
/// links"):
/// the vault's rekey of `handshake.json`'s session after its identity key changed, answered as the app does, byte for byte.
/// The refused cases get no answer. A chain that returns to a left key is accepted here, as the file says
/// (`library_valid`); VettIDVault's device refuses it (`RekeyRotationsVectorsTests` there).
struct RekeyRotationsVectorsTests {
    private let hs: VectorDoc
    private let keys: VectorDoc
    private let cases: [JsonObject]

    init() throws {
        hs = try VectorDoc.load("handshake.json")
        keys = try VectorDoc.load("keys.json")
        cases = try VectorDoc.load("rekey_rotations.json").o.array("cases").map { try $0.asObject() }
    }

    /// The app's side of `handshake.json`'s epoch: it was the initiator there.
    private func epoch() throws -> Epoch {
        let paired = try Timestamps.parseMillis(try hs.sub("inputs").str("ts"))
        let sc = try Schedule.derive(
            ks: try hs.hex("K_s_hex"), ke: try hs.hex("K_e_hex"), th1: try hs.hex("th1_hex"), th: try hs.hex("th_hex")
        )
        return Epoch.from(sc, role: .initiator, suite: 2, policy: .vaultToDevice, now: paired)
    }

    private func links(_ c: JsonObject, _ k: String) throws -> [Rotation] {
        try (c.optArray(k) ?? []).map { try Rotation.parse(try $0.asObject()) }
    }

    /// The chain as the device judges it: the links already followed are skipped, the rest lead from the stored ik.
    private func chain(stored: [UInt8], known: [Rotation]) -> ([Rotation]) throws -> (ik: [UInt8], kem: KemPublicKey?) {
        { all in
            let seen = Set(known.map { $0.marshal() })
            let fresh = all.filter { !seen.contains($0.marshal()) }
            let r = try Rotation.resolveChain(stored, fresh)
            return (r.ik, r.kem ?? all.last?.newKem)
        }
    }

    private struct Answer {
        let responder: Responder
        let resp: [UInt8]
        let name: String
    }

    private func answer(_ c: JsonObject) throws -> Answer {
        let d = VectorDoc(o: c)
        let inp = try d.sub("inputs")
        let name = try c.string("name")
        let now = try Timestamps.parseMillis(try inp.str("ts"))
        let pending = try PendingInit.openRekey(try d.b64("hs_init_envelope_b64"), current: try epoch(), now: now)
        #expect(String(bytes: try pending.body.marshal(), encoding: .utf8) == (try c.string("hs_init_body")), "\(name) hs.init body")
        let stored = try d.b64("responder_stored_vault_ik_b64")
        // Only resp_one_link: the responder's own key changed, key 4 of identity_rotate.json.
        let rotated = name == "resp_one_link"
        let own = try Ed25519PrivateKey.fromSeed(
            rotated ? rep(0xe0, 31) + [4] : try Bytes.unhex(try keys.sub("initiator").str("ik_seed_hex"))
        )
        let vaultRelay = try keys.sub("vault").b64("relay_pk_b64")
        let cfg = ResponderConfig(
            identity: own, rotations: rotated ? try links(c, "followed") : [], policy: .vaultToDevice, collectSender: vaultRelay,
            recordRelayKey: vaultRelay, knownInitiatorIk: stored, id: try inp.str("resp_id"), now: now,
            rekeyChain: chain(stored: stored, known: try links(c, "responder_known"))
        )
        let (responder, resp) = try deterministic(try inp.hex("resp_encapsulation_randomness_hex")) { try pending.respond(cfg) }
        return Answer(responder: responder, resp: resp, name: name)
    }

    @Test func theCasesThatCompleteGiveTheVectorsBytesAndKeys() throws {
        let valid = try cases.filter { try $0.bool("valid") }
        #expect(
            try valid.map { try $0.string("name") }
                == ["init_one_link", "init_two_links", "init_followed_then_new", "resp_one_link", "init_all_followed"]
        )
        let vaultRelay = try keys.sub("vault").b64("relay_pk_b64")
        for c in valid {
            let d = VectorDoc(o: c)
            let a = try answer(c)
            let (responder, resp, name) = (a.responder, a.resp, a.name)
            #expect(resp == (try d.b64("hs_resp_envelope_b64")), "\(name) hs.resp")
            if name != "resp_one_link" {
                // The key hs.fin is verified under is the one the links reach (the answer is pinned to from.ik).
                #expect(responder.pinnedIk == (try d.b64("final_ik_b64")), "\(name) pinned ik")
            }
            let now = try Timestamps.parseMillis(try d.sub("inputs").str("ts"))
            let done = try responder.handleFin(try d.b64("hs_fin_envelope_b64"), collectSender: vaultRelay, now: now).epoch
            let want = try d.sub("new_epoch")
            #expect(done.id == (try want.hex("epoch_id_hex")), "\(name) epoch_id")
            #expect(try done.rkCopy() == (try want.hex("rk_hex")), "\(name) rk")
            // The keys as the vault holds them: what this side sends under k_r2i opens there.
            #expect(done.recvKid.bytes == (try want.hex("kid_i2r_hex")), "\(name) kid_i2r")
            let sent = try done.seal(Inner(id: "01JB2Z6V9K3M4N5P6Q7R8S9T13", type: "test.ping", ts: now))
            _ = try Envelope.openSession(try Envelope.parse(sent), key: try want.hex("k_r2i_hex"))
        }
    }

    @Test func theRefusedCasesGetNoAnswer() throws {
        let refused = try cases.filter { !(try $0.bool("valid")) }
        let want = [
            "init_broken_chain": CryptoError.Kind.signature,
            "init_from_ik_not_last": .protocolViolation,
            "init_from_kem_not_last": .protocolViolation,
            "init_old_ik_without_links": .protocolViolation
        ]
        #expect(try refused.map { try $0.string("name") }
            == ["init_broken_chain", "init_back_to_left_key", "init_from_ik_not_last", "init_from_kem_not_last",
                "init_old_ik_without_links"])
        for c in refused {
            let name = try c.string("name")
            if try c.bool("library_valid") {
                // ik_rollback: vms/handshake alone accepts it; the rule is the device's (VettIDVault).
                #expect(try c.string("refusal") == "ik_rollback")
                _ = try answer(c)
            } else {
                expectCrypto(try #require(want[name]), "\(name)") { _ = try answer(c) }
            }
        }
    }
}
