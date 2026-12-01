import Foundation
import Testing
@testable import VettIDCrypto

// Fixtures are long literals.
// swiftlint:disable line_length

/// (C4) `call.update`'s signatures (VAULT-MESSAGING 0.98.0 §10.10 "Changing a call", §16): `mu`, `update_sig` and
/// `vault_sig` of the update-offer and update-answer (seq 1, media "video"), the seq 2 and the multi-digit seq rows, and
/// the cases that MUST NOT verify. The keys are those of `calls.json` (TEST ONLY).
@Suite struct CallUpdateVectorsTests {
    let callId: String
    let caller: CallVectorsTests.Party
    let callee: CallVectorsTests.Party
    let parties: CallWire.Parties

    init() throws {
        let d = try VectorDoc.load("calls.json")
        callId = try d.str("call_id")
        caller = try CallVectorsTests.Party(d.sub("caller"))
        callee = try CallVectorsTests.Party(d.sub("callee"))
        parties = try CallWire.Parties(caller: caller.vaultIk, callee: callee.vaultIk)
    }

    private func same(_ what: String, _ expected: String, _ got: [UInt8]) throws {
        #expect(try Bytes.unhex(expected) == got, "\(what): got \(Bytes.hex(got))")
    }

    // swiftlint:disable:next function_parameter_count
    private func check(
        _ role: String, _ seq: Int, _ media: String, by: CallVectorsTests.Party, mu: String, updateSig: String, vaultSig: String
    ) throws {
        let m = try CallWire.updateMessage(role: role, callId: callId, seq: seq, media: media, parties: parties)
        try same("\(role) \(seq) mu", mu, m)
        let deviceSig = try CallWire.signUpdate(deviceIk: by.device, message: m)
        try same("\(role) \(seq) update_sig", updateSig, deviceSig)
        let vault = try by.vault.sign(label: CallWire.labelVouch, CallWire.vouchMessage(deviceIk: by.deviceIk, message: m))
        try same("\(role) \(seq) vault_sig", vaultSig, vault)
        try CallWire.verifyUpdate(vaultIk: by.vaultIk, deviceIk: by.deviceIk, message: m, deviceSig: deviceSig, vaultSig: vault)
    }

    /// VAULT-MESSAGING 0.98.0 §16's printed values (mu, update_sig, vault_sig), hex, to which the file's rows must be equal.
    struct Spec {
        let mu: String
        let updateSig: String
        let vaultSig: String
    }

    static let spec: [String: Spec] = [
        "offer": Spec(
            mu: "7570646174652d6f666665720030314a42325a3656394b334d344e355036513752385339543530003100766964656f00c050c5637a44fa8629fff3cccce2300cb362a63d99d95fc54145266f4332445af80cccdce4ae1c07ae208a2adf99a310ae4207e0306fa0236110b06827bbb8d0",
            updateSig: "98da08e87b394f47cb7306551652c1f3bd929e3088f4c3e7eb83c28b1e7de26a7e857ed79d04c269c650ff992b384fa01480f46f9eba90f35dc24fcc15a6400b",
            vaultSig: "98d5bdebd3cf4c11b2d1a1b73579a525eddcef84b973c642868d91273080a8afe7356c1b99b27db890957b359f500b4ff4665b809172d82bc65f0a1a223efc08"
        ),
        "answer": Spec(
            mu: "7570646174652d616e737765720030314a42325a3656394b334d344e355036513752385339543530003100766964656f00c050c5637a44fa8629fff3cccce2300cb362a63d99d95fc54145266f4332445af80cccdce4ae1c07ae208a2adf99a310ae4207e0306fa0236110b06827bbb8d0",
            updateSig: "ba8774bf9eb48b9ae6654d9d49e01c6a31bb719cfacaab2d5a3710eb411cf7fadcc4bf843956516cb8e7527e42f08269962308898b3f604272e446241d72ab06",
            vaultSig: "c51d6f14aa294d05253aae5c6bf8d9054cbfb0eddf2644b460ffec8be4e821e58828effb938396bb9ae4184922ec4cd0b46243d67eaa7ea538a657edd6d73706"
        ),
        "offer_seq2": Spec(
            mu: "7570646174652d6f666665720030314a42325a3656394b334d344e355036513752385339543530003200766964656f00c050c5637a44fa8629fff3cccce2300cb362a63d99d95fc54145266f4332445af80cccdce4ae1c07ae208a2adf99a310ae4207e0306fa0236110b06827bbb8d0",
            updateSig: "7660f0d5b4ff5c8b9628929352a4637f75209e6c7ee6269c449265bc4a583287db599e9dece9e575a9c4658667f24299ab8d83ecb81f78e8d9b71f1dd3dcda00",
            vaultSig: "fddc2b26cf2bace41b755b70dbf1f1cc53c6d9b5499a965a669cd9fd02e45f5865d0ac21c9e539d87e041911f2bdd236d483b261e4814d11e66ad1afe4c80403"
        ),
        "offer_seq12_audio": Spec(
            mu: "7570646174652d6f666665720030314a42325a3656394b334d344e35503651375238533954353000313200617564696f00c050c5637a44fa8629fff3cccce2300cb362a63d99d95fc54145266f4332445af80cccdce4ae1c07ae208a2adf99a310ae4207e0306fa0236110b06827bbb8d0",
            updateSig: "bddb3aa06e35f08a4e722dd9f19d0223ca1fd8537641eb834bf3e4d33e1404fe23bb8ee37ecf50035739a681820c501c9b1728214ece4f2a3c70d4f13157020d",
            vaultSig: "df733c7153dbc8d526ce901c638874b8d74d833741aeb984c6957c9a69e487a22afb0df956081b5a825f72a0559e9aec63ca1a965b3e210d5fe9b91d3b396a04"
        ),
    ]

