import Foundation
import Testing
@testable import VettIDData
import VettIDDataTesting
import VettIDVault

/// What a screen can read of the registration (``PushRegistrationStatus``), and what a wipe leaves (see ``PushRegistrarTests``).
extension PushRegistrarTests {
    @Test func theStatusFollowsThePermissionAndTheToken() async {
        let r = rig()
        #expect(r.registrar.status == .notAllowed)
        r.registrar.setAllowed(true)
        #expect(r.registrar.status == .noToken)
        r.registrar.tokenReceived(Self.tokenA)
        await r.registrar.drain()
        #expect(r.registrar.status == .active)
        r.registrar.setAllowed(false)
        #expect(r.registrar.status == .notAllowed)
        r.registrar.setAllowed(true)
        await r.registrar.drain()
        #expect(r.registrar.status == .active)
    }

    @Test func theStatusIsWaitingBeforeTheVaultOpensAndRegisteringWhileTheAnswerIsAwaited() async {
        let r = rig(open: false)
        r.registrar.setAllowed(true)
        r.registrar.tokenReceived(Self.tokenA)
        await r.registrar.drain()
        #expect(r.registrar.status == .waiting)
        r.vault.open = true
        r.vault.holdRegister = true
        r.registrar.vaultOpened()
        #expect(await eventually { r.vault.isHolding })
        #expect(r.registrar.status == .registering)
        r.vault.release(.registered(FakePushVault.state(.active)))
        await r.registrar.drain()
        #expect(r.registrar.status == .active)
    }

    @Test func theStatusIsPendingUntilTheCodeIsConfirmed() async {
        let r = rig()
        r.vault.registerAnswers = [.registered(FakePushVault.state(.pending))]
        await registered(r)
        #expect(r.registrar.status == .pending)
        await r.registrar.challenge("code")
        #expect(r.registrar.status == .active)
    }

    @Test func theStatusIsRetryingWithTheNextTime() async {
        let r = rig()
        r.vault.registerAnswers = [.gatewayError(retryAfter: 90)]
        await registered(r)
        #expect(r.registrar.status == .retrying(at: r.clock.now.addingTimeInterval(90)))
        r.vault.registerAnswers = [.noAnswer]
        r.registrar.tokenReceived(Self.tokenB)
        await r.registrar.drain()
        #expect(r.registrar.status == .retrying(at: r.clock.now.addingTimeInterval(120)))
    }

    @Test func theStatusIsRefusedWithTheCodeOnly() async {
        let r = rig()
        r.vault.registerAnswers = [.refused("credential_required")]
        await registered(r)
        #expect(r.registrar.status == .refused(code: "credential_required"))
        #expect(!"\(r.registrar.status)".contains(Self.tokenA))
        r.registrar.vaultOpened()
        await r.registrar.drain()
        #expect(r.registrar.status == .active, "the next open tries again")
    }

    @Test func theStatusIsUnavailable() async {
        let r = rig()
        r.vault.registerAnswers = [.unavailable]
        await registered(r)
        #expect(r.registrar.status == .unavailable)
    }

    @Test func theStatusIsLimitedUntilTheEndOfThePause() async {
        let r = rig()
        r.vault.registerAnswers = [.limit]
        await registered(r)
        #expect(r.registrar.status == .limited(until: r.clock.now.addingTimeInterval(24 * 3600)))
    }

    @Test func aWipeDropsTheTokenAndTheOSIsToldOnce() async {
        let r = rig()
        r.vault.registerAnswers = [.registered(FakePushVault.state(.pending))]
        await registered(r)
        await r.registrar.challenge("code")
        r.vault.registerAnswers = [.registered(FakePushVault.state(.pending))]
        r.registrar.tokenReceived(Self.tokenB)
        await r.registrar.drain()
        r.registrar.reset()
        #expect(r.asks.drops == 1)
        #expect(r.registrar.state == .idle)
        #expect(r.registrar.status == .noToken)
        // A later open has no token to send: the OS is asked for a fresh one, and nothing goes to the vault.
        let registers = r.vault.registers.count
        let asks = r.asks.count
        r.registrar.vaultOpened()
        await r.registrar.drain()
        #expect(r.vault.registers.count == registers)
        #expect(r.asks.count == asks + 1)
        // The fresh token is registered.
        r.registrar.tokenReceived(Self.tokenA)
        await r.registrar.drain()
        #expect(r.vault.registers.count == registers + 1)
        #expect(r.vault.registers.last?.first == Self.tokenA)
        #expect(r.registrar.status == .active)
    }

    @Test func aWipeDropsTheNewestCodeAndNoUnregisterIsSent() async {
        let r = rig(open: false)
        r.vault.registerAnswers = [.registered(FakePushVault.state(.pending))]
        r.registrar.setAllowed(true)
        r.registrar.tokenReceived(Self.tokenA)
        r.vault.open = true
        r.registrar.vaultOpened()
        await r.registrar.drain()
        r.vault.open = false
        await r.registrar.challenge("code")
        r.registrar.reset()
        r.vault.open = true
        r.registrar.tokenReceived(Self.tokenB)
        r.registrar.vaultOpened()
        await r.registrar.drain()
        #expect(r.vault.confirms.isEmpty, "the old code is gone")
    }
}
