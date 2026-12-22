import Foundation
import Testing
@testable import VettIDData
import VettIDDataTesting
import VettIDVault

/// The vault manager's part of Apple push (VAULT-MESSAGING §14.1), against ``FakeVaultService``: it tells the registrar when the
/// vault opens and what the vault asks, gives it the calls over the session, and stops it at a wipe. Each test fails when its
/// wiring is removed.
@MainActor
@Suite(.serialized) struct PushVaultManagerTests {
    let service: FakeVaultService
    let phone: TestVaultPhone
    let token = String(repeating: "ab", count: 32)

    init() throws {
        service = try FakeVaultService()
        service.stampsOnVaultClock = true
        phone = try TestVaultPhone(service: service, requestTimeout: TestVaultPhone.shortRequestTimeout)
    }

    var m: VaultManager { phone.manager }

    /// A registrar over the manager's own calls, allowed and with a token, set before the vault opens.
    func registrar() -> PushRegistrar {
        let push = PushRegistrar(vault: m.pushVaultOps(), appID: "com.vettid.test", environment: "sandbox", requestToken: {})
        m.push = push
        push.setAllowed(true)
        push.tokenReceived(token)
        return push
    }

    func open() async throws {
        _ = try await m.redeemSetupCode(.secret(service.secret))
        try await m.enroll(pin: "402817") { _ in }
        try await m.createCredential(password: "correct horse battery", backup: true, pin: "402817") { _ in }
        try await m.finishSetup()
        #expect(m.phase == .unlocked)
    }

    @Test func theOpeningOfTheVaultRegistersOverTheSession() async throws {
        defer { phone.close() }
        let push = registrar()
        try await open()
        #expect(await eventually { service.pushRequests.contains("push.register") })
        #expect(await eventually { push.state == .active })
    }

    @Test func aTokenNeededEventRegistersAgain() async throws {
        defer { phone.close() }
        let push = registrar()
        try await open()
        #expect(await eventually { push.state == .active })
        let before = service.pushRequests.count(where: { $0 == "push.register" })
        service.sendEvent("push.token-needed", #"{"reason":"blob_invalid"}"#)
        #expect(await eventually { service.pushRequests.count(where: { $0 == "push.register" }) > before })
    }

    @Test func aChallengeIsConfirmedOverTheSession() async throws {
        defer { phone.close() }
        service.pushPending = true
        let push = registrar()
        try await open()
        #expect(await eventually { push.state == .verifying })
        #expect(await push.challenge("code-1"))
        #expect(service.pushRequests.contains("push.confirm"))
        #expect(push.state == .active)
    }

    @Test func aWipeStopsTheRegistrar() async throws {
        defer { phone.close() }
        service.pushPending = true
        let push = registrar()
        try await open()
        #expect(await eventually { push.state == .verifying })
        await m.wipeThisPhone()
        #expect(push.state == .idle)
        #expect(await push.challenge("late") == false)
        #expect(!service.pushRequests.contains("push.unregister"), "a wipe sends no push.unregister")
    }
}
