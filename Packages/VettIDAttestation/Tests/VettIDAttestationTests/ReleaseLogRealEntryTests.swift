import CryptoKit
import Foundation
import Testing
@testable import VettIDAttestation
import VettIDCrypto

// swiftlint:disable line_length

/// The log half of the release log check against real bytes: one public Rekor v1 `dsse` entry and Sigstore's public
/// TrustedRoot (Resources/SOURCE.md). The entry is another publisher's (its verifier is a certificate), so the
/// envelope and body steps are tested with ``TestReleaseLog``; this suite pins the leaf hash, the inclusion proof, the
/// checkpoint's note format and signature, the SET's canonical JSON and the root's parsing to what Rekor really serves.
@Suite struct ReleaseLogRealEntryTests {
    let host = "rekor.sigstore.dev"

    private func load() throws -> (entry: LogBundle.Entry, root: ReleaseLogRoot) {
        let api = try resourceObject("releaselog", "rekor-entry-4287527259.json")
        let v = try #require(api.members.first).value.asObject()
        let proof = try v.obj("verification").obj("inclusionProof")
        let entry = LogBundle.Entry(
            logIndex: try v.uint("logIndex", min: 0, max: StrictJson.maxSafeInteger),
            logID: try Bytes.unhex(try v.string("logID")),
            kind: "dsse", version: "0.0.1",
            integratedTime: try v.uint("integratedTime", min: 0, max: StrictJson.maxSafeInteger),
            signedEntryTimestamp: try v.obj("verification").base64("signedEntryTimestamp"),
            proofIndex: try proof.uint("logIndex", min: 0, max: StrictJson.maxSafeInteger),
            treeSize: try proof.uint("treeSize", min: 0, max: StrictJson.maxSafeInteger),
            rootHash: try Bytes.unhex(try proof.string("rootHash")),
            hashes: try proof.array("hashes").map { try Bytes.unhex(try $0.asString()) },
            checkpoint: try proof.string("checkpoint"),
            body: try v.base64("body")
        )
        return (entry, try ReleaseLogRoot(json: try resource("releaselog", "sigstore-trusted-root.json")))
    }

    private func log(_ root: ReleaseLogRoot, _ e: LogBundle.Entry) throws -> ReleaseLogRoot.Log {
        try #require(root.logs.first { $0.logID == e.logID && $0.baseUrl == "https://" + host })
    }

    @Test func sigstoresRootListsTheV1LogWithItsP256Key() throws {
        let (e, root) = try load()
        let l = try log(root, e)
        #expect(l.key != nil)
        #expect(l.isValid(at: Date(timeIntervalSince1970: TimeInterval(e.integratedTime))))
        // The 2025 shard of the v2 log is listed with an Ed25519 key, which a v1 check never accepts.
        #expect(root.logs.contains { $0.keyDetails == "PKIX_ED25519" && $0.key == nil })
    }

    @Test func theBodyIsADsseEntry() throws {
        let (e, _) = try load()
        let body = try StrictJson.parseObject(e.body)
        #expect(try body.string("kind") == "dsse")
        #expect(try body.string("apiVersion") == "0.0.1")
        // Another publisher's: its verifier is a certificate, which the check refuses.
        let verifier = try body.obj("spec").array("signatures")[0].asObject().base64("verifier")
        #expect(ReleaseLogCheck.pemPublicKey(verifier) == nil)
    }

    @Test func theInclusionProofReachesTheRootHash() throws {
        let (e, _) = try load()
        #expect(Merkle.root(leaf: Merkle.leafHash(e.body), index: e.proofIndex, size: e.treeSize, path: e.hashes) == e.rootHash)
        var broken = e.hashes
        broken[3][0] ^= 1
        #expect(Merkle.root(leaf: Merkle.leafHash(e.body), index: e.proofIndex, size: e.treeSize, path: broken) != e.rootHash)
        #expect(Merkle.root(leaf: Merkle.leafHash(e.body), index: e.proofIndex + 1, size: e.treeSize, path: e.hashes) != e.rootHash)
    }

    @Test func theCheckpointIsTheProofsAndVerifies() throws {
        let (e, root) = try load()
        let l = try log(root, e)
        let cp = try Checkpoint.parse(e.checkpoint)
        #expect(cp.size == e.treeSize)
        #expect(cp.rootHash == e.rootHash)
        #expect(throws: Never.self) { try cp.verify(host: host, key: try #require(l.key), spki: l.spki) }
        #expect(throws: ReleaseLogFailure.checkpointOrigin) { try cp.verify(host: "rekor.sigstage.dev", key: try #require(l.key), spki: l.spki) }
    }

