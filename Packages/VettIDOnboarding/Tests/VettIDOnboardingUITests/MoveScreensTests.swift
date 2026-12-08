#if os(iOS)
import Foundation
import Observation
import SwiftUI
import Testing
import UIKit
import VettIDCrypto
import VettIDData
import VettIDDataTesting
@testable import VettIDOnboarding
@testable import VettIDOnboardingUI
import VettIDUI

// swiftlint:disable line_length

/// The move to this phone: the transfer from the old phone and "Finish the move" (VAULT-MESSAGING §6.7.1, §11.14.10). The
/// texts (vettid-android's, word for word), every step rendered, the PIN on the keypad, a hold that empties it, and the route
/// that leaves a transfer when the screen goes. Mirrors vettid-android's `TransferInContent`, `FinishMovePane` and the screen
/// part of `FinishMoveHoldTest`.
@MainActor
@Suite struct MoveScreensTests {
    @Test func theTextsAreAndroids() {
        #expect(MoveStrings.transferInTitle == "Move from your old phone" && MoveStrings.transferInScan == "Scan the code")
        #expect(MoveStrings.transferInPaste == "Paste the code instead" && MoveStrings.transferInPasteLabel == "Transfer code")
        #expect(MoveStrings.transferInWaiting("9:59") == "Waiting for your old phone (9:59 left)")
        #expect(MoveStrings.transferInNotTransfer == "That is not a transfer code. On your old phone, open Settings, then Move to a new phone.")
        #expect(MoveStrings.transferInExpiredCode == "That code has expired. Show a new one on your old phone.")
        #expect(MoveStrings.transferInNoAnswerTitle == "No answer from your vault" && MoveStrings.transferInScanNew == "Scan a new code")
        #expect(MoveStrings.onboardingFinishMoveBody == "Enter your PIN on this phone to finish moving your vault.")
        #expect(MoveStrings.onboardingFinishMoveDone == "Your vault is on this phone now." && MoveStrings.onboardingFinishMoveLater == "Later")
        #expect(MoveStrings.onboardingMovedTitle == "Your vault is connected to this phone now" && MoveStrings.onboardingMovedGo == "Go to VettID")
        #expect(MoveStrings.moveBack == "Back" && MoveStrings.recoverNeedTitle == "You will need" && MoveStrings.recoverFailedTitle == "Something went wrong")
        #expect(OnboardingStrings.finishMoveTitle == "Finish the move")
        #expect(MoveStrings.cancelMoveTitle == "Cancel the move?" && MoveStrings.cancelMoveKeep == "Keep waiting")
        #expect(MoveStrings.cancelMoveConfirm == "Cancel the move")
        #expect(MoveStrings.transferInCancelRefused == "The move can't be stopped now; it ends in a few minutes.")
        #expect(MoveStrings.transferInCancelNotReached == "Couldn't cancel the move. Check your connection and try again.")
        #expect(MoveStrings.cancelMoveBody == "If you already approved the move on your old phone, don't cancel: your vault is moving to this phone, and canceling here loses it. Cancel only if you did not approve it.")
    }

