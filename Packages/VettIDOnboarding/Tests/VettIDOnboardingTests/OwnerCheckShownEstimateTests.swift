import Foundation
import Testing
import VettIDData
import VettIDDataTesting
@testable import VettIDOnboarding

/// (VAULT-MESSAGING 0.73.0 §3.6.5) The count the check screen shows after a check that got no answer, or a failure the
/// vault did not count: the lower of the view's count and the app's estimate, until the vault says a count.
@MainActor
@Suite struct OwnerCheckShownEstimateTests {
    let vault = FakeVaultRepository(.unlocked)
    let ticker = ManualTicker()

    init() {
        vault.ownerCheck = OwnerCheckView(state: .held, deadline: Date().addingTimeInterval(-600), failures: 2)
    }

    func sendCheck(_ answer: OwnerCheckOutcome) async -> OwnerCheckViewModel {
        vault.checkResults = [answer]
        let vm = OwnerCheckViewModel(repo: vault, vault: vault, tick: ticker.tick, readWait: { _ in })
        vm.start(.gated)
        await vm.settle()
        vm.setPin("975310")
        vm.setPassword("nope")
        vm.submit()
        await vm.settle()
        return vm
    }

    @Test func anEstimateStaysShownAfterTheMessageIsCleared() async {
        let vm = await sendCheck(.badPassword(checksLeft: 7, estimated: true))
        #expect(vm.state.checksLeft == 7)
        vm.setPassword("x")
        #expect(vm.state.message == nil)
        #expect(vm.state.checksLeft == 7, "the view's own count is 8")
    }

    @Test func aCountTheVaultGaveIsTheViewsAfterTheMessageIsCleared() async {
        let vm = await sendCheck(.badPassword(checksLeft: 7, estimated: false))
        vm.setPassword("x")
        #expect(vm.state.checksLeft == 8)
    }

    @Test func aCountTheVaultSaysLaterReplacesTheEstimate() async {
        let vm = await sendCheck(.failed(.noResponse, code: nil, estimatedLeft: 7))
        vm.setPassword("x")
        #expect(vm.state.checksLeft == 7)
        vault.ownerCheck?.failures = 5
        await vm.settle()
        #expect(vm.state.checksLeft == 5)
        vault.ownerCheck?.failures = 1
        await vm.settle()
        #expect(vm.state.checksLeft == 9)
    }
}
