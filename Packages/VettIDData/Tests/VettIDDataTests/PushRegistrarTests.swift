import Foundation
import Testing
@testable import VettIDData
import VettIDDataTesting
import VettIDVault

/// A sleep that ends when the test says so (or when it is cancelled), and remembers how long each was asked for.
final class ManualSleeper: @unchecked Sendable {
    private let lock = NSLock()
    private struct Waiter {
        let id: UUID
        let seconds: TimeInterval
        let cont: CheckedContinuation<Void, Error>
    }

    private var waiting: [Waiter] = []
    private var asked: [TimeInterval] = []

    /// How long each sleep that was started asked for, in order.
    var requested: [TimeInterval] { lock.withLock { asked } }
    /// The sleeps not ended yet.
    var pending: [TimeInterval] { lock.withLock { waiting.map(\.seconds) } }

    func sleep(_ seconds: TimeInterval) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                lock.withLock {
                    if Task.isCancelled {
                        c.resume(throwing: CancellationError())
                    } else {
                        waiting.append(Waiter(id: id, seconds: seconds, cont: c))
                        asked.append(seconds)
                    }
                }
            }
        } onCancel: {
            let c = lock.withLock { () -> CheckedContinuation<Void, Error>? in
                guard let i = waiting.firstIndex(where: { $0.id == id }) else { return nil }
                return waiting.remove(at: i).cont
            }
            c?.resume(throwing: CancellationError())
        }
    }

    /// Ends the oldest sleep that asked for [seconds].
    func fire(_ seconds: TimeInterval) {
        let c = lock.withLock { () -> CheckedContinuation<Void, Error>? in
            guard let i = waiting.firstIndex(where: { $0.seconds == seconds }) else { return nil }
            return waiting.remove(at: i).cont
        }
        c?.resume()
    }
}

/// The vault's side of the registrar: scripted answers, and what it was asked.
@MainActor
final class FakePushVault {
    var open = true
    var registerAnswers: [PushRegisterOutcome] = []
    var confirmAnswers: [PushConfirmOutcome] = []
    /// While true, the next `push.register` waits for ``release(_:)`` after it was recorded.
    var holdRegister = false
    private var held: CheckedContinuation<PushRegisterOutcome, Never>?
    private(set) var registers: [[String]] = []
    private(set) var confirms: [String] = []
    /// While true, the next `push.confirm` waits for ``releaseConfirm(_:)`` after it was recorded.
    var holdConfirm = false
    private var heldConfirm: CheckedContinuation<PushConfirmOutcome, Never>?
    var isHoldingConfirm: Bool { heldConfirm != nil }

    func releaseConfirm(_ outcome: PushConfirmOutcome) {
        heldConfirm?.resume(returning: outcome)
        heldConfirm = nil
    }

    static func state(_ s: PushRegistrationState, result: String? = nil) -> PushState {
        PushState(
            platform: "apns", environment: "sandbox", appId: "com.vettid.app.staging", state: s, registeredAt: "2026-12-22T10:00:00Z",
            lastResult: result
        )
    }

    var isHolding: Bool { held != nil }

    /// Answers the `push.register` that waits.
    func release(_ outcome: PushRegisterOutcome) {
        held?.resume(returning: outcome)
        held = nil
    }

    var ops: PushVaultOps {
        PushVaultOps(
            isOpen: { self.open },
            register: { token, app, env in
                self.registers.append([token, app, env])
                if self.holdRegister {
                    self.holdRegister = false
                    return await withCheckedContinuation { self.held = $0 }
                }
                return self.registerAnswers.isEmpty ? .registered(Self.state(.active)) : self.registerAnswers.removeFirst()
            },
            confirm: { code in
                self.confirms.append(code)
                if self.holdConfirm {
                    self.holdConfirm = false
                    return await withCheckedContinuation { self.heldConfirm = $0 }
                }
                return self.confirmAnswers.isEmpty ? .confirmed(Self.state(.active)) : self.confirmAnswers.removeFirst()
            }
        )
    }
}

/// The monotonic and the wall clock of a test.
final class PushTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var up: TimeInterval = 1000
    private var wall = Date(timeIntervalSince1970: 1_800_000_000)
    var uptime: TimeInterval { lock.withLock { up } }
    var now: Date { lock.withLock { wall } }
    func advance(_ s: TimeInterval) { lock.withLock { up += s; wall = wall.addingTimeInterval(s) } }
}

