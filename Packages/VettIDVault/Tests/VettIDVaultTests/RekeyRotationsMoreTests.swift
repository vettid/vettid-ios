import Foundation
import Testing
@testable import VettIDVault
import VettIDCrypto
import VettIDRelay

// Fixtures stay on one line each.
// swiftlint:disable line_length

/// More of ``RekeyRotationsTests``: what a followed link does to the answers waiting, to a save that failed, to a refused
/// deposit; the record read back; chains with a gap or ending early; `identity.rotate`'s `rotations` (VAULT-MESSAGING §3.4.1
/// "A device or agent and its vault's links", S8).
extension VaultDeviceTests {
    private func awaitingCount(_ d: VaultDevice) -> Int { d.mem.withLock { d.awaiting.count } }

    private func rotateObject(_ last: Rotation, _ all: [String]) throws -> JsonObject {
        try StrictJson.parseObject(Array(#"{"rotation":\#(last.marshal()),"rotations":[\#(all.joined(separator: ","))]}"#.utf8))
    }

    // MARK: restore

    /// An answer restored at load that is pinned to an ik other than the stored one ends before any bytes are sent again; one
    /// pinned to the stored ik stays.
    @Test func aRestoredAnswerPinnedToAnotherIkEndsAtLoad() async throws {
        let store = InMemoryDeviceStateStore()
        let secrets = try DeviceSecrets.generate()
        let (d, v) = try await pairedDevice(store: store, secrets: secrets)
        try await d.handle(v.msg(try v.rekey(d).envelope))
        _ = try await relay.nextDeposit()
        d.stop()
        // As it was: the answer pinned to the stored ik survives a restart.
        let kept = try #require(try VaultDevice.load(config(store), secrets: secrets))
        #expect(awaitingCount(kept) == 1)
        kept.stop()
        // A state with the new ik beside the old answer: the answer ends.
        let state = try savedState(store)
        state.vault?.ik = Base64s.encodeStd(Ed25519PrivateKey.generate().publicKey)
        store.save(Array(try JSONEncoder().encode(state)))
        let moved = try #require(try VaultDevice.load(config(store), secrets: secrets))
        #expect(awaitingCount(moved) == 0)
        relay.serveMailbox = true
        await moved.resendResps()
        #expect(await relay.noDeposit(within: 0.2))
        moved.stop()
    }

    // MARK: the record

    @Test func aRecordedLinkIsRecognizedByAllThreeFields() async throws {
        let (d, v) = try await pairedDevice()
        let (k1, other) = (try NextKey(), try NextKey())
        let l01 = try link(v.ik, k1)
        try await d.handle(try rotate(v, l01))
        // The same iks with another KEM key: no recorded link, a second successor.
        let sameIks = try Rotation.create(old: v.ik, new: k1.ik, newKem: other.kem.publicKey)
        expectKind(.protocolViolation, "second successor") { _ = try d.mem.withLock { try d.resolveVaultLinksLocked([sameIks]) } }
        let ini = try rekey(v, d, as: k1, links: [sameIks])
        try await d.handle(v.msg(ini.envelope))
        #expect(await relay.noDeposit(within: 0.2))
        #expect(try d.vaultIdentityKey() == k1.ik.publicKey)
    }

    /// The record is written, read back after a restart, and still skips and refuses.
    @Test func theRecordIsReadBackFromDisk() async throws {
        let store = InMemoryDeviceStateStore()
        let secrets = try DeviceSecrets.generate()
        let (d, v) = try await pairedDevice(store: store, secrets: secrets)
        let (k1, other) = (try NextKey(), try NextKey())
        let l01 = try link(v.ik, k1)
        try await d.handle(try rotate(v, l01))
        let disk = try #require(try savedState(store).vault?.followedLinks)
        #expect(disk == [FollowedLink(old: Base64s.encodeStd(l01.oldIk), new: Base64s.encodeStd(l01.newIk), kem: Base64s.encodeStd(l01.newKem.bytes))])
        d.stop()
        let again = try #require(try VaultDevice.load(config(store), secrets: secrets))
        #expect(again.mem.withLock { again.st.vault?.followedLinks } == disk)
        let ini = try rekey(v, again, as: k1, links: [l01])
        try await again.handle(v.msg(ini.envelope))
        try await finish(ini, v, again)
        expectKind(.protocolViolation, "second successor") { _ = try again.mem.withLock { try again.resolveVaultLinksLocked([try link(v.ik, other)]) } }
        again.stop()
    }

    /// Links all recorded must lead up to the key held; a gap after skipped links is a broken chain.
    @Test func recordedLinksMustEndAtTheKeyHeldAndHaveNoGap() async throws {
        let (d, v) = try await pairedDevice()
        let (k1, k2, k3) = (try NextKey(), try NextKey(), try NextKey())
        let (l01, l12, l23) = (try link(v.ik, k1), try link(k1.ik, k2), try link(k2.ik, k3))
        try await d.handle(try rotate(v, l01))
        try await d.handle(try rotate(v, l12))
        // Every link recorded, ending at k1 while the vault holds k2: a rekey is refused, whoever signs it.
        for key in [k1, k2] {
            try await d.handle(v.msg(try rekey(v, d, as: key, links: [l01]).envelope))
            #expect(await relay.noDeposit(within: 0.2))
        }
        // An identity.rotate ending earlier is a late copy: ignored, no error, nothing moves.
        try d.followRotation(try rotateObject(l01, [l01.marshal()]))
        #expect(try d.vaultIdentityKey() == k2.ik.publicKey)
        // A gap after skipped links (l01, then l23 without l12): refused, nothing moves.
        expectKind(.signature, "rotation chain") { _ = try d.mem.withLock { try d.resolveVaultLinksLocked([l01, l23]) } }
        #expect(throws: CryptoError.self) { try d.followRotation(try rotateObject(l23, [l01.marshal(), l23.marshal()])) }
        #expect(try d.vaultIdentityKey() == k2.ik.publicKey)
        // The whole chain to the key held is answered.
        let ok = try rekey(v, d, as: k2, links: [l01, l12])
        try await d.handle(v.msg(ok.envelope))
        try await finish(ok, v, d)
    }

    // MARK: answers ended by a move

    private func lostFirstAnswer() {
        relay.refuseStatus = 503
        relay.refuseDeposits = RelayError.internalError
        relay.refuseOnly = 1
        relay.recordRefused = true
    }

    /// An answer whose `hs.resp` may not have reached the relay, and one waiting out a quota, end when the vault's ik moves:
    /// nothing is sent again.
    private func unsentAnswerEnds(quota: Bool) async throws {
        let up = Box<TimeInterval>(1000)
        let store = InMemoryDeviceStateStore()
        let (d, v) = try await pairedDevice(store: store, cfg: config(store, uptime: { up.value }))
        if quota {
            relay.refuseStatus = 429
            relay.refuseDeposits = RelayError.quotaExceeded
            relay.refuseQuota = "mailbox"
            relay.refuseOnly = 1
        } else {
            lostFirstAnswer()
        }
        try await d.handle(v.msg(try v.rekey(d).envelope))
        if !quota { _ = try await relay.nextDeposit() } // the copy the relay stored, its answer lost
        relay.recordRefused = false
        #expect(d.mem.withLock { d.awaiting.first?.respBytes != nil })
        try await d.handle(try rotate(v, try link(v.ik, try NextKey())))
        #expect(awaitingCount(d) == 0)
        #expect(try savedState(store).vault?.awaiting.isEmpty == true)
        up.value += 4000
        await d.resendResps()
        #expect(await relay.noDeposit(within: 0.2))
        d.stop()
    }

    @Test func anAnswerWhoseRespMayNotHaveArrivedEndsWhenTheIkMoves() async throws { try await unsentAnswerEnds(quota: false) }

    @Test func anAnswerInItsQuotaWaitEndsWhenTheIkMoves() async throws { try await unsentAnswerEnds(quota: true) }

    /// An answer not yet handed to the relay when the key moves is never deposited.
    @Test func anAnswerNeverDepositedEndsWhenTheIkMoves() async throws {
        let (d, v) = try await pairedDevice()
        let move = try rotate(v, try link(v.ik, try NextKey()))
        d.beforeRespDeposit = { [d] in try? await d.handle(move) }
        try await d.handle(v.msg(try v.rekey(d).envelope))
        d.beforeRespDeposit = nil
        #expect(awaitingCount(d) == 0)
        #expect(await relay.noDeposit(within: 0.3))
    }

    // MARK: a failed save, no valid token

    /// A save that fails after the key moved: the followed key may stay in memory without the answer; the next save keeps it,
    /// and the redelivered `hs.init` is answered after a reopen.
    @Test func afterAFailedSaveTheRedeliveryIsAnswered() async throws {
        let store = FlakyStore()
        let secrets = try DeviceSecrets.generate()
        let (d, v) = try await pairedDevice(store: store, secrets: secrets)
        let k1 = try NextKey()
        let ini = try rekey(v, d, as: k1, links: [try link(v.ik, k1)])
        let delivery = v.msg(ini.envelope)
        store.arm()
        await #expect(throws: (any Error).self) { try await d.handle(delivery) }
        #expect(await relay.noDeposit(within: 0.3), "no answer before it is stored")
        #expect(try d.vaultIdentityKey() == k1.ik.publicKey, "followed, without an answer")
        store.disarm()
        try await d.handle(try v.seal("relay.token.refresh", "{}")) // another save
        _ = try await relay.nextDeposit()
        d.stop()
        let again = try #require(try VaultDevice.load(config(store), secrets: secrets))
        #expect(try again.vaultIdentityKey() == k1.ik.publicKey)
        try await again.handle(delivery)
        try await finish(ini, v, again)
        again.stop()
    }

    /// An expired standing token: the device does not look at it; the relay refuses the `hs.resp` for good, the answer ends
    /// with its mark, the key move stays, and the vault's next rekey (the same links, all followed) is answered.
    @Test func anExpiredTokenLeavesTheKeyMovedAndTheNextRekeyIsAnswered() async throws {
        let store = InMemoryDeviceStateStore()
        let (d, v) = try await pairedDevice(store: store)
        let k1 = try NextKey()
        let l01 = try link(v.ik, k1)
        relay.refuseDeposits = RelayError.tokenExpired
        relay.refuseOnly = 1
        try await d.handle(v.msg(try rekey(v, d, as: k1, links: [l01]).envelope))
        for _ in 0..<200 where awaitingCount(d) != 0 { try await Task.sleep(nanoseconds: 10_000_000) }
        #expect(awaitingCount(d) == 0)
        #expect(try d.vaultIdentityKey() == k1.ik.publicKey)
        #expect(try savedState(store).vault?.ik == Base64s.encodeStd(k1.ik.publicKey))
        let next = try rekey(v, d, as: k1, links: [l01])
        try await d.handle(v.msg(next.envelope))
        try await finish(next, v, d)
    }

    // MARK: the confirmed epoch

    /// A rekey with links under the confirmed epoch while it is not current is answered as if current, and follows them.
    @Test func aRekeyWithLinksUnderTheConfirmedEpochIsAnswered() async throws {
        let (d, v) = try await pairedDevice()
        let ini = try v.rekey(d)
        try await d.handle(v.msg(ini.envelope))
        let res = try ini.handleResp(try await relay.nextDeposit().payload, collectSender: d.relayAddr.pk, now: Date())
        try await d.handle(v.msg(res.fin))
        _ = try await relay.nextDeposit() // hs.confirm
        _ = try await relay.nextDeposit() // device.features
        // The vault, still on the old epoch, rekeys again after a key change.
        let k1 = try NextKey()
        let second = try rekey(v, d, as: k1, links: [try link(v.ik, k1)])
        try await d.handle(v.msg(second.envelope))
        #expect(try d.vaultIdentityKey() == k1.ik.publicKey)
        _ = try await relay.nextDeposit() // hs.confirm again, under the confirmed epoch
        let r2 = try second.handleResp(try await relay.nextDeposit().payload, collectSender: d.relayAddr.pk, now: Date())
        let before = d.mem.withLock { d.keyring.current()?.ctx }
        try await d.handle(v.msg(r2.fin))
        #expect(try d.vaultIdentityKey() == k1.ik.publicKey)
        // The `hs.fin` activates the new epoch, though the rekey came under the confirmed epoch that was not current.
        #expect(before != r2.epoch.ctx)
        #expect(d.mem.withLock { d.keyring.current()?.ctx } == r2.epoch.ctx)
    }

    // MARK: identity.rotate's rotations

    @Test func anIdentityRotatesRotationsAreRead() async throws {
        let (d, v) = try await pairedDevice()
        let (k1, k2) = (try NextKey(), try NextKey())
        let (l01, l12) = (try link(v.ik, k1), try link(k1.ik, k2))
        let start = try d.vaultIdentityKey()
        // More than 32 entries, and a wrong or unreadable element: refused, nothing moves.
        let many = Array(repeating: l01.marshal(), count: 33)
        #expect(throws: CryptoError.self) { try d.followRotation(try rotateObject(l01, many)) }
        let unrelated = try link(Ed25519PrivateKey.generate(), try NextKey())
        #expect(throws: CryptoError.self) { try d.followRotation(try rotateObject(l12, [unrelated.marshal(), l12.marshal()])) }
        #expect(throws: CryptoError.self) { try d.followRotation(try rotateObject(l01, [#"{"v":1}"#, l01.marshal()])) }
        #expect(throws: CryptoError.self) { try d.followRotation(try rotateObject(l01, [#""text""#, l01.marshal()])) }
        #expect(try d.vaultIdentityKey() == start)
        // No list: the one link, as before.
        try d.followRotation(try StrictJson.parseObject(Array(#"{"rotation":\#(l01.marshal())}"#.utf8)))
        #expect(try d.vaultIdentityKey() == k1.ik.publicKey)
    }

    /// The four vector cases given as `rotation_json` (the statement's exact text): refused, nothing moves.
    @Test func theVectorsFormCasesAreRefusedAsAnIdentityRotate() async throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("VettIDCrypto/Tests/VettIDCryptoTests/Resources/vectors/identity_rotate.json")
        let doc = try StrictJson.parseObject(Array(try Data(contentsOf: url)))
        let forms = try doc.array("cases").map { try $0.asObject() }.filter { $0.has("rotation_json") }
        #expect(forms.count == 4)
        for c in forms {
            let name = try c.string("name")
            let (d, _) = try await pairedDevice()
            let start = try c.string("start_ik_b64")
            d.mem.withLock { d.st.vault?.ik = start }
            let text = try c.string("rotation_json")
            #expect(throws: CryptoError.self, "\(name)") { try d.followRotation(try StrictJson.parseObject(Array(#"{"rotation":\#(text)}"#.utf8))) }
            #expect(throws: CryptoError.self, "\(name) in rotations") {
                try d.followRotation(try StrictJson.parseObject(Array(#"{"rotation":\#(text),"rotations":[\#(text)]}"#.utf8)))
            }
            #expect(d.mem.withLock { d.st.vault?.ik } == start, "\(name)")
        }
    }
}

// swiftlint:enable line_length
