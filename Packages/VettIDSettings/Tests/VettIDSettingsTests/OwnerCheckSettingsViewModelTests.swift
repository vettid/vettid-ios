import Foundation
import Testing
import VettIDData
import VettIDDataTesting
@testable import VettIDSettings

/// The owner-check rows (VAULT-MESSAGING §3.6.2, §3.6.7). Mirrors vettid-android `OwnerCheckSettingsViewModelTest`.
@MainActor
@Suite struct OwnerCheckSettingsViewModelTests {
    let repo = FakeVaultRepository(.unlocked)

    init() {
        repo.ownerCheck = OwnerCheckView(state: .ok, deadline: Date().addingTimeInterval(3_600))
    }

    @Test func theVaultsCheckIsReadAtOnce() async {
        let m = OwnerCheckSettingsViewModel(repo: repo)
        await m.settle()
        #expect(repo.calls == ["refreshOwnerCheck", "refreshIdleLockSetting"])
        #expect(m.state.view == repo.ownerCheck && m.state.intervalHours == 24)
    }

    /// STAGING-TIME-SCALE §3 rule 3: the interval keeps its real units with the scaled value beside it, and the staging
    /// note, on a staging vault only.
    @Test func aStagingVaultShowsBothUnitsAndTheNote() async {
        let real = OwnerCheckSettingsViewModel(repo: repo)
        #expect(real.state.interval("Every 24 hours", hours: 24) == "Every 24 hours" && real.state.stagingNote == nil)
        repo.timeScale = 24
        let m = OwnerCheckSettingsViewModel(repo: repo)
        await m.settle()
        #expect(m.state.timeScale == 24)
        #expect(m.state.interval("Every 24 hours", hours: 24) == "Every 24 hours (staging: 1 hour)")
        #expect(m.state.interval("Every hour", hours: 1) == "Every hour (staging: 150 seconds)")
        #expect(m.state.stagingNote == "Staging: 1 day = 1 hour")
    }

    /// A shorter interval offers a check (VAULT-MESSAGING §3.6.2); a longer one does not; the same one sends nothing.
    @Test func shorteningOffersACheck() async {
        let m = OwnerCheckSettingsViewModel(repo: repo)
        m.setIntervalHours(4)
        await m.settle()
        #expect(repo.lastInterval == 14_400 && m.state.offerCheck && m.state.intervalHours == 4)
        m.dismissOffer()
        m.setIntervalHours(8)
        await m.settle()
        #expect(repo.lastInterval == 28_800 && !m.state.offerCheck)
        let sent = repo.calls.filter { $0 == "setCheckInterval" }.count
        m.setIntervalHours(8)
        await m.settle()
        #expect(repo.calls.filter { $0 == "setCheckInterval" }.count == sent)
    }

    /// A check passed after the offer ends it: the check a shorter interval made due at once is not offered again.
    @Test func aCheckPassedEndsTheOffer() async throws {
        let m = OwnerCheckSettingsViewModel(repo: repo)
        m.setIntervalHours(1)
        await m.settle()
        #expect(m.state.offerCheck)
        #expect(try await repo.check(pin: "1", password: "p", holdOff: nil) == .passed)
        #expect(!m.state.offerCheck)
        // A later shortening offers again.
        m.setIntervalHours(24)
        await m.settle()
        m.setIntervalHours(2)
        await m.settle()
        #expect(m.state.offerCheck)
    }

    @Test func aCheckPassedWhileTheShorterIntervalIsSetEndsTheOffer() async throws {
        let gate = TestDeferred<Void>()
        repo.setCheckIntervalGate = gate
        let m = OwnerCheckSettingsViewModel(repo: repo)
        m.setIntervalHours(1)
        #expect(await eventually { repo.setCheckIntervalsWaiting == 1 })
        #expect(try await repo.check(pin: "1", password: "p", holdOff: nil) == .passed)
        gate.complete(())
        await m.settle()
        #expect(!m.state.offerCheck)
    }

    /// A failed check keeps the offer; a passed one then ends it.
    @Test func aFailedCheckKeepsTheOffer() async throws {
        #expect(try await repo.check(pin: "1", password: "p", holdOff: nil) == .passed)
        let m = OwnerCheckSettingsViewModel(repo: repo)
        m.setIntervalHours(4)
        await m.settle()
        #expect(m.state.offerCheck)
        repo.checkResults = [.badPin(checksLeft: 2)]
        #expect(try await repo.check(pin: "2", password: "p", holdOff: nil) == .badPin(checksLeft: 2))
        #expect(m.state.offerCheck)
        #expect(try await repo.check(pin: "1", password: "p", holdOff: nil) == .passed)
        #expect(!m.state.offerCheck)
    }

    /// Two shortenings at once: the older finishing last keeps the newer offer, counted from the newer request.
    @Test func anOlderShorteningFinishingLastKeepsTheNewerOffer() async throws {
        let first = TestDeferred<Void>(), second = TestDeferred<Void>()
        repo.setCheckIntervalGates = [first, second]
        let m = OwnerCheckSettingsViewModel(repo: repo)
        await m.settle()
        m.setIntervalHours(8)
        #expect(await eventually { repo.setCheckIntervalsWaiting == 1 })
        #expect(try await repo.check(pin: "1", password: "p", holdOff: nil) == .passed)
        m.setIntervalHours(4)
        #expect(await eventually { repo.setCheckIntervalsWaiting == 2 })
        second.complete()
        #expect(await eventually { repo.setCheckIntervalsWaiting == 1 })
        #expect(await eventually { m.state.offerCheck })
        first.complete()
        await m.settle()
        #expect(m.state.offerCheck)
    }