@MainActor
@Suite struct PushRegistrarTests {
    static let tokenA = String(repeating: "ab", count: 32)
    static let tokenB = String(repeating: "cd", count: 32)

    struct Rig {
        let registrar: PushRegistrar
        let vault: FakePushVault
        let sleeper: ManualSleeper
        let clock: PushTestClock
        let asks: Asks
    }

    @MainActor final class Asks { var count = 0; var drops = 0 }

    func rig(open: Bool = true) -> Rig {
        let vault = FakePushVault()
        vault.open = open
        let sleeper = ManualSleeper()
        let clock = PushTestClock()
        let asks = Asks()
        let registrar = PushRegistrar(
            vault: vault.ops, appID: "com.vettid.app.staging", environment: "sandbox", requestToken: { asks.count += 1 },
            dropToken: { asks.drops += 1 },
            now: { clock.now }, monotonic: { clock.uptime }, sleep: { try await sleeper.sleep($0) }
        )
        return Rig(registrar: registrar, vault: vault, sleeper: sleeper, clock: clock, asks: asks)
    }

    /// Allowed, a token known and registered once.
    func registered(_ r: Rig) async {
        r.registrar.setAllowed(true)
        r.registrar.tokenReceived(Self.tokenA)
        await r.registrar.drain()
    }

    @Test func registersAtEveryOpenAndOnATokenThatDiffers() async {
        let r = rig()
        r.registrar.setAllowed(true)
        #expect(r.asks.count == 1, "the OS is asked for a token")
        r.registrar.tokenReceived(Self.tokenA)
        await r.registrar.drain()
        #expect(r.vault.registers == [[Self.tokenA, "com.vettid.app.staging", "sandbox"]])
        #expect(r.registrar.state == .active)
        // The OS gives the same token at every launch: nothing is sent again for it; the open sends it once more.
        r.registrar.tokenReceived(Self.tokenA)
        await r.registrar.drain()
        #expect(r.vault.registers.count == 1)
        r.registrar.vaultOpened()
        await r.registrar.drain()
        #expect(r.vault.registers.count == 2)
        // A different token is registered at once.
        r.registrar.tokenReceived(Self.tokenB)
        await r.registrar.drain()
        #expect(r.vault.registers.last == [Self.tokenB, "com.vettid.app.staging", "sandbox"])
        #expect(r.vault.registers.count == 3)
    }

    @Test func nothingIsSentWithoutPermissionOrWhileTheVaultIsNotOpen() async {
        let r = rig(open: false)
        r.registrar.tokenReceived(Self.tokenA)
        r.registrar.vaultOpened()
        await r.registrar.drain()
        #expect(r.vault.registers.isEmpty, "not allowed")
        r.registrar.setAllowed(true)
        await r.registrar.drain()
        #expect(r.vault.registers.isEmpty, "the vault is not open")
        r.vault.open = true
        r.registrar.vaultOpened()
        await r.registrar.drain()
        #expect(r.vault.registers.count == 1)
    }

    @Test func anOpenWithoutATokenAsksTheOSForOne() async {
        let r = rig()
        r.registrar.setAllowed(true)
        r.registrar.vaultOpened()
        await r.registrar.drain()
        #expect(r.asks.count == 2)
        #expect(r.vault.registers.isEmpty)
    }

    @Test func aDeadTokenIsReplacedAndABlobIsRenewedWithTheSameToken() async {
        for reason in [PushTokenReason.tokenGone, .tokenInvalid] {
            let r = rig()
            await registered(r)
            let asked = r.asks.count
            r.registrar.tokenNeeded(reason)
            await r.registrar.drain()
            #expect(r.asks.count == asked + 1, "\(reason): a fresh token is asked for")
            #expect(r.vault.registers.count == 1, "\(reason): nothing is registered before it arrives")
            // The OS may give the same string back: it is registered all the same, the vault holds nothing.
            r.registrar.tokenReceived(Self.tokenA)
            await r.registrar.drain()
            #expect(r.vault.registers.count == 2, "\(reason)")
        }
        let r = rig()
        await registered(r)
        let asked = r.asks.count
        r.registrar.tokenNeeded(.blobInvalid)
        await r.registrar.drain()
        #expect(r.asks.count == asked)
        #expect(r.vault.registers.count == 2)
        #expect(r.vault.registers[1][0] == Self.tokenA)
    }

