import Foundation
import Testing
@testable import VettIDCrypto

/// A vault's rekey of this device carries its identity links (VAULT-MESSAGING §6.2, §3.4.1 S8), built from the shared
/// vector `identity_rotate.json` (§3.4, §3.4.1).
struct RekeyRotationsTests {
    private static func text(_ b: [UInt8]) -> String { String(bytes: b, encoding: .utf8) ?? "" }
    private func text(_ b: [UInt8]) -> String { Self.text(b) }
    private let now = Date(timeIntervalSince1970: 1_790_856_000)

    /// The vector's key `i`: identity and KEM keys from the seeds the file gives.
    static func keys(_ doc: VectorDoc, _ i: Int) throws -> (ik: Ed25519PrivateKey, kem: KemPrivateKey) {
        let k = try doc.o.array("keys")[i].asObject()
        return (
            try Ed25519PrivateKey.fromSeed(try Bytes.unhex(try k.string("ik_seed_hex"))),
            try KemPrivateKey.fromSeed(try Bytes.unhex(try k.string("kem_seed_hex")))
        )
    }

    static func links(_ name: String) throws -> [Rotation] {
        let doc = try VectorDoc.load("identity_rotate.json")
        let c = try #require(try doc.o.array("cases").map { try $0.asObject() }.first { try $0.string("name") == name })
        return try c.array("rotations").map { try Rotation.parse(try $0.asObject()) }
    }

    private func principal(_ kem: KemPublicKey, ik: [UInt8]) throws -> Principal {
        let s = Ed25519PrivateKey.generate()
        let relay = RelayAddr(url: "https://relay.vettid.org", mailbox: Mailbox.id(s.publicKey), pk: s.publicKey)
        return Principal(ik: ik, kem: kem, relay: relay)
    }