    /// A dismissed offer is not brought back by an older shortening finishing after it.
    @Test func anOlderShorteningFinishingAfterADismissOffersNothing() async {
        let first = TestDeferred<Void>(), second = TestDeferred<Void>()
        repo.setCheckIntervalGates = [first, second]
        let m = OwnerCheckSettingsViewModel(repo: repo)
        await m.settle()
        m.setIntervalHours(8)
        m.setIntervalHours(4)
        #expect(await eventually { repo.setCheckIntervalsWaiting == 2 })
        second.complete()
        #expect(await eventually { m.state.offerCheck })
        m.dismissOffer()
        first.complete()
        await m.settle()
        #expect(!m.state.offerCheck)
    }

    /// VAULT-MESSAGING §3.6.2: a longer interval takes effect at the next check and does not move the deadline, so the
    /// check offered with an earlier shortening is still owed: a lengthening keeps the offer.
    @Test func aLengtheningKeepsTheOffer() async {
        let m = OwnerCheckSettingsViewModel(repo: repo)
        m.setIntervalHours(4)
        await m.settle()
        #expect(m.state.offerCheck)
        m.setIntervalHours(8)
        await m.settle()
        #expect(repo.lastInterval == 28_800 && m.state.offerCheck)
    }

    /// A shortening, then a lengthening before it finishes: whichever finishes last, the shortening moved the deadline
    /// (§3.6.2) and the check is offered.
    @Test(arguments: [false, true])
    func aShorteningOverlappedByALengtheningOffers(shorteningFinishesFirst: Bool) async {
        repo.ownerCheck?.intervalSeconds = 4 * 3_600
        let shortening = TestDeferred<Void>(), lengthening = TestDeferred<Void>()
        repo.setCheckIntervalGates = [shortening, lengthening]
        let m = OwnerCheckSettingsViewModel(repo: repo)
        await m.settle()
        m.setIntervalHours(2)
        #expect(await eventually { repo.setCheckIntervalsWaiting == 1 })
        m.setIntervalHours(8)
        #expect(await eventually { repo.setCheckIntervalsWaiting == 2 })
        (shorteningFinishesFirst ? shortening : lengthening).complete()
        #expect(await eventually { repo.setCheckIntervalsWaiting == 1 })
        (shorteningFinishesFirst ? lengthening : shortening).complete()
        await m.settle()
        #expect(m.state.offerCheck)
    }

    /// With no owner-check view, nothing is offered, and a view read later with no pass since brings it back.
    @Test func noViewOffersNothing() async {
        let m = OwnerCheckSettingsViewModel(repo: repo)
        m.setIntervalHours(4)
        await m.settle()
        #expect(m.state.offerCheck)
        let view = repo.ownerCheck
        repo.ownerCheck = nil
        #expect(!m.state.offerCheck)
        repo.ownerCheck = view
        #expect(m.state.offerCheck)
    }

    @Test func turningTheHoldOnNeedsNoCheck() async {
        repo.ownerCheck?.hold = false
        let m = OwnerCheckSettingsViewModel(repo: repo)
        m.turnHoldOn()
        await m.settle()
        #expect(repo.calls.contains("turnHoldOn") && !repo.calls.contains("check"))
        #expect(m.state.view?.hold == true && !m.state.busy)
    }

    @Test func aRefusalIsShown() async {
        repo.fail["setCheckInterval"] = VaultFailure(.ownerCheckRequired)
        let m = OwnerCheckSettingsViewModel(repo: repo)
        m.setIntervalHours(1)
        await m.settle()
        #expect(m.state.error == .ownerCheckRequired && !m.state.offerCheck)
        m.dismissError()
        #expect(m.state.error == nil)
    }

    /// Release L (§3.6.8): no row for a vault before L; a longer value is said to take effect after the next check.
    @Test func theIdleLockSettingSaysWhenALongerValueTakesEffect() async {
        let m = OwnerCheckSettingsViewModel(repo: repo)
        await m.settle()
        // A vault before L: no row.
        #expect(m.state.idleLock == nil)
        repo.idleLockSetting = IdleLockSetting(seconds: 604_800)
        m.setIdleLock(86_400)
        await m.settle()
        #expect(m.state.idleLock == IdleLockSetting(seconds: 86_400))
        // Shorter: at once, nothing to say.
        #expect(!m.state.idleLongerNote)
        m.setIdleLock(2_592_000)
        await m.settle()
        #expect(m.state.idleLongerNote)
        #expect(m.state.idleLock?.afterNextCheck == true)
        m.dismissIdleNote()
        #expect(!m.state.idleLongerNote)
        // The same value sends nothing.
        let sent = repo.calls.filter { $0 == "setIdleLockAfter" }.count
        m.setIdleLock(2_592_000)
        await m.settle()
        #expect(repo.calls.filter { $0 == "setIdleLockAfter" }.count == sent)
    }

    /// The choices on a staging vault show the scaled value beside the real one.
    @Test func aStagingVaultShowsTheIdleLockAsItRuns() {
        repo.timeScale = 24
        let m = OwnerCheckSettingsViewModel(repo: repo)
        #expect(m.state.idleLockText("7 days", seconds: 604_800) == "7 days (staging: 7 hours)")
        #expect(OwnerCheckSettingsState().idleLockText("7 days", seconds: 604_800) == "7 days")
    }
}
