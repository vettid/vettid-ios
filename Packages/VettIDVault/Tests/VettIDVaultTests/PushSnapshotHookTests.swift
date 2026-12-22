import Foundation
import Testing
import VettIDRelay
@testable import VettIDVault

/// What the device tells the push snapshot (IOS-PLAN §6.9, 0.1.98): a change of the opening's name, and the vault's own messages
/// that end an opening, heard before anything else is done with them.
@Suite struct PushSnapshotHookTests {
    final class Count: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        var value: Int { lock.withLock { n } }
        func bump() { lock.withLock { n += 1 } }
    }

    private func device() async throws -> VaultDevice {
        let relay = FakeRelay()
        let cfg = DeviceConfig(
            name: "phone", relayURL: relay.baseURL, transport: HTTPTransport(session: relay.server.session, sleep: { _ in }),
            store: InMemoryDeviceStateStore(), enrolledAttestation: .skipForTests, requestTimeout: 5
        )
        return try await VaultDevice.create(cfg, secrets: try DeviceSecrets.generate())
    }

    private let id = "00112233445566778899aabbccddeeff"

    /// A learned name, the same name again, and a forgotten one: told only when the name changed.
    @Test func theOpeningsNameChangingIsTold() async throws {
        let d = try await device()
        let told = Count()
        d.setPushSnapshotObserver { told.bump() }
        d.noteUnlockID(id, since: d.openingMark())
        #expect(told.value == 1 && d.unlockID == id)
        d.noteUnlockID(id, since: d.openingMark())
        #expect(told.value == 1, "the same name is not a change")
        d.forgetUnlockID(ifEqual: "ffeeddccbbaa99887766554433221100")
        #expect(told.value == 1, "another opening's name changes nothing")
        d.forgetUnlockID(ifEqual: id)
        #expect(told.value == 2 && d.unlockID == nil)
    }

    /// The observer runs with the device's state lock held by the caller (an opening is applied inside it): it must not wait on it.
    @Test func theObserverIsToldWhileTheStateLockIsHeld() async throws {
        let d = try await device()
        let told = Count()
        d.setPushSnapshotObserver { told.bump() }
        d.mem.withLock { d.opened(id) }
        #expect(told.value == 1)
    }

    @Test func onlyTheMessagesThatEndAnOpeningInvalidate() async throws {
        let d = try await device()
        let told = Count()
        d.setInvalidationObserver { told.bump(); return true }
        for type in ["vault.held", "vault.locking"] { try d.vaultInvalidates(type) }
        #expect(told.value == 2)
        for type in ["vault.status", "message.new", "vault.unlocked", ""] { try d.vaultInvalidates(type) }
        #expect(told.value == 2)
        d.setInvalidationObserver(nil)
        try d.vaultInvalidates("vault.held")
        #expect(told.value == 2)
    }
}