    /// The marshaled body of an `hs.init` of [purpose] carrying [links].
    private func body(_ purpose: Purpose, _ links: [Rotation], kem: KemPublicKey, ik: [UInt8]) throws -> [UInt8] {
        // A reconnect marshals with its links; the purpose is then renamed, so that the parse sees what a vault sends.
        let tok = "v4.public." + "dGVzdA"
        let init0 = HsInit(
            purpose: .reconnect, ctx: "ctx", from: try principal(kem, ik: ik), eph: try KemPrivateKey.generate().publicKey,
            token: tok, reconnectToken: tok, rotations: links
        )
        let marshaled = text(try init0.marshal())
        let renamed = marshaled.replacingOccurrences(of: #""purpose":"reconnect""#, with: #""purpose":"\#(purpose.rawValue)""#)
        return Array(renamed.utf8)
    }

    /// The fault: a rekey's `hs.init` with one link (key 0 to key 1) was refused at the parse.
    @Test func aRekeyHsInitCarriesItsLinks() throws {
        let doc = try VectorDoc.load("identity_rotate.json")
        let k1 = try Self.keys(doc, 1)
        let links = try Self.links("single")
        let parsed = try HsInit.parse(try body(.rekey, links, kem: k1.kem.publicKey, ik: k1.ik.publicKey))
        #expect(parsed.purpose == .rekey)
        #expect(parsed.rotations.count == 1)
    }

    /// Whatever makes `rotations` unreadable (a wrong array type, an element that is no object, a missing field) is the one
    /// `format("rotations")`; another fault of the message is not.
    @Test func unreadableRotationsAreOneFormatError() throws {
        let doc = try VectorDoc.load("identity_rotate.json")
        let k1 = try Self.keys(doc, 1)
        let good = text(try body(.rekey, try Self.links("single"), kem: k1.kem.publicKey, ik: k1.ik.publicKey))
        let start = try #require(good.range(of: #""rotations":"#))
        let head = String(good[..<start.lowerBound])
        let tail = String(good[good.index(after: try #require(good[start.upperBound...].firstIndex(of: "]")))...])
        for rotations in [#""x""#, "5", "[5]", "[null]", #"[{"v":1}]"#, "[{}]", "{}"] {
            let b = Array((head + #""rotations":"# + rotations + tail).utf8)
            #expect(throws: CryptoError.format("rotations")) { _ = try HsInit.parse(b) }
        }
        // Another fault is its own: an unknown purpose.
        let other = Array(good.replacingOccurrences(of: #""purpose":"rekey""#, with: #""purpose":"nope""#).utf8)
        do { _ = try HsInit.parse(other) } catch { #expect(error as? CryptoError != .format("rotations")) }
    }

    @Test func rotationsAreForReconnectsAndRekeysOnly() throws {
        let doc = try VectorDoc.load("identity_rotate.json")
        let k1 = try Self.keys(doc, 1)
        let links = try Self.links("single")
        for purpose in Purpose.allCases {
            let b = try body(purpose, links, kem: k1.kem.publicKey, ik: k1.ik.publicKey)
            if purpose.carriesRotations {
                #expect(try HsInit.parse(b).rotations.count == 1, "\(purpose)")
            } else {
                expectCrypto(.format, "\(purpose)") { _ = try HsInit.parse(b) }
            }
            // hs.resp
            let tok: String? = purpose == .reconnect ? "v4.public." + "dGVzdA" : nil
            let r = HsResp(token: tok, reconnectToken: tok, suite: 2, rotations: links, sig: rep(1, 64))
            if purpose.carriesRotations {
                #expect(try r.marshal(purpose).isEmpty == false)
                #expect(try HsResp.parse(try r.marshal(purpose), purpose).rotations.count == 1)
            } else {
                expectCrypto(.format, "\(purpose)") { _ = try r.marshal(purpose) }
            }
        }
    }

    @Test func aRekeyTakesAtMost32LinksAndAnEmptyListReadsAsAbsent() throws {
        let doc = try VectorDoc.load("identity_rotate.json")
        let k1 = try Self.keys(doc, 1)
        let chain32 = try Self.links("chain_32")
        #expect(chain32.count == 32)
        #expect(try HsInit.parse(try body(.rekey, chain32, kem: k1.kem.publicKey, ik: k1.ik.publicKey)).rotations.count == 32)
        let tooMany = chain32 + [try Self.links("single")[0]]
        // Our own marshal refuses 33 links; a vault's body that has them is built by hand and refused at the parse.
        expectCrypto(.format) { _ = try body(.rekey, tooMany, kem: k1.kem.publicKey, ik: k1.ik.publicKey) }
        let ok = text(try body(.rekey, chain32, kem: k1.kem.publicKey, ik: k1.ik.publicKey))
        let link = try Self.links("single")[0].marshal()
        let many = ok.replacingOccurrences(of: #""rotations":["#, with: #""rotations":["# + link + ",")
        expectCrypto(.format) { _ = try HsInit.parse(Array(many.utf8)) }
        // An empty array: absent, and marshaled as absent.
        let base = text(try body(.rekey, [], kem: k1.kem.publicKey, ik: k1.ik.publicKey))
        let empty = base.replacingOccurrences(of: #""suites":"#, with: #""rotations":[],"suites":"#)
        let parsed = try HsInit.parse(Array(empty.utf8))
        #expect(parsed.rotations.isEmpty)
        #expect(!text(try parsed.marshal()).contains("rotations"))
        // Any other purpose with an empty array is refused as before.
        let conn = empty.replacingOccurrences(of: #""purpose":"rekey""#, with: #""purpose":"app""#)
        expectCrypto(.format) { _ = try HsInit.parse(Array(conn.utf8)) }
    }

    // MARK: the whole rekey

    private struct Side {
        let ik: Ed25519PrivateKey
        let kem: KemPrivateKey
        let relaySigner = Ed25519PrivateKey.generate()
        var relay: RelayAddr {
            RelayAddr(url: "https://relay.vettid.org", mailbox: Mailbox.id(relaySigner.publicKey), pk: relaySigner.publicKey)
        }
    }

    private let policy = Policy.vaultToDevice

    /// The vault (initiator of the rekey, identity key 0 of the vector at pairing) and the device (responder).
    private func paired(_ vault0: Side, _ device: Side) throws -> (vault: Epoch, device: Epoch) {
        let tok = "v4.public." + "dGVzdA"
        let i = try Initiator.create(
            InitiatorConfig(
                purpose: .app, ctx: "vault-0001", identity: vault0.ik, staticKem: vault0.kem.publicKey, relay: vault0.relay,
                token: tok, responderIk: device.ik.publicKey, responderEk: device.kem.publicKey,
                responderRelayKey: device.relaySigner.publicKey, policy: policy, now: now
            )
        )
        let p = try PendingInit.open(i.envelope, lookup: { $0 == device.kem.publicKey.kid ? device.kem : nil }, now: now)
        let (r, resp) = try p.respond(
            ResponderConfig(identity: device.ik, token: tok, policy: policy, collectSender: vault0.relaySigner.publicKey, now: now)
        )
        let res = try i.handleResp(resp, collectSender: device.relaySigner.publicKey, now: now)
        let fr = try r.handleFin(res.fin, collectSender: vault0.relaySigner.publicKey, now: now)
        return (res.epoch, fr.epoch)
    }

    /// A rekey `hs.init` from the vault, under [identity] with [kem], carrying [links], answered by the device that
    /// holds [known] (and the key the chain resolves to, or the default resolver).
    private func rekey(
        identity: Ed25519PrivateKey, kem: KemPublicKey, links: [Rotation], known: [UInt8],
        chain: (([Rotation]) throws -> (ik: [UInt8], kem: KemPublicKey?))? = nil
    ) throws {
        let doc = try VectorDoc.load("identity_rotate.json")
        let k0 = try Self.keys(doc, 0)
        let vault = Side(ik: k0.ik, kem: k0.kem)
        let device = Side(ik: Ed25519PrivateKey.generate(), kem: try KemPrivateKey.generate())
        let (ve, de) = try paired(vault, device)
        let i = try Initiator.create(
            InitiatorConfig(
                purpose: .rekey, ctx: "", identity: identity, staticKem: kem, relay: vault.relay, rotations: links,
                responderIk: device.ik.publicKey, responderEk: nil, responderRelayKey: device.relaySigner.publicKey,
                current: ve, policy: policy, now: now
            )
        )
        let cfg = ResponderConfig(
            identity: device.ik, policy: policy, collectSender: vault.relaySigner.publicKey,
            recordRelayKey: vault.relaySigner.publicKey, knownInitiatorIk: known, now: now, rekeyChain: chain
        )
        let (r, resp) = try PendingInit.openRekey(i.envelope, current: de, now: now).respond(cfg)
        // hs.fin is signed under the new ik, and the device checks it under that key.
        let res = try i.handleResp(resp, collectSender: device.relaySigner.publicKey, now: now)
        _ = try r.handleFin(res.fin, collectSender: vault.relaySigner.publicKey, now: now)
    }

    @Test func aRekeyWithAValidChainIsAnsweredAndItsFinVerifiesUnderTheNewIk() throws {
        let doc = try VectorDoc.load("identity_rotate.json")
        let (k0, k1) = (try Self.keys(doc, 0), try Self.keys(doc, 1))
        try rekey(identity: k1.ik, kem: k1.kem.publicKey, links: try Self.links("single"), known: k0.ik.publicKey)
    }

    @Test func aRekeyWithoutLinksKeepsTheRuleOfTheKnownIk() throws {
        let doc = try VectorDoc.load("identity_rotate.json")
        let (k0, k1) = (try Self.keys(doc, 0), try Self.keys(doc, 1))
        try rekey(identity: k0.ik, kem: k0.kem.publicKey, links: [], known: k0.ik.publicKey)
        expectCrypto(.protocolViolation) { try rekey(identity: k1.ik, kem: k1.kem.publicKey, links: [], known: k0.ik.publicKey) }
    }

    @Test func aRekeyWhoseChainIsWrongIsRefused() throws {
        let doc = try VectorDoc.load("identity_rotate.json")
        let (k0, k1, k2) = (try Self.keys(doc, 0), try Self.keys(doc, 1), try Self.keys(doc, 2))
        let single = try Self.links("single")
        // The chain does not start at the known ik.
        expectCrypto(.signature, "wrong start") {
            try rekey(identity: k1.ik, kem: k1.kem.publicKey, links: single, known: k2.ik.publicKey)
        }
        // A bad link signature.
        let bad = try Self.links("wrong_sig_old")
        expectCrypto(.signature, "bad signature") {
            try rekey(identity: k1.ik, kem: k1.kem.publicKey, links: bad, known: k0.ik.publicKey)
        }
        // The final ik is not from.ik.
        expectCrypto(.protocolViolation, "final ik") {
            try rekey(identity: k2.ik, kem: k1.kem.publicKey, links: single, known: k0.ik.publicKey)
        }
        // The last link's kem is not from.kem.
        expectCrypto(.protocolViolation, "kem") {
            try rekey(identity: k1.ik, kem: k2.kem.publicKey, links: single, known: k0.ik.publicKey)
        }
        // A caller's resolver can refuse, and its result is judged the same way.
        expectCrypto(.protocolViolation, "resolver") {
            try rekey(identity: k1.ik, kem: k1.kem.publicKey, links: single, known: k0.ik.publicKey) { _ in (k2.ik.publicKey, nil) }
        }
        try rekey(identity: k1.ik, kem: k1.kem.publicKey, links: single, known: k0.ik.publicKey) { _ in (k1.ik.publicKey, nil) }
    }

    /// The vector's cases that need no memory of followed links: what `Rotation.resolveChain` makes of them is the
    /// verdict of the file (`valid`, `final_ik_b64`, `final_kem_b64`), which a rekey's chain resolves from the known ik.
    @Test func theVectorsPlainChainsResolveAsTheFileSays() throws {
        let doc = try VectorDoc.load("identity_rotate.json")
        var checked = 0
        for c in try doc.o.array("cases").map({ try $0.asObject() }) where c.has("rotations") && !c.has("known") {
            let name = try c.string("name")
            let start = try c.base64("start_ik_b64")
            let links = try c.array("rotations").map { try Rotation.parse(try $0.asObject()) }
            let libraryValid = try c.bool("library_valid")
            if libraryValid {
                let (ik, kem) = try Rotation.resolveChain(start, links)
                let key = c.has("final_ik_b64") ? "final_ik_b64" : "library_final_ik_b64"
                let kemKey = c.has("final_kem_b64") ? "final_kem_b64" : "library_final_kem_b64"
                #expect(ik == (try c.base64(key)), "\(name)")
                #expect(kem?.bytes == (try c.base64(kemKey)), "\(name)")
            } else {
                #expect(throws: CryptoError.self, "\(name)") { _ = try Rotation.resolveChain(start, links) }
            }
            checked += 1
        }
        #expect(checked == 14)
    }
}