    var transferSteps: [(String, TransferInState)] {
        func with(_ step: TransferInStep, _ edit: (inout TransferInState) -> Void = { _ in }) -> TransferInState {
            var s = TransferInState(step: step)
            edit(&s)
            return s
        }
        return [
            ("intro", with(.intro)),
            ("intro, no answer", with(.intro) { $0.error = .noResponse }),
            ("intro, network", with(.intro) { $0.error = .network }),
            ("scan", with(.scan)),
            ("scan, not a transfer code", with(.scan) { $0.inputProblem = .inviteInvalid }),
            ("scan, expired", with(.scan) { $0.inputProblem = .inviteExpired }),
            ("paste", with(.paste)),
            ("paste, typed", with(.paste) { $0.input = "eyJ2Ijoy" }),
            ("paste, refused", with(.paste) { $0.input = "x"; $0.inputProblem = .inviteInvalid }),
            ("paste, running", with(.paste) { $0.input = "eyJ2Ijoy"; $0.busy = true }),
            ("connecting", with(.connecting) { $0.busy = true }),
            ("compare", with(.compare) { $0.sas = "042817"; $0.secondsLeft = 540 }),
            ("compare, checking", with(.compare) { $0.sas = "042817"; $0.checking = true; $0.closing = true }),
            ("compare, closing", with(.compare) { $0.sas = "042817"; $0.secondsLeft = 40; $0.closing = true; $0.checking = true }),
            ("stopped", with(.stopped)),
            ("done", with(.done)),
            ("done, phone secret", with(.done) { $0.phoneSecret = true }),
            ("rejected", with(.rejected)),
            ("timed out", with(.timedOut)),
            ("not answered", with(.notAnswered)),
        ]
    }

    @Test func everyStepRenders() {
        let camera = AnyView(Color.gray)
        for (name, s) in transferSteps {
            #expect(height(TransferInContent(state: s, camera: camera)) > 0, "\(name)")
        }
        var failures: [FinishMoveState] = [FinishMoveState()]
        var held = FinishMoveState()
        held.held = .changeChecking
        var running = FinishMoveState()
        running.busy = true
        var failed = FinishMoveState()
        failed.failure = .transferIncomplete
        var done = FinishMoveState()
        done.done = true
        var noGuid = FinishMoveState()
        noGuid.failure = .notSupported
        noGuid.noUserGuid = true
        failures += [held, running, failed, done, noGuid]
        for s in failures {
            #expect(height(FinishMoveContent(state: s)) > 0)
        }
        var fresh = OnboardingState()
        fresh.movedIn = true
        var pendingMove = fresh
        pendingMove.finishMovePending = true
        let vault = FakeVaultRepository(.setup(.finishing))
        for s in [fresh, pendingMove] {
            #expect(height(MovedInScreen(state: s, vault: vault, finish: {})) > 0)
        }
    }

    /// (§6.7.1) "Finish the move" on a phone without a usable `user_guid`: the unlock screen's recover-or-erase words with
    /// no actions, and the keypad and "Finish the move" closed. Another `notSupported` keeps its own text, and the PIN
    /// (vettid-android #406, #14199).
    @Test func aPhoneWithoutAUserGuidIsToldItCannotOpenTheVault() {
        var s = FinishMoveState()
        s.failure = .notSupported
        #expect(FinishMoveContent.failureNotice(s, timeScale: 1)?.message == FailureKind.notSupported.message(timeScale: 1))
        #expect(FinishMoveContent.failureNotice(s, timeScale: 1)?.identifier == "finish_move_failure" && s.pinAllowed)
        s.noUserGuid = true
        let n = FinishMoveContent.failureNotice(s, timeScale: 1)
        #expect(n?.kind == .urgent && n?.identifier == "finish_move_no_user_guid")
        #expect(n?.title == "This phone cannot open your vault" && n?.message == OnboardingStrings.unlockStuckBody)
        #expect(!s.pinAllowed, "no Try again that cannot work")
        #expect(FinishMoveContent.failureNotice(FinishMoveState(), timeScale: 1) == nil)
        // Known when the screen opens, before any attempt: the same words.
        var known = FinishMoveState()
        known.noUserGuid = true
        #expect(FinishMoveContent.failureNotice(known, timeScale: 1) == n)
    }

