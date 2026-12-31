import Foundation
import Testing
@testable import VettIDData
import VettIDDataTesting
import VettIDVault

/// The manager's copy of the device's notice about the vault's keys (VAULT-MESSAGING §3.4.1 rule C): read when the session is
/// observed and again at each tick of the device.
@MainActor
@Suite(.serialized) struct VaultManagerKeysNoticeTests {
    let service: FakeVaultService
    let phone: TestVaultPhone
    let pin = "402817"
    let password = "correct horse battery"

    init() throws {
        service = try FakeVaultService()
        service.stampsOnVaultClock = true
        phone = try TestVaultPhone(service: service, requestTimeout: TestVaultPhone.shortRequestTimeout)
    }

    var m: VaultManager { phone.manager }

    func setUp() async throws {
        _ = try await m.redeemSetupCode(.secret(service.secret))
        try await m.enroll(pin: pin) { _ in }
        try await m.createCredential(password: password, backup: true, pin: pin) { _ in }
        try await m.finishSetup()
        #expect(m.phase == .unlocked)
    }

    private func waitFor(_ want: VaultKeysNotice?) async throws {
        for _ in 0..<100 where m.vaultKeysNotice != want { try await Task.sleep(nanoseconds: 20_000_000) }
        #expect(m.vaultKeysNotice == want)
    }

    /// A `credential.rotate` asked from this phone that succeeds ends the conflict warning (chosen; not in the spec); one that
    /// fails (a wrong password) does not.
    @Test func aSuccessfulRotateFromThisPhoneClearsTheConflictAndAFailedOneDoesNot() async throws {
        defer { phone.close() }
        try await setUp()
        let device = try #require(m.session?.device)
        device.recordKeyConflictForTesting()
        try await waitFor(.conflict)
        await #expect(throws: (any Error).self) { try await m.rotate(password: "wrong") }
        #expect(m.vaultKeysNotice == .conflict)
        try await m.rotate(password: password)
        try await waitFor(nil)
    }

    @Test func theNoticeIsReadAgainWhenTheDeviceTicks() async throws {
        defer { phone.close() }
        try await setUp()
        #expect(m.vaultKeysNotice == nil)
        let device = try #require(m.session?.device)
        device.recordKeyConflictForTesting()
        for _ in 0..<100 where m.vaultKeysNotice == nil { try await Task.sleep(nanoseconds: 20_000_000) }
        #expect(m.vaultKeysNotice == .conflict)
    }
}