    /// A row of `calls.json`'s `update` member.
    private struct Row {
        let role: String
        let media: String
        let seq: Int
        let mu: [UInt8]
        let sig: [UInt8]
        let vouch: [UInt8]
        let vault: [UInt8]
    }

    private func row(_ name: String) throws -> Row {
        let r = try VectorDoc.load("calls.json").sub("update").sub(name)
        return Row(
            role: try r.str("role"), media: try r.str("media"), seq: Int(try r.num("seq")), mu: try r.b64("message_b64"),
            sig: try r.b64("device_sig_b64"), vouch: try r.b64("vouch_message_b64"), vault: try r.b64("vault_sig_b64")
        )
    }

    /// Reproduces a row of the file: the message, the device's signature, the vouched message and the vault's signature.
    private func reproduce(_ name: String) throws {
        let r = try row(name)
        let by = r.role == CallWire.roleUpdateOffer ? caller : callee
        try check(r.role, r.seq, r.media, by: by, mu: Bytes.hex(r.mu), updateSig: Bytes.hex(r.sig), vaultSig: Bytes.hex(r.vault))
        #expect(CallWire.vouchMessage(deviceIk: by.deviceIk, message: r.mu) == r.vouch, "\(name) vouch message")
    }

    @Test func theUpdateOffer() throws { try reproduce("offer") }

    @Test func theUpdateAnswer() throws { try reproduce("answer") }

    @Test func aWrongSeqIsADifferentMessage() throws {
        try reproduce("offer_seq2")
        let m1 = try CallWire.updateMessage(role: CallWire.roleUpdateOffer, callId: callId, seq: 1, media: "video", parties: parties)
        let m2 = try CallWire.updateMessage(role: CallWire.roleUpdateOffer, callId: callId, seq: 2, media: "video", parties: parties)
        try expectNoCrossVerify(m1, m2)
    }

    @Test func aMultiDigitSeqAndAudio() throws { try reproduce("offer_seq12_audio") }

    /// The file's values are the spec's §16 hex, byte for byte.
    @Test func theFilesRowsAreTheSpecsValues() throws {
        for (name, want) in Self.spec {
            let r = try row(name)
            #expect(Bytes.hex(r.mu) == want.mu && Bytes.hex(r.sig) == want.updateSig && Bytes.hex(r.vault) == want.vaultSig, "\(name)")
        }
    }

