import Foundation
import Testing
@testable import VettIDData
import VettIDDataTesting
import VettIDVault

/// The registrar with the vault locked, a wipe, and a forced renewal (see ``PushRegistrarTests``).
extension PushRegistrarTests {
    @Test func aLockedVaultIsSentNoConfirmAndTheCodeWaitsForTheNextOpen() async {
        let r = rig()
        r.vault.registerAnswers = [.registered(FakePushVault.state(.pending))]
        r.vault.confirmAnswers = [.gatewayError(retryAfter: 7)]
        await registered(r)
        await r.registrar.challenge("code")
        #expect(r.vault.confirms == ["code"])
        // The vault locks; the retry of the confirm finds it so, and sends nothing.
        r.vault.open = false
        #expect(await eventually { r.sleeper.pending.contains(7) })
        r.sleeper.fire(7)
        await r.registrar.drain()
        #expect(r.vault.confirms.count == 1)
        #expect(r.registrar.state == .verifying, "no state changed")
        // The next open confirms the same code.
        r.vault.open = true
        r.registrar.vaultOpened()
        await r.registrar.drain()
        #expect(r.vault.confirms == ["code", "code"])
        #expect(r.registrar.state == .active)
    }

    @Test func anOpenJobWithTheVaultLockedSendsNoConfirmEither() async {
        let r = rig()
        r.vault.registerAnswers = [.registered(FakePushVault.state(.pending))]
        await registered(r)
        r.vault.open = false
        await r.registrar.challenge("code")
        r.registrar.vaultOpened() // the vault closed again before the job ran
        await r.registrar.drain()
        #expect(r.vault.confirms.isEmpty)
        #expect(r.registrar.state == .verifying)
    }

    @Test func aJobQueuedBeforeAWipeDoesNothingAfterIt() async {
        let r = rig()
        r.vault.holdRegister = true
        r.registrar.setAllowed(true)
        r.registrar.tokenReceived(Self.tokenA)
        #expect(await eventually { r.vault.isHolding })
        r.registrar.tokenNeeded(.blobInvalid) // queued behind the register
        r.registrar.vaultOpened()
        r.registrar.reset()
        let asks = r.asks.count
        r.vault.release(.noAnswer)
        await r.registrar.drain()
        #expect(r.registrar.state == .idle)
        #expect(r.vault.registers.count == 1, "nothing was sent after the wipe")
        #expect(r.asks.count == asks, "no job queued before the wipe asked the OS for a token")
        #expect(r.sleeper.pending.isEmpty, "no retry or window survives")
        #expect(r.sleeper.requested.isEmpty)
    }

    @Test func aConfirmAnsweredAfterAWipeChangesNothing() async {
        let r = rig()
        r.vault.registerAnswers = [.registered(FakePushVault.state(.pending))]
        await registered(r)
        r.vault.holdConfirm = true
        let taken = Task { await r.registrar.challenge("code") }
        #expect(await eventually { r.vault.isHoldingConfirm })
        r.registrar.reset()
        r.vault.releaseConfirm(.challengeFailed)
        _ = await taken.value
        await r.registrar.drain()
        #expect(r.registrar.state == .idle, "no retry is armed by the late answer")
        #expect(r.sleeper.pending.isEmpty)
    }

    @Test func aForcedRenewalWithoutAnAnswerIsRetriedForced() async {
        let r = rig()
        await registered(r)
        r.vault.registerAnswers = [.noAnswer]
        r.registrar.vaultOpened()
        await r.registrar.drain()
        #expect(await eventually { r.sleeper.pending == [60] })
        r.sleeper.fire(60)
        #expect(await eventually { r.vault.registers.count == 3 }, "the retry sends though the token is the registered one")
    }

    @Test func aDroppedCodeIsToldToTheCaller() async {
        let r = rig()
        #expect(await r.registrar.challenge("none-expected") == false)
        #expect(await r.registrar.challenge("a b") == false)
    }
}