    /// The code is pasted in a field without suggestions, and the PIN is the keypad's: no step has a text field.
    @Test func noKeyboardForThePinOrAutofillForTheCode() {
        for (name, s) in transferSteps {
            let window = host(TransferInContent(state: s, camera: AnyView(Color.gray)))
            #expect(textFields(in: window).isEmpty, "\(name)")
            let editors = views(in: window).compactMap { $0 as? UITextView }
            if s.step == .paste {
                #expect(editors.count == 1 && editors.allSatisfy { $0.autocorrectionType == .no && $0.spellCheckingType == .no }, "\(name)")
            }
            window.isHidden = true
        }
        var held = FinishMoveState()
        held.held = .changeChecking
        for s in [FinishMoveState(), held] {
            let window = host(FinishMoveContent(state: s))
            #expect(textFields(in: window).isEmpty && views(in: window).compactMap { $0 as? UITextView }.isEmpty)
            window.isHidden = true
        }
    }

    /// A hold begins while digits are typed: they go with it (vettid-android `FinishMoveHoldTest`, the screen's part: "a hold
    /// empties the PIN"), and the keypad is empty and unusable until the hold lifts.
    @Test func aHoldEmptiesThePin() async {
        let box = StateBox()
        let pin = PinBuffer()
        let window = host(HoldHost(box: box, pin: pin))
        for d in [4, 0, 2, 8, 1, 7] { pin.append(d) }
        #expect(pin.count == 6)
        box.state.held = .changeChecking
        let emptied = await eventually { pin.count == 0 }
        #expect(emptied, "the digits typed before the hold went with it")
        box.state.held = nil
        pin.append(1)
        #expect(pin.count == 1)
        window.isHidden = true
    }

    /// (ANDROID-PLAN 0.1.141) Leaving the screen with the code shown abandons nothing: the wait goes to the background (the old
    /// phone may have approved). After the transfer completed, nothing is handed over either.
    @Test func theRouteHandsTheWaitToTheBackgroundWhenItGoes() async throws {
        for movedIn in [false, true] {
            let vault = FakeVaultRepository(.setup(.vaultElsewhere))
            vault.movedInFlag = movedIn
            let clock = VirtualTime()
            // The test keeps no reference to the model: the route alone owns it, and it is freed with the screen.
            var window: UIWindow? = try await handshakeWindow(vault, clock)
            window?.rootViewController = nil
            window?.isHidden = true
            window = nil
            for _ in 0..<50 { await Task.yield() }
            #expect(!vault.calls.contains("abandonTransferIn"), "movedIn \(movedIn)")
            #expect(vault.calls.contains("waitForTransferInBackground") == !movedIn, "movedIn \(movedIn)")
        }
    }

    /// The screen going, whatever phase it is left in: a transfer whose code was shown is left to the background, never
    /// abandoned.
    @Test(arguments: [AppPhase.unreachable(.network), AppPhase.setup(.transferWaiting)])
    func theRouteReadsThePhaseItIsLeftIn(phase: AppPhase) async throws {
        let vault = FakeVaultRepository(.setup(.transferWaiting))
        let clock = VirtualTime()
        var window: UIWindow? = try await handshakeWindow(vault, clock, account: vault)
        vault.transferStartedAt = clock.now()
        vault.phase = phase
        window?.rootViewController = nil
        window?.isHidden = true
        window = nil
        for _ in 0..<50 { await Task.yield() }
        #expect(!vault.calls.contains("abandonTransferIn"), "\(phase)")
        #expect(vault.calls.contains("waitForTransferInBackground"), "\(phase)")
    }

    /// (§11.14.10 rule 5) Leaving the screen from the end of the vault's 10 minutes abandons nothing: the manager waits for
    /// the transfer in the background.
    @Test func leavingLateHandsTheWaitToTheBackground() async throws {
        let vault = FakeVaultRepository(.setup(.vaultElsewhere))
        let clock = VirtualTime()
        let model = TransferInViewModel(move: vault, vault: vault, now: clock.now, sleep: clock.sleep)
        model.scan()
        model.scanned(try qr(clock))
        await clock.runCurrent()
        vault.abandonClosed = true
        await clock.advance(seconds: 610)
        #expect(model.state.closing)
        TransferInRoute.leave(model, move: vault, movedIn: false, phase: vault.phase)
        #expect(await eventually(within: .seconds(20), { vault.calls.contains("waitForTransferInBackground") }))
        #expect(vault.calls.contains("waitForTransferInBackground") && !vault.calls.contains("abandonTransferIn"))
        // The screen's own wait stopped as it handed over: an approval now is the background's, not this model's.
        vault.transferApproval.complete(())
        for _ in 0..<50 { await Task.yield() }
        #expect(model.state.step == .compare, "\(model.state.step)")
    }

