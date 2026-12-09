#if os(iOS)
import Foundation
import Observation
import SwiftUI
import Testing
import UIKit
import VettIDData
import VettIDOnboarding
@testable import VettIDOnboardingUI
import VettIDUI

/// The typed PIN and password are dropped by the screens themselves (IOS-PLAN §6.3, §6.5): when the screen goes, when the
/// password step closes, when the way back's keypad opens or closes, when the app leaves the foreground and when the
/// iPhone locks; on the owner check also when the vault locked or is probably locked. Each screen is hosted in a window,
/// its state and scene phase changed from outside as the app would.
/// Serialized, and counting ``SecretActions/forgot`` as "at least": other suites' hosted screens post the iPhone-locking
/// notification too, which every screen hosted at that moment hears.
@MainActor
@Suite(.serialized) struct PinSecretsClearedTests {
    // MARK: The unlock screen

    var due: UnlockState {
        var s = UnlockState(loading: false)
        s.preflight = PreflightInfo(
            routed: ReleaseView(number: 3, pcr0: String(repeating: "aa", count: 48), status: "active", endsAt: nil, notes: ""),
            lastNumber: 3, softwareUpdated: false, rollback: false, offer: nil
        )
        s.checkDue = true
        return s
    }

    @Test func theUnlockForgetsWhenItGoes() async {
        let (live, actions, pin) = (LiveUnlock(due), SecretActions(), typed(6))
        let window = host(LiveUnlockScreen(live: live, actions: actions, pin: pin, steps: PinThenPassword()))
        #expect(pin.count == 6)
        window.rootViewController = nil
        window.isHidden = true
        await settle(window) { pin.count == 0 && actions.forgot > 0 }
        #expect(pin.count == 0, "the digits zeroed")
        #expect(actions.forgot >= 1, "the model's secrets dropped")
    }

    @Test func theUnlocksPasswordGoesWithItsStep() async {
        var typedPassword = due
        typedPassword.password = "pw"
        let (live, actions, pin) = (LiveUnlock(typedPassword), SecretActions(), typed(6))
        let window = host(LiveUnlockScreen(live: live, actions: actions, pin: pin, steps: PinThenPassword(pinDone: true)))
        #expect(actions.passwords.isEmpty)
        pin.clear()
        await settle(window) { !actions.passwords.isEmpty }
        #expect(actions.passwords == [""], "the keypad again: the password typed is dropped")
        window.isHidden = true
    }

    @Test func theWayBacksKeypadOpensAndClosesEmpty() async {
        let (live, actions, pin) = (LiveUnlock(due), SecretActions(), typed(6))
        let window = host(LiveUnlockScreen(live: live, actions: actions, pin: pin, steps: PinThenPassword()))
        live.state.returnAsksPin = true
        await settle(window) { pin.count == 0 }
        #expect(pin.count == 0, "opened: the unlock's digits are not its start")
        pin.append(1)
        pin.append(2)
        live.state.returnAsksPin = false
        await settle(window) { pin.count == 0 }
        #expect(pin.count == 0, "closed: its digits do not stay for the unlock")
        window.isHidden = true
    }

    @Test func theUnlockForgetsInTheBackground() async {
        let (live, actions, pin) = (LiveUnlock(due), SecretActions(), typed(6))
        let window = host(LiveUnlockScreen(live: live, actions: actions, pin: pin, steps: PinThenPassword()))
        live.phase = .background
        await settle(window) { pin.count == 0 && actions.forgot > 0 }
        #expect(pin.count == 0 && actions.forgot >= 1)
        window.isHidden = true
    }

