#if os(iOS)
import Foundation
import Observation
import SwiftUI
import Testing
import UIKit
import VettIDData
import VettIDDataTesting
import VettIDOnboarding
@testable import VettIDOnboardingUI
import VettIDUI

/// (ANDROID-PLAN 0.1.124 §4 "The owner check's progress") The flow's wiring: it tells whether its check is out, with the
/// answer's message, and closes after the "Check passed" tick is held.
@MainActor
@Suite(.serialized) struct OwnerCheckFlowTests {
    let vault = FakeVaultRepository(.unlocked)

    init() {
        vault.ownerCheck = OwnerCheckView(state: .ok, deadline: Date().addingTimeInterval(3_600))
    }

    final class Told {
        var out: [(Bool, OwnerCheckMessage?)] = []
        var waits: [Int64] = []
        var done = 0
        var gone = 0
    }

    @Observable final class Shown {
        var on = true
    }

    struct FlowHolder<Flow: View>: View {
        let shown: Shown
        @ViewBuilder let flow: () -> Flow

        var body: some View {
            if shown.on { flow() } else { Color.clear }
        }
    }

    private func host(_ vm: OwnerCheckViewModel, _ told: Told, voiceOver: Bool = false) -> UIWindow {
        let flow = OwnerCheckFlow(
            mode: .voluntary, repo: vault, vault: vault, model: vm, onDone: { told.done += 1 },
            onOut: { told.out.append(($0, $1)); told.waits.append($2) }, voiceOver: { voiceOver }
        )
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIHostingController(rootView: flow.vettIDTheme())
        window.isHidden = false
        window.layoutIfNeeded()
        return window
    }