    /// (ANDROID-PLAN 0.1.141) Leaving the screen inside the 10 minutes, with "Cancel the move?" open, abandons nothing either.
    @Test func leavingWithTheQuestionOpenHandsTheWaitToTheBackground() async throws {
        let vault = FakeVaultRepository(.setup(.vaultElsewhere))
        let clock = VirtualTime()
        let model = TransferInViewModel(move: vault, vault: vault, now: clock.now, sleep: clock.sleep)
        model.scan()
        model.scanned(try qr(clock))
        await clock.runCurrent()
        #expect(await eventually { model.state.step == .compare })
        model.cancel()
        #expect(model.state.confirmCancel)
        TransferInRoute.leave(model, move: vault, movedIn: false, phase: vault.phase)
        for _ in 0..<50 { await Task.yield() }
        #expect(vault.calls.contains("waitForTransferInBackground") && !vault.calls.contains("abandonTransferIn"))
        #expect(!model.state.confirmCancel)
    }

    /// The screen taken away with the onboarding during the vault's 10 minutes (a read that could not reach the vault, a lock):
    /// the member did not leave, so the transfer is not abandoned; the manager waits for it in the background. The member's own
    /// leaving (a setup phase) no longer abandons it either (ANDROID-PLAN 0.1.141): only the confirmed cancel does.
    @Test(arguments: [
        (AppPhase.unreachable(.network), true, false),
        (AppPhase.locked, true, false),
        (AppPhase.setup(.transferWaiting), true, false),
        (AppPhase.signedOut, true, false),
        (AppPhase.unreachable(.network), false, false),
    ])
    func leavingWithTheOnboardingHandsTheWaitToTheBackground(phase: AppPhase, started: Bool, abandons: Bool) async throws {
        let vault = FakeVaultRepository(.setup(.transferWaiting))
        let clock = VirtualTime()
        let model = TransferInViewModel(move: vault, vault: vault, now: clock.now, sleep: clock.sleep)
        model.scan()
        model.scanned(try qr(clock))
        await clock.runCurrent()
        #expect(await eventually { model.state.step == .compare })
        vault.transferStartedAt = started ? clock.now() : nil
        #expect(!model.closesNow, "inside the 10 minutes")
        TransferInRoute.leave(model, move: vault, movedIn: false, phase: phase)
        let abandoned = await eventually { vault.calls.contains("abandonTransferIn") }
        #expect(abandoned == abandons, "\(phase)")
        #expect(vault.calls.contains("waitForTransferInBackground") == !abandons, "\(phase)")
    }

    /// ... but not while a scan is connecting: its handshake is dropped as when the member leaves (IOS-PLAN 0.1.83).
    @Test func aScanConnectingIsDroppedWhenTheOnboardingGoes() async throws {
        let vault = FakeVaultRepository(.setup(.transferWaiting))
        let clock = VirtualTime()
        let hs = TestDeferred<String>()
        vault.transferHsResp = hs
        let model = TransferInViewModel(move: vault, vault: vault, now: clock.now, sleep: clock.sleep)
        model.scan()
        model.scanned(try qr(clock))
        #expect(await eventually { model.state.step == .connecting && vault.calls.contains("transferIn") })
        vault.transferStartedAt = clock.now()
        TransferInRoute.leave(model, move: vault, movedIn: false, phase: .unreachable(.network))
        #expect(await eventually { vault.calls.contains("abandonTransferIn") })
        #expect(!vault.calls.contains("waitForTransferInBackground"))
        hs.fail(CancellationError())
    }