    @Test func theUnlockForgetsWhenTheIPhoneLocks() async {
        let (live, actions, pin) = (LiveUnlock(due), SecretActions(), typed(6))
        let window = host(LiveUnlockScreen(live: live, actions: actions, pin: pin, steps: PinThenPassword()))
        NotificationCenter.default.post(name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
        await settle(window) { pin.count == 0 && actions.forgot > 0 }
        #expect(pin.count == 0 && actions.forgot >= 1)
        window.isHidden = true
    }

    /// Inactive (the app switcher, a system sheet): nothing is dropped yet; only the background and the iPhone locking drop it.
    @Test func theUnlockKeepsItsDigitsWhileInactive() async {
        await expectNothingDroppedWhileInactive { actions, pin in
            let live = LiveUnlock(due)
            return (host(LiveUnlockScreen(live: live, actions: actions, pin: pin, steps: PinThenPassword())), { live.phase = $0 })
        }
    }

    // MARK: The owner check

    @Test func theOwnerCheckKeepsItsDigitsWhileInactive() async {
        await expectNothingDroppedWhileInactive { actions, pin in
            let live = LiveOwnerCheck(OwnerCheckScreenState())
            return (host(LiveOwnerCheckScreen(live: live, actions: actions, pin: pin, steps: PinThenPassword())), { live.phase = $0 })
        }
    }

    @Test func theOwnerCheckForgetsWhenItGoes() async {
        let (live, actions, pin) = (LiveOwnerCheck(OwnerCheckScreenState()), SecretActions(), typed(6))
        let window = host(LiveOwnerCheckScreen(live: live, actions: actions, pin: pin, steps: PinThenPassword()))
        #expect(pin.count == 6)
        window.rootViewController = nil
        window.isHidden = true
        await settle(window) { pin.count == 0 && actions.forgot > 0 }
        #expect(pin.count == 0 && actions.forgot >= 1)
    }

    @Test func theOwnerChecksPasswordGoesWithItsStep() async {
        var typedPassword = OwnerCheckScreenState()
        typedPassword.password = "pw"
        let (live, actions, pin) = (LiveOwnerCheck(typedPassword), SecretActions(), typed(6))
        let window = host(LiveOwnerCheckScreen(live: live, actions: actions, pin: pin, steps: PinThenPassword(pinDone: true)))
        #expect(actions.passwords.isEmpty)
        pin.clear()
        await settle(window) { !actions.passwords.isEmpty }
        #expect(actions.passwords == [""], "the keypad again: the password typed is dropped")
        window.isHidden = true
    }

    @Test func theOwnerCheckForgetsInTheBackgroundAndWhenTheIPhoneLocks() async {
        let (live, actions, pin) = (LiveOwnerCheck(OwnerCheckScreenState()), SecretActions(), typed(6))
        let window = host(LiveOwnerCheckScreen(live: live, actions: actions, pin: pin, steps: PinThenPassword()))
        live.phase = .background
        await settle(window) { pin.count == 0 && actions.forgot > 0 }
        #expect(pin.count == 0 && actions.forgot >= 1, "the background")
        live.phase = .active
        for d in 1...6 { pin.append(d) }
        NotificationCenter.default.post(name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
        await settle(window) { pin.count == 0 && actions.forgot > 1 }
        #expect(pin.count == 0 && actions.forgot >= 2, "the iPhone locking")
        window.isHidden = true
    }

    @Test func theOwnerChecksHiddenKeypadKeepsNoDigits() async {
        let (live, actions, pin) = (LiveOwnerCheck(OwnerCheckScreenState()), SecretActions(), typed(6))
        let window = host(LiveOwnerCheckScreen(live: live, actions: actions, pin: pin, steps: PinThenPassword()))
        live.state.locked = true
        await settle(window) { pin.count == 0 }
        #expect(pin.count == 0, "locked")
        live.state.locked = false
        for d in 1...6 { pin.append(d) }
        live.state.watch = .checking
        await settle(window) { pin.count == 0 }
        #expect(pin.count == 0, "probably locked")
        window.isHidden = true
    }

    // MARK: Helpers

    /// A screen hosted by [make] with six digits typed, its scene phase set to inactive: nothing dropped. Tried again when
    /// another suite's hosted screen posted the iPhone-locking notification meanwhile (which drops them, rightly).
    private func expectNothingDroppedWhileInactive(
        _ make: (SecretActions, PinBuffer) -> (UIWindow, (ScenePhase) -> Void)
    ) async {
        for _ in 0..<5 {
            let (actions, pin) = (SecretActions(), typed(6))
            let (window, setPhase) = make(actions, pin)
            let notices = LockNotices()
            let token = NotificationCenter.default.addObserver(
                forName: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil, queue: nil
            ) { _ in notices.add() }
            setPhase(.inactive)
            await settle(window, for: 10) { false }
            let kept = pin.count == 6 && actions.forgot == 0
            NotificationCenter.default.removeObserver(token)
            window.isHidden = true
            guard notices.count == 0 else { continue }
            #expect(kept, "inactive: the digits and the model's secrets stay")
            return
        }
        Issue.record("the iPhone-locking notification was posted during every try")
    }

    private func host(_ view: some View) -> UIWindow {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIHostingController(rootView: view.vettIDTheme())
        window.isHidden = false
        window.layoutIfNeeded()
        return window
    }

    /// Up to 2 s (CI simulators are slow), or [ticks] × 50 ms, for SwiftUI to apply a change: until [done].
    private func settle(_ window: UIWindow, for ticks: Int = 40, until done: () -> Bool) async {
        for _ in 0..<ticks where !done() {
            window.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    private func typed(_ digits: Int) -> PinBuffer {
        let b = PinBuffer()
        for d in 0..<digits { b.append(d % 10) }
        return b
    }
}

/// The unlock screen's state and scene phase, changed by a test as the model and the app would.
@MainActor @Observable final class LiveUnlock {
    var state: UnlockState
    var phase: ScenePhase = .active

    init(_ state: UnlockState) { self.state = state }
}

/// The owner check's state and scene phase, changed by a test.
@MainActor @Observable final class LiveOwnerCheck {
    var state: OwnerCheckScreenState
    var phase: ScenePhase = .active

    init(_ state: OwnerCheckScreenState) { self.state = state }
}

/// ``UnlockScreen`` with its state and scene phase read from [live]; the screen keeps [pin] and [steps] as its own.
struct LiveUnlockScreen: View {
    let live: LiveUnlock
    let actions: SecretActions
    let pin: PinBuffer
    let steps: PinThenPassword

    var body: some View {
        UnlockScreen(state: live.state, actions: actions, pin: pin, steps: steps).environment(\.scenePhase, live.phase)
    }
}

/// ``OwnerCheckScreen`` with its state and scene phase read from [live].
struct LiveOwnerCheckScreen: View {
    let live: LiveOwnerCheck
    let actions: SecretActions
    let pin: PinBuffer
    let steps: PinThenPassword

    var body: some View {
        OwnerCheckScreen(state: live.state, actions: actions, now: Date(), pin: pin, steps: steps)
            .environment(\.scenePhase, live.phase)
    }
}

/// Counts the screens' calls that drop secrets: ``forgetSecrets()`` and the passwords set.
@MainActor
final class SecretActions: UnlockActions, OwnerCheckActions {
    var forgot = 0
    var passwords: [String] = []

    func forgetSecrets() { forgot += 1 }
    func setPassword(_ v: String) { passwords.append(v) }

    func setPin(_ v: String) {}
    func submit() {}
    func retryPreflight() {}
    func acknowledgeUpdate() {}
    func setApproveOffer(_ approve: Bool) {}
    func cancelUnlock() {}
    func cancelRecoveryAndUnlock() {}
    func submitEarlierSecret() {}
    func showSignerHelp(_ show: Bool) {}
    func askErase() {}
    func dismissErase() {}
    func confirmErase() {}
    func retryLock() {}
    func dismissLockNotice() {}
    func lockAgain() {}
    func dismissMoveFailure() {}
    func askReturn() {}
    func dismissReturn() {}
    func confirmReturn() {}
    func cancelReturn() {}
    func setHoldOff(_ choice: HoldOffChoice) {}
    func lockVault() {}
    func acknowledgePresence() {}
    func tickShown() {}
    func checkAgain() {}
}
/// Counts the iPhone-locking notifications posted (from any thread).
final class LockNotices: @unchecked Sendable {
    private let lock = NSLock()
    private var posted = 0

    var count: Int { lock.withLock { posted } }

    func add() { lock.withLock { posted += 1 } }
}
#endif