    private func eventually(within: Duration = .seconds(5), _ condition: @MainActor () -> Bool) async -> Bool {
        let clock = ContinuousClock()
        let end = clock.now.advanced(by: within)
        while clock.now < end {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    private func model() async -> OwnerCheckViewModel {
        OwnerCheckViewModel(repo: vault, vault: vault, tick: {})
    }

    @Test func aFailedCheckIsToldOutThenBackWithItsMessage() async {
        vault.checkResults = [.badPin(checksLeft: 8)]
        let gate = TestDeferred<Void>()
        vault.onCheck = { try? await gate.value() }
        let vm = await model()
        let told = Told()
        let window = host(vm, told)
        defer { window.isHidden = true }
        #expect(await eventually { vm.onOut != nil }, "wired on appear")
        vm.setPin("975310")
        vm.setPassword("pw")
        vm.submit()
        #expect(told.out.count == 1 && told.out[0].0 && told.out[0].1 == nil)
        gate.complete(())
        #expect(await eventually { told.out.count == 2 })
        #expect(told.out.last?.0 == false && told.out.last?.1 == .badPin(checksLeft: 8))
        #expect(told.done == 0)
    }

    /// The screen went while its check was out (the gated check took its place, the vault locked): it is said gone, and
    /// the check's answer, when it comes, tells nothing more.
    @Test func aCheckAnsweredAfterTheScreenWentTellsNothing() async {
        vault.checkResults = [.badPin(checksLeft: 8)]
        let gate = TestDeferred<Void>()
        vault.onCheck = { try? await gate.value() }
        let vm = await model()
        let told = Told()
        let shown = Shown()
        let holder = FlowHolder(shown: shown) {
            OwnerCheckFlow(
                mode: .voluntary, repo: vault, vault: vault, model: vm, onOut: { told.out.append(($0, $1)); told.waits.append($2) },
                onGone: { told.gone += 1 }
            )
        }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIHostingController(rootView: holder.vettIDTheme())
        window.isHidden = false
        window.layoutIfNeeded()
        defer { window.isHidden = true }
        #expect(await eventually { vm.onOut != nil })
        vm.setPin("975310")
        vm.setPassword("pw")
        vm.submit()
        #expect(told.out.count == 1 && told.out[0].0)
        shown.on = false
        #expect(await eventually { told.gone == 1 })
        gate.complete(())
        #expect(await eventually { vm.state.message == .badPin(checksLeft: 8) }, "the model still took its answer")
        #expect(told.out.count == 1, "nothing told after the screen went")
    }

    @Test func aPassClosesAfterTheTick() async {
        let vm = await model()
        let told = Told()
        let window = host(vm, told)
        defer { window.isHidden = true }
        #expect(await eventually { vm.onOut != nil })
        vm.setPin("975310")
        vm.setPassword("pw")
        vm.submit()
        #expect(await eventually { vm.state.passedTick })
        #expect(told.done == 0, "the tick is held first")
        #expect(await eventually(within: .seconds(3)) { told.done == 1 }, "then the screen closes")
        #expect(told.out.last?.0 == false, "no longer out once closed")
    }

    /// The vault locks while the tick is held (the 1 s hold, and later in VoiceOver's 3 s): the tick goes, and its hold's end
    /// closes nothing (the locked screen stays).
    @Test(arguments: [false, true]) func aLockDuringTheTickClosesNothing(voiceOver: Bool) async {
        let vm = await model()
        let told = Told()
        let window = host(vm, told, voiceOver: voiceOver)
        defer { window.isHidden = true }
        #expect(await eventually { vm.onOut != nil })
        vm.setPin("975310")
        vm.setPassword("pw")
        vm.submit()
        #expect(await eventually { vm.state.passedTick })
        // Within the hold: early in the 1 s one; with VoiceOver, past 1 s and well within the 3 s.
        try? await Task.sleep(for: voiceOver ? .milliseconds(1_300) : .milliseconds(100))
        #expect(told.done == 0 && vm.state.passedTick, "still held")
        vault.lockedByOwnerCheck = true
        #expect(await eventually { vm.state.locked })
        #expect(!vm.state.passedTick, "the tick went with the lock")
        // Well past where the hold would have ended.
        try? await Task.sleep(for: voiceOver ? .milliseconds(2_500) : .milliseconds(1_500))
        #expect(told.done == 0 && !vm.state.passed, "the hold's end closed nothing")
    }

    /// End to end: a gated flow opened with an asked check's backoff still running (the shell's ``carriedDeadline``) counts
    /// down from what is left, with Check off.
    @Test func aGatedFlowCountsDownTheCarriedBackoff() async {
        vault.ownerCheck = OwnerCheckView(state: .held, deadline: Date().addingTimeInterval(-600), failures: 1)
        let vm = OwnerCheckViewModel(repo: vault, vault: vault, tick: { try await Task.sleep(for: .seconds(100)) })
        let flow = OwnerCheckFlow(mode: .gated, repo: vault, vault: vault, model: vm, carriedWait: WaitDeadline(seconds: 20))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIHostingController(rootView: flow.vettIDTheme())
        window.isHidden = false
        window.layoutIfNeeded()
        defer { window.isHidden = true }
        #expect(await eventually { vm.state.waitSeconds > 0 })
        #expect(vm.state.mode == .gated && vm.state.waitSeconds == 20 && !vm.state.entriesAllowed)
        vm.cancel()
    }

    /// A backoff's seconds are told with the answer that brings it (the shell carries them to a gated check).
    @Test func aBackoffIsToldWithItsSeconds() async {
        vault.checkResults = [.backoff(retryAfterSeconds: 30)]
        let vm = OwnerCheckViewModel(repo: vault, vault: vault, tick: { try await Task.sleep(for: .seconds(100)) })
        let told = Told()
        let window = host(vm, told)
        defer { window.isHidden = true }
        #expect(await eventually { vm.onOut != nil })
        vm.setPin("975310")
        vm.setPassword("pw")
        vm.submit()
        #expect(await eventually { told.out.count == 2 })
        #expect(told.out.last?.0 == false && told.waits.last == 30)
        vm.cancel()
    }
}
#endif