    @Test func aChallengeConfirmsAPendingRegistration() async {
        let r = rig()
        r.vault.registerAnswers = [.registered(FakePushVault.state(.pending))]
        await registered(r)
        #expect(r.registrar.state == .verifying)
        await r.registrar.challenge("Abc_-123")
        #expect(r.vault.confirms == ["Abc_-123"])
        #expect(r.registrar.state == .active)
        // Registered: the same token is not sent again, and a code that comes now is dropped.
        r.registrar.tokenReceived(Self.tokenA)
        await r.registrar.challenge("late")
        #expect(r.vault.registers.count == 1)
        #expect(r.vault.confirms.count == 1)
    }

    @Test func aCodeThatIsNotExpectedOrNotAValidCodeIsDropped() async {
        let r = rig()
        await r.registrar.challenge("nothing-pending")
        await registered(r)
        await r.registrar.challenge("too-late")
        #expect(r.vault.confirms.isEmpty)
        let p = rig()
        p.vault.registerAnswers = [.registered(FakePushVault.state(.pending))]
        await registered(p)
        for bad in ["", "a b", "a+b", String(repeating: "x", count: 65)] { await p.registrar.challenge(bad) }
        #expect(p.vault.confirms.isEmpty)
        #expect(p.registrar.state == .verifying, "still waiting for a real one")
    }

    @Test func onlyTheNewestCodeIsKeptUntilTheVaultOpens() async {
        let r = rig()
        r.vault.registerAnswers = [.registered(FakePushVault.state(.pending))]
        await registered(r)
        r.vault.open = false
        await r.registrar.challenge("one")
        await r.registrar.challenge("two")
        #expect(r.vault.confirms.isEmpty, "the vault is not open")
        r.vault.open = true
        r.registrar.vaultOpened()
        await r.registrar.drain()
        #expect(r.vault.confirms == ["two"])
        #expect(r.registrar.state == .active)
        #expect(r.vault.registers.count == 1, "no second registration while one is pending")
    }

    @Test func aCodeAfterTheTenMinuteWindowIsDroppedAndTheWindowRegistersAgain() async {
        let r = rig()
        r.vault.registerAnswers = [.registered(FakePushVault.state(.pending))]
        await registered(r)
        #expect(await eventually { r.sleeper.pending == [600] })
        r.clock.advance(601)
        await r.registrar.challenge("late")
        #expect(r.vault.confirms.isEmpty)
        // The window's end: registered again with the registration's backoff.
        r.sleeper.fire(600)
        #expect(await eventually { r.registrar.state == .retrying })
        #expect(await eventually { r.sleeper.pending == [60] })
        r.sleeper.fire(60)
        #expect(await eventually { r.vault.registers.count == 2 })
        #expect(await eventually { r.registrar.state == .active })
    }

    @Test func aRotatedTokenWhilePendingIsRegisteredAtOnce() async {
        let r = rig()
        r.vault.registerAnswers = [.registered(FakePushVault.state(.pending))]
        await registered(r)
        r.registrar.tokenReceived(Self.tokenB)
        await r.registrar.drain()
        #expect(r.vault.registers.map { $0[0] } == [Self.tokenA, Self.tokenB])
    }

    @Test func aBlobAskedForWhilePendingLeavesTheRegistrationAlone() async {
        let r = rig()
        r.vault.registerAnswers = [.registered(FakePushVault.state(.pending))]
        await registered(r)
        r.registrar.tokenNeeded(.blobInvalid)
        await r.registrar.drain()
        #expect(r.vault.registers.count == 1)
        #expect(r.registrar.state == .verifying)
        await r.registrar.challenge("code")
        #expect(r.vault.confirms == ["code"])
    }

    @Test func aFailedChallengeOrNoPendingRegistrationRegistersAgain() async {
        for answer in [PushConfirmOutcome.challengeFailed, .noPending] {
            let r = rig()
            r.vault.registerAnswers = [.registered(FakePushVault.state(.pending))]
            r.vault.confirmAnswers = [answer]
            await registered(r)
            await r.registrar.challenge("code")
            #expect(r.registrar.state == .retrying)
            #expect(await eventually { r.sleeper.pending.contains(60) })
            r.sleeper.fire(60)
            #expect(await eventually { r.vault.registers.count == 2 })
        }
    }