    @Test func theSignedEntryTimestampVerifiesOverItsCanonicalJson() throws {
        let (e, root) = try load()
        let key = try #require(try log(root, e).key)
        #expect(EcdsaDer.verify(der: e.signedEntryTimestamp, message: ReleaseLogCheck.setMessage(e), key: key))
        let moved = LogBundle.Entry(
            logIndex: e.logIndex + 1, logID: e.logID, kind: e.kind, version: e.version, integratedTime: e.integratedTime,
            signedEntryTimestamp: e.signedEntryTimestamp, proofIndex: e.proofIndex, treeSize: e.treeSize, rootHash: e.rootHash,
            hashes: e.hashes, checkpoint: e.checkpoint, body: e.body
        )
        #expect(!EcdsaDer.verify(der: e.signedEntryTimestamp, message: ReleaseLogCheck.setMessage(moved), key: key))
    }
}

/// Strict DER for ECDSA P-256 signatures.
@Suite struct EcdsaDerTests {
    private let raw = [UInt8](repeating: 0x11, count: 32) + [UInt8](repeating: 0x22, count: 32)

    @Test func strictDerRoundTrips() {
        #expect(EcdsaDer.raw(TestReleaseLog.der(raw)) == raw)
        let high = [UInt8](repeating: 0x81, count: 32) + [UInt8](repeating: 0x01, count: 32)
        #expect(EcdsaDer.raw(TestReleaseLog.der(high)) == high)
    }

    @Test func otherEncodingsAreRefused() {
        let der = TestReleaseLog.der(raw)
        #expect(EcdsaDer.raw(TestReleaseLog.der(raw, padR: true)) == nil, "a needless leading zero")
        #expect(EcdsaDer.raw(der + [0]) == nil, "a trailing byte")
        #expect(EcdsaDer.raw([0x30, 0x81, UInt8(der.count - 2)] + der.dropFirst(2)) == nil, "a long-form length")
        var negative = der
        negative[4] = 0x91 // r's first byte with the high bit set and no leading zero
        #expect(EcdsaDer.raw(negative) == nil, "a negative integer")
        #expect(EcdsaDer.raw(raw) == nil, "raw r || s")
        let zeroR = TestReleaseLog.der([UInt8](repeating: 0, count: 32) + Array(raw[32...]))
        #expect(EcdsaDer.raw(zeroR) == nil, "r = 0")
        let rIsN = TestReleaseLog.der(EcdsaDer.order + Array(raw[32...]))
        #expect(EcdsaDer.raw(rIsN) == nil, "r = n")
    }

    @Test func lowSIsAtMostHalfTheOrder() {
        #expect(EcdsaDer.isLowS(Array(raw[..<32]) + EcdsaDer.halfOrder))
        var above = EcdsaDer.halfOrder
        above[31] += 1
        #expect(!EcdsaDer.isLowS(Array(raw[..<32]) + above))
        #expect(TestReleaseLog.negateS(TestReleaseLog.negateS(raw)) == raw)
    }

    /// A path that ends before the claimed tree size is used up proves nothing, even when it hashes to a real subtree.
    @Test func aProofTooShortForItsTreeSizeIsRefused() {
        let leaves = (0..<3).map { Merkle.leafHash([UInt8($0)]) }
        let pair = Merkle.nodeHash(leaves[0], leaves[1])
        #expect(Merkle.root(leaf: leaves[0], index: 0, size: 2, path: [leaves[1]]) == pair)
        #expect(Merkle.root(leaf: leaves[0], index: 0, size: 3, path: [leaves[1]]) == nil)
        #expect(Merkle.root(leaf: leaves[0], index: 0, size: 3, path: [leaves[1], leaves[2]]) == TestReleaseLog.mth(leaves))
        #expect(Merkle.root(leaf: leaves[2], index: 3, size: 3, path: []) == nil, "an index outside the tree")
    }

    @Test func paeIsDsseV1() {
        #expect(ReleaseLogCheck.pae("t", Array("ab".utf8)) == Array("DSSEv1 1 t 2 ab".utf8))
    }
}

// swiftlint:enable line_length
