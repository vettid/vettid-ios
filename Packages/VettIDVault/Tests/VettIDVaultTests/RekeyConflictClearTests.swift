import Foundation
import Testing
import VettIDCrypto
import VettIDRelay
@testable import VettIDVault

/// When the warning of a conflict of the vault's keys ends (chosen; not in the spec): when a replacement of the vault's keys
/// asked from this phone succeeded. The same second successor, refused again, does not raise it again, across restarts; a
/// different one does; the day of refused rekeys runs on.
extension VaultDeviceTests {
    private func record(_ d: VaultDevice) -> VaultRecord? { d.mem.withLock { d.st.vault } }

    private struct Conflicted {
        let device: VaultDevice
        let vault: FakeVault
        let second: NextKey
    }

    private func conflicted(_ store: InMemoryDeviceStateStore, _ secrets: DeviceSecrets) async throws -> Conflicted {
        let (d, v) = try await pairedDevice(store: store, secrets: secrets)
        let (k1, k2) = (try NextKey(), try NextKey())
        try await d.handle(try rotate(v, try link(v.ik, k1)))
        try await d.handle(try rotate(v, try link(v.ik, k2)))
        #expect(d.vaultKeysNotice == .conflict)
        return Conflicted(device: d, vault: v, second: k2)
    }

    @Test func aReplacementOfTheKeysFromThisPhoneClearsOnlyTheConflict() async throws {
        let (store, secrets) = (InMemoryDeviceStateStore(), try DeviceSecrets.generate())
        let c = try await conflicted(store, secrets)
        let (d, v) = (c.device, c.vault)
        // A day of refused rekeys is running too.
        let (k5, k6) = (try NextKey(), try NextKey())
        try await d.handle(v.msg(try rekey(v, d, as: k6, links: [try link(v.ik, k5)]).envelope))
        let refused = record(d)?.rekeyRefusedMs
        #expect(refused != nil)
        await d.keysReplaced()
        #expect(record(d)?.keyConflict == nil && d.vaultKeysNotice == nil)
        #expect(record(d)?.rekeyRefusedMs == refused)
        // Kept across a restart.
        d.stop()
        let again = try #require(try VaultDevice.load(config(store), secrets: secrets))
        #expect(record(again)?.keyConflict == nil && record(again)?.rekeyRefusedMs == refused)
        again.stop()
    }

    @Test func theSameSecondSuccessorAfterAClearDoesNotWarnAgainButADifferentOneDoes() async throws {
        let (store, secrets) = (InMemoryDeviceStateStore(), try DeviceSecrets.generate())
        let c = try await conflicted(store, secrets)
        let (d, v, k2) = (c.device, c.vault, c.second)
        await d.keysReplaced()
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
}