    @Test func aGatewayErrorOnConfirmSendsTheSameCodeAgainInsideTheWindow() async {
        let r = rig()
        r.vault.registerAnswers = [.registered(FakePushVault.state(.pending))]
        r.vault.confirmAnswers = [.gatewayError(retryAfter: 7), .noAnswer]
        await registered(r)
        await r.registrar.challenge("code")
        #expect(r.vault.confirms == ["code"])
        #expect(await eventually { r.sleeper.pending.contains(7) })
        r.sleeper.fire(7)
        #expect(await eventually { r.vault.confirms.count == 2 })
        // No answer: the schedule's second wait (the first was the vault's own).
        #expect(await eventually { r.sleeper.pending.contains(120) })
        r.sleeper.fire(120)
        #expect(await eventually { r.vault.confirms == ["code", "code", "code"] })
        #expect(await eventually { r.registrar.state == .active })
        #expect(r.vault.registers.count == 1)
    }

    @Test func aGatewayErrorRetriesWithTheBackoffOrTheVaultsRetryAfter() async {
        let r = rig()
        r.vault.registerAnswers = [
            .gatewayError(retryAfter: nil), .gatewayError(retryAfter: nil), .gatewayError(retryAfter: 30), .gatewayError(retryAfter: 3600),
        ]
        await registered(r)
        #expect(r.registrar.state == .retrying)
        #expect(await eventually { r.sleeper.pending == [60] })
        r.sleeper.fire(60)
        #expect(await eventually { r.sleeper.pending == [120] })
        r.sleeper.fire(120)
        #expect(await eventually { r.sleeper.pending == [30] })
        r.sleeper.fire(30)
        #expect(await eventually { r.sleeper.pending == [3600] })
        r.sleeper.fire(3600)
        #expect(await eventually { r.registrar.state == .active })
        #expect(r.vault.registers.count == 5)
        #expect(r.sleeper.pending.isEmpty)
    }

    @Test func theBackoffDoublesToAnHour() {
        var b = PushRetryBackoff()
        #expect((0..<9).map { _ in b.next() } == [60, 120, 240, 480, 960, 1920, 3600, 3600, 3600])
        b.reset()
        #expect(b.next() == 60)
        #expect(b.next(retryAfter: 0) == 1, "at least a second")
        #expect(b.next(retryAfter: 100_000) == 3600, "at most an hour")
    }

    @Test func aNoAnswerIsRetriedAndAFailedCallChangesNothingRegistered() async {
        let r = rig()
        r.vault.registerAnswers = [.noAnswer]
        await registered(r)
        #expect(r.registrar.state == .retrying)
        #expect(await eventually { r.sleeper.pending == [60] })
        r.sleeper.fire(60)
        #expect(await eventually { r.registrar.state == .active })
        // Registered, then an open whose call gets no answer: still active, tried again later.
        r.vault.registerAnswers = [.noAnswer]
        r.registrar.vaultOpened()
        await r.registrar.drain()
        #expect(r.registrar.state == .active)
        #expect(await eventually { r.sleeper.pending.count == 1 })
    }

    @Test func limitStopsEveryRegistrationFor24Hours() async {
        let r = rig()
        r.vault.registerAnswers = [.limit]
        await registered(r)
        #expect(r.registrar.state == .limited)
        #expect(await eventually { r.sleeper.pending == [86_400] })
        r.registrar.vaultOpened()
        r.registrar.tokenReceived(Self.tokenB)
        r.registrar.tokenNeeded(.blobInvalid)
        await r.registrar.drain()
        #expect(r.vault.registers.count == 1, "nothing is sent during the pause")
        #expect(await eventually { r.sleeper.pending == [86_400] }, "one pause is waited for")
        r.clock.advance(86_401)
        r.sleeper.fire(86_400)
        #expect(await eventually { r.vault.registers.count == 2 })
        #expect(await eventually { r.registrar.state == .active })
    }

    @Test func otherRefusalsWaitForTheNextOpen() async {
        for answer in [PushRegisterOutcome.unavailable, .refused("bad_request"), .refused("forbidden"), .refused("credential_required")] {
            let r = rig()
            r.vault.registerAnswers = [answer]
            await registered(r)
            #expect(r.registrar.state == (answer == .unavailable ? .unavailable : .refused))
            #expect(r.sleeper.pending.isEmpty, "no timer")
            r.registrar.vaultOpened()
            await r.registrar.drain()
            #expect(r.vault.registers.count == 2, "the next open tries again")
            #expect(r.registrar.state == .active)
        }
    }

    @Test func aWipeForgetsEverything() async {
        let r = rig()
        r.vault.registerAnswers = [.registered(FakePushVault.state(.pending))]
        await registered(r)
        r.registrar.reset()
        #expect(r.registrar.state == .idle)
        await r.registrar.challenge("code")
        #expect(r.vault.confirms.isEmpty)
        #expect(await eventually { r.sleeper.pending.isEmpty })
    }