    /// The file's `must_not_verify` rows: none verifies.
    @Test func theFilesMustNotVerifyRowsDoNotVerify() throws {
        let cases = try VectorDoc.load("calls.json").sub("update").o.array("must_not_verify")
        #expect(cases.count >= 1)
        for c in cases {
            let r = VectorDoc(o: try c.asObject())
            let name = try r.str("case")
            let (vaultIk, deviceIk, message) = (try r.b64("vault_ik_b64"), try r.b64("device_ik_b64"), try r.b64("message_b64"))
            let (deviceSig, vaultSig) = (try r.b64("device_sig_b64"), try r.b64("vault_sig_b64"))
            #expect(throws: CryptoError.self, "\(name)") {
                try CallWire.verifyUpdate(vaultIk: vaultIk, deviceIk: deviceIk, message: message, deviceSig: deviceSig, vaultSig: vaultSig)
            }
        }
    }

    @Test func anOffersSignaturesNeverVerifyAsAnAnswers() throws {
        let offer = try CallWire.updateMessage(role: CallWire.roleUpdateOffer, callId: callId, seq: 1, media: "video", parties: parties)
        let answer = try CallWire.updateMessage(role: CallWire.roleUpdateAnswer, callId: callId, seq: 1, media: "video", parties: parties)
        try expectNoCrossVerify(offer, answer)
        // Nor media, nor the call, nor the parties.
        let audio = try CallWire.updateMessage(role: CallWire.roleUpdateOffer, callId: callId, seq: 1, media: "audio", parties: parties)
        let swapped = try CallWire.Parties(caller: callee.vaultIk, callee: caller.vaultIk)
        let swappedMessage = try CallWire.updateMessage(role: CallWire.roleUpdateOffer, callId: callId, seq: 1, media: "video", parties: swapped)
        try expectNoCrossVerify(offer, audio)
        try expectNoCrossVerify(offer, swappedMessage)
    }

    /// Signed by the caller's device and vouched by its vault over [a], neither signature verifies over [b], and the
    /// reverse; and neither verifies under the other member's keys.
    private func expectNoCrossVerify(_ a: [UInt8], _ b: [UInt8]) throws {
        func sigs(_ m: [UInt8]) throws -> ([UInt8], [UInt8]) {
            (
                try CallWire.signUpdate(deviceIk: caller.device, message: m),
                try caller.vault.sign(label: CallWire.labelVouch, CallWire.vouchMessage(deviceIk: caller.deviceIk, message: m))
            )
        }
        for (signed, other) in [(a, b), (b, a)] {
            let (d, v) = try sigs(signed)
            #expect(throws: CryptoError.self) {
                try CallWire.verifyUpdate(vaultIk: caller.vaultIk, deviceIk: caller.deviceIk, message: other, deviceSig: d, vaultSig: v)
            }
            // Each signature alone fails too.
            #expect(!Ed25519.verify(caller.deviceIk, label: CallWire.labelShare, other, d))
            #expect(!Ed25519.verify(caller.vaultIk, label: CallWire.labelVouch, CallWire.vouchMessage(deviceIk: caller.deviceIk, message: other), v))
            #expect(throws: CryptoError.self) {
                try CallWire.verifyUpdate(vaultIk: callee.vaultIk, deviceIk: caller.deviceIk, message: signed, deviceSig: d, vaultSig: v)
            }
            #expect(throws: CryptoError.self) {
                try CallWire.verifyUpdate(vaultIk: caller.vaultIk, deviceIk: callee.deviceIk, message: signed, deviceSig: d, vaultSig: v)
            }
        }
    }

    @Test func anUpdateIsNeverAShare() throws {
        let m = try CallWire.updateMessage(role: CallWire.roleUpdateOffer, callId: callId, seq: 1, media: "video", parties: parties)
        let sig = try CallWire.signUpdate(deviceIk: caller.device, message: m)
        let share = CallWire.shareMessage(role: CallWire.roleOffer, callId: callId, media: "video", share: m)
        #expect(!Ed25519.verify(caller.deviceIk, label: CallWire.labelShare, share, sig))
    }

    @Test func inputsAreValidated() throws {
        func make(role: String = CallWire.roleUpdateOffer, id: String? = nil, seq: Int = 1, media: String = "audio") throws -> [UInt8] {
            try CallWire.updateMessage(role: role, callId: id ?? callId, seq: seq, media: media, parties: parties)
        }
        _ = try make(seq: 65535)
        for bad in [0, -1, 65536] { #expect(throws: CryptoError.self) { try make(seq: bad) } }
        for role in ["offer", "answer", "offer2", "update-", "", "Update-Offer"] { #expect(throws: CryptoError.self) { try make(role: role) } }
        for media in ["", "Audio", "video "] { #expect(throws: CryptoError.self) { try make(media: media) } }
        #expect(throws: CryptoError.self) { try make(id: "") }
        #expect(throws: CryptoError.self) { try make(id: String(repeating: "a", count: 65)) }
        #expect(throws: CryptoError.self) { try make(id: "a\u{0}b") }
    }
}

// swiftlint:enable line_length