    /// Leaving while a code connects and its transfer cannot be read back drops nothing: it is waited for in the background.
    /// With none waiting the handshake is dropped; one that waits is not dropped either.
    @Test(arguments: [0, 1, 2])
    func leavingWhileConnectingDropsOnlyWhenNoneWaits(scenario: Int) async throws {
        let vault = FakeVaultRepository(.setup(.transferWaiting))
        let clock = VirtualTime()
        let hs = TestDeferred<String>()
        vault.transferHsResp = hs
        let model = TransferInViewModel(move: vault, vault: vault, now: clock.now, sleep: clock.sleep)
        model.scan()
        model.scanned(try qr(clock))
        #expect(await eventually { model.state.step == .connecting && vault.calls.contains("transferIn") })
        switch scenario {
        case 0: vault.waitingTransferFailure = VaultFailure(.network)
        case 1: vault.waitingTransfer = .waiting(sas: "553190", startedAt: clock.now())
        default: break
        }
        TransferInRoute.leave(model, move: vault, movedIn: false, phase: vault.phase)
        if scenario == 2 {
            #expect(await eventually { vault.calls.contains("abandonTransferIn") })
            #expect(!vault.calls.contains("waitForTransferInBackground"))
        } else {
            #expect(await eventually { vault.calls.contains("waitForTransferInBackground") })
            #expect(!vault.calls.contains("abandonTransferIn"))
        }
        hs.fail(CancellationError())
    }

    /// Leaving while a code connects with nothing waiting, and the drop failing: the background waits for what stays stored.
    @Test func aFailedDropWhenLeavingWhileConnectingStartsTheBackgroundWait() async throws {
        let vault = FakeVaultRepository(.setup(.transferWaiting))
        let clock = VirtualTime()
        let hs = TestDeferred<String>()
        vault.transferHsResp = hs
        let model = TransferInViewModel(move: vault, vault: vault, now: clock.now, sleep: clock.sleep)
        model.scan()
        model.scanned(try qr(clock))
        #expect(await eventually { model.state.step == .connecting && vault.calls.contains("transferIn") })
        vault.fail["abandonTransferIn"] = VaultFailure(.network)
        TransferInRoute.leave(model, move: vault, movedIn: false, phase: vault.phase)
        #expect(await eventually { vault.calls.contains("waitForTransferInBackground") })
        hs.fail(CancellationError())
    }

    /// Leaving during a confirmed cancel's abandon starts no second abandon.
    @Test func leavingDuringTheAbandonStartsNoSecondOne() async throws {
        let vault = FakeVaultRepository(.setup(.vaultElsewhere))
        let clock = VirtualTime()
        let gate = TestDeferred<Void>()
        vault.abandonGate = gate
        let model = TransferInViewModel(move: vault, vault: vault, now: clock.now, sleep: clock.sleep)
        model.scan()
        model.scanned(try qr(clock))
        await clock.runCurrent()
        #expect(await eventually { model.state.step == .compare })
        model.cancel()
        model.confirmCancel()
        #expect(await eventually { model.state.abandoning })
        TransferInRoute.leave(model, move: vault, movedIn: false, phase: vault.phase)
        for _ in 0..<50 { await Task.yield() }
        #expect(vault.calls.filter { $0 == "abandonTransferIn" }.count == 1 && !vault.calls.contains("waitForTransferInBackground"))
        gate.complete(())
    }

    /// "Cancel the move?" is shown as an alert with its texts and the two answers; each answer calls its own action.
    @Test func theQuestionIsAnAlertWhoseAnswersCallTheirActions() async throws {
        var state = TransferInState(step: .compare)
        state.sas = "042817"
        state.confirmCancel = true
        let spy = AnswerSpy()
        let window = host(TransferInContent(state: state, actions: spy))
        let alert = await alertShown(in: window)
        #expect(alert?.title == "Cancel the move?" && alert?.message == MoveStrings.cancelMoveBody)
        #expect(alert?.actions.map(\.title) == ["Cancel the move", "Keep waiting"])
        #expect(alert?.actions.map(\.style) == [.destructive, .cancel])
        TransferInContent.answer(keepWaiting: true, spy)
        TransferInContent.answer(keepWaiting: false, spy)
        #expect(spy.calls == ["dismissCancel", "confirmCancel"])
        window.isHidden = true
    }