    @Test func aRenewalThatNeverGetsItsChallengeRegistersAgain() async {
        // The token is active; the next open's registration answers pending (a 30-day renewal) and no challenge comes.
        let r = rig()
        await registered(r)
        r.vault.registerAnswers = [.registered(FakePushVault.state(.pending))]
        r.registrar.vaultOpened()
        await r.registrar.drain()
        #expect(r.registrar.state == .verifying)
        #expect(await eventually { r.sleeper.pending == [600] })
        r.sleeper.fire(600)
        #expect(await eventually { r.sleeper.pending == [60] })
        #expect(r.registrar.state == .retrying)
        r.sleeper.fire(60)
        #expect(await eventually { r.vault.registers.count == 3 })
        #expect(await eventually { r.registrar.state == .active })
    }

    @Test func aChallengeSentBeforeTheRegisterAnswersIsConfirmed() async {
        let r = rig()
        r.vault.holdRegister = true
        r.registrar.setAllowed(true)
        r.registrar.tokenReceived(Self.tokenA)
        #expect(await eventually { r.vault.isHolding })
        // The gateway pushes the code before the vault answers (PUSH-GATEWAY §5.1).
        let arrived = Task { await r.registrar.challenge("c") }
        r.vault.release(.registered(FakePushVault.state(.pending)))
        await arrived.value
        await r.registrar.drain()
        #expect(r.vault.confirms == ["c"])
        #expect(r.registrar.state == .active)
    }

    @Test func aCodeDuringARegisterThatGetsNoAnswerIsDroppedForGood() async {
        let r = rig()
        r.vault.holdRegister = true
        r.registrar.setAllowed(true)
        r.registrar.tokenReceived(Self.tokenA)
        #expect(await eventually { r.vault.isHolding })
        let arrived = Task { await r.registrar.challenge("c") }
        r.vault.release(.noAnswer)
        await arrived.value
        await r.registrar.drain()
        #expect(r.vault.confirms.isEmpty)
        // The retry's pending answer does not revive it.
        #expect(await eventually { r.sleeper.pending == [60] })
        r.vault.registerAnswers = [.registered(FakePushVault.state(.pending))]
        r.sleeper.fire(60)
        #expect(await eventually { r.registrar.state == .verifying })
        await r.registrar.drain()
        #expect(r.vault.confirms.isEmpty)
    }

    @Test func anEndedWindowsTimerDoesNotEndTheNextWindow() async {
        // Pending; the app comes back after the window ran out (its timer not fired yet) and the open registers again.
        let r = rig()
        r.vault.registerAnswers = [.registered(FakePushVault.state(.pending))]
        r.registrar.setAllowed(true)
        r.registrar.tokenReceived(Self.tokenA)
        await r.registrar.drain()
        #expect(await eventually { r.sleeper.pending == [600] })
        r.clock.advance(601)
        r.vault.holdRegister = true
        r.registrar.vaultOpened()
        #expect(await eventually { r.vault.isHolding })
        // The old window's timer fires while that register is out, and queues its end behind it.
        r.sleeper.fire(600)
        for _ in 0..<20 { await Task.yield() }
        r.vault.release(.registered(FakePushVault.state(.pending)))
        await r.registrar.drain()
        #expect(r.vault.registers.count == 2)
        #expect(r.registrar.state == .verifying, "the new window is kept")
        #expect(await eventually { r.sleeper.pending == [600] }, "no retry is scheduled")
    }

    @Test func anAnswerAfterAWipeChangesNothing() async {
        let r = rig()
        r.vault.holdRegister = true
        r.registrar.setAllowed(true)
        r.registrar.tokenReceived(Self.tokenA)
        #expect(await eventually { r.vault.isHolding })
        r.registrar.reset()
        r.vault.release(.gatewayError(retryAfter: nil))
        await r.registrar.drain()
        #expect(r.registrar.state == .idle)
        #expect(r.sleeper.requested.isEmpty, "no retry is scheduled")
        // A pending answer that comes late starts no window either.
        let p = rig()
        p.vault.holdRegister = true
        p.registrar.setAllowed(true)
        p.registrar.tokenReceived(Self.tokenA)
        #expect(await eventually { p.vault.isHolding })
        p.registrar.reset()
        p.vault.release(.registered(FakePushVault.state(.pending)))
        await p.registrar.drain()
        #expect(p.registrar.state == .idle)
        #expect(p.sleeper.requested.isEmpty)
    }
}