    /// The alert's own buttons, pressed, call their answers (not only ``TransferInContent/answer(keepWaiting:_:)``).
    @Test func theAlertsButtonsCallTheirActions() async throws {
        for (title, expected) in [("Keep waiting", "dismissCancel"), ("Cancel the move", "confirmCancel")] {
            var state = TransferInState(step: .compare)
            state.sas = "042817"
            state.confirmCancel = true
            let spy = AnswerSpy()
            let window = host(TransferInContent(state: state, actions: spy))
            let alert = try #require(await alertShown(in: window))
            let action = try #require(alert.actions.first { $0.title == title })
            typealias Handler = @convention(block) (UIAlertAction) -> Void
            let handler = try #require(action.value(forKey: "handler"))
            unsafeBitCast(handler as AnyObject, to: Handler.self)(action)
            #expect(spy.calls == [expected], "\(title): \(spy.calls)")
            window.isHidden = true
        }
    }

    /// The app leaving the foreground, and the iPhone locking, forget the typed code (IOS-PLAN §6.3).
    @Test(arguments: [true, false])
    func theScenePhaseAndTheLockForgetTheCode(lock: Bool) async throws {
        let vault = FakeVaultRepository(.setup(.vaultElsewhere))
        let model = TransferInViewModel(move: vault, vault: vault)
        try? await Task.sleep(for: .milliseconds(100)) // the screen's first read-back finds nothing
        // A different code held behind "Cancel the move?" is forgotten as well.
        vault.waitingTransfer = .waiting(sas: "553190", startedAt: Date().addingTimeInterval(-30))
        vault.transferStartedAt = Date().addingTimeInterval(-30)
        model.scan()
        model.scanned(try qr())
        #expect(await eventually { model.state.confirmCancel && model.state.pendingCode != nil })
        model.setInput("typed")
        let box = ScenePhaseBox()
        let window = host(PhasedRoute(box: box, route: TransferInRoute(
            move: vault, vault: vault, account: vault, onLeave: {}, camera: nil, model: model
        )))
        try? await Task.sleep(for: .milliseconds(100))
        #expect(model.state.input == "typed", "still there in the foreground")
        if lock {
            NotificationCenter.default.post(name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
        } else {
            box.phase = .background
        }
        #expect(await eventually { model.state.input.isEmpty && !model.state.confirmCancel })
        #expect(model.state.pendingCode == nil)
        window.isHidden = true
    }

    /// Without the question, no alert shows.
    @Test func noAlertWithoutTheQuestion() async {
        var state = TransferInState(step: .compare)
        state.sas = "042817"
        let window = host(TransferInContent(state: state))
        #expect(await alertShown(in: window) == nil)
        window.isHidden = true
    }

    private func alertShown(in window: UIWindow) async -> UIAlertController? {
        for _ in 0..<100 {
            if let alert = window.rootViewController?.presentedViewController as? UIAlertController { return alert }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return nil
    }

    @MainActor private final class AnswerSpy: TransferInActions {
        var calls: [String] = []
        func scan() {}
        func paste() {}
        func back() -> Bool { false }
        func scanned(_ text: String) {}
        func setInput(_ v: String) {}
        func submitInput() {}
        func cancel() {}
        func confirmCancel() { calls.append("confirmCancel") }
        func dismissCancel() { calls.append("dismissCancel") }
        func again() {}
        func finish() {}
    }

    @Test func onlyTheOnboardingsPhasesShowTheScreen() {
        #expect(TransferInRoute.onboards(.signedOut) && TransferInRoute.onboards(.setup(.transferWaiting)))
        for phase in [AppPhase.starting, .locked, .unlocked, .deleting, .unreachable(.network)] {
            #expect(!TransferInRoute.onboards(phase), "\(phase)")
        }
    }

    private func handshakeWindow(
        _ vault: FakeVaultRepository, _ clock: VirtualTime, account: (any AccountRepository)? = nil
    ) async throws -> UIWindow {
        let model = TransferInViewModel(move: vault, vault: vault, now: clock.now, sleep: clock.sleep)
        model.scan()
        model.scanned(try qr(clock))
        await clock.runCurrent()
        // The handshake runs in a child task on the cooperative pool, which `runCurrent` doesn't wait for.
        #expect(await eventually { model.state.step == .compare })
        return host(TransferInRoute(move: vault, vault: vault, account: account, onLeave: {}, camera: nil, model: model))
    }

    /// The check shows "You can leave the app…" the whole time, not only once Back was pressed (as vettid-android does).
    @Test func theCheckShowsTheLeaveNoteTheWholeTime() {
        var state = TransferInState(step: .compare)
        state.sas = "042817"
        #expect(TransferInContent.leaveNote(state) == nil, "not while the code is compared")
        state.checking = true
        state.closing = true
        #expect(TransferInContent.leaveNote(state)
            == "You can leave the app. The check finishes in the background or the next time you open VettID.")
    }

    @Test func onlyAHandshakeWithNoCodeShownIsDroppedByLeaving() {
        let cancelling: Set<TransferInStep> = [.connecting]
        for step in [TransferInStep.intro, .scan, .paste, .connecting, .compare, .done, .rejected, .timedOut, .notAnswered, .stopped] {
            #expect(TransferInRoute.cancels(step) == cancelling.contains(step), "\(step)")
        }
    }

    private func qr(_ clock: VirtualTime? = nil) throws -> String {
        let exp = UInt64((clock?.now() ?? Date()).timeIntervalSince1970) + 600
        let q = InviteQr(
            kind: .app, relay: "https://relay.vettid.test", claimID: "abcdefghijklmnopqrstuvwxyz",
            hash: [UInt8](repeating: 1, count: 32), key: [UInt8](repeating: 2, count: 32), exp: exp
        )
        return try #require(String(bytes: try q.marshal(), encoding: .utf8))
    }

    private func height(_ view: some View) -> CGFloat {
        UIHostingController(rootView: view.vettIDTheme(.light)).sizeThatFits(in: CGSize(width: 390, height: 844)).height
    }

    private func host(_ view: some View) -> UIWindow {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIHostingController(rootView: view.vettIDTheme())
        window.isHidden = false
        window.layoutIfNeeded()
        return window
    }

    private func views(in view: UIView) -> [UIView] { [view] + view.subviews.flatMap { views(in: $0) } }

    private func textFields(in view: UIView) -> [UITextField] { views(in: view).compactMap { $0 as? UITextField } }

    private func eventually(within: Duration = .seconds(5), _ condition: @MainActor () -> Bool) async -> Bool {
        let clock = ContinuousClock()
        let end = clock.now.advanced(by: within)
        while clock.now < end {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }
}

/// The state "Finish the move" shows, changed by a test while the screen is on a window.
@MainActor
@Observable
private final class StateBox {
    var state = FinishMoveState()
}

private struct HoldHost: View {
    let box: StateBox
    let pin: PinBuffer

    var body: some View {
        FinishMoveContent(state: box.state, pin: pin)
    }
}

@MainActor @Observable private final class ScenePhaseBox {
    var phase: ScenePhase = .active
}

private struct PhasedRoute: View {
    let box: ScenePhaseBox
    let route: TransferInRoute
    var body: some View { route.environment(\.scenePhase, box.phase) }
}

// swiftlint:enable line_length
#endif
