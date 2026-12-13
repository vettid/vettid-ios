import Foundation
import Observation
import VettIDData

/// The owner-check rows of Settings → Security and Advanced security (VAULT-MESSAGING §3.6.2, §3.6.7). Mirrors vettid-android `OwnerCheckSettingsUiState`.
public struct OwnerCheckSettingsState: Equatable, Sendable {
    /// Nil for a vault that has not reported its owner check (not read yet).
    public var view: OwnerCheckView?
    public var busy = false
    public var error: FailureKind?
    /// The interval was shortened: a check is offered with the change (VAULT-MESSAGING §3.6.2).
    public var offerCheck = false
    /// (STAGING-TIME-SCALE §5.2) The vault's time scale: the interval is shown in real units with its scaled value.
    public var timeScale: UInt64
    /// (Release L, VAULT-MESSAGING §3.6.8) The idle lock's setting; nil for a vault that does not have it (before L): no row.
    public var idleLock: IdleLockSetting?
    /// A longer idle-lock value was just chosen: it takes effect after the next check (said once).
    public var idleLongerNote = false

    public init(
        view: OwnerCheckView? = nil, busy: Bool = false, error: FailureKind? = nil, offerCheck: Bool = false, timeScale: UInt64 = 1,
        idleLock: IdleLockSetting? = nil, idleLongerNote: Bool = false
    ) {
        self.view = view
        self.busy = busy
        self.error = error
        self.offerCheck = offerCheck
        self.timeScale = timeScale
        self.idleLock = idleLock
        self.idleLongerNote = idleLongerNote
    }

    /// [text] for an idle-lock value of [seconds] with its scaled value on a staging vault ("7 days (staging: 7 hours)").
    public func idleLockText(_ text: String, seconds: Int64) -> String {
        TimeScales.withStaging(text, TimeInterval(seconds), by: timeScale)
    }

    /// [text] for an interval of [hours] with its scaled value on a staging vault ("Every 24 hours (staging: 1 hour)",
    /// STAGING-TIME-SCALE §3 rule 3).
    public func interval(_ text: String, hours: Int) -> String {
        TimeScales.withStaging(text, TimeInterval(hours) * 3_600, by: timeScale)
    }

    /// "Staging: 1 day = 1 hour" on a staging vault; nil otherwise.
    public var stagingNote: String? { TimeScales.stagingNote(timeScale) }

    /// The interval in whole hours, at least 1.
    public var intervalHours: Int { max(Int((view?.intervalSeconds ?? OwnerCheckView.maxIntervalSeconds) / 3_600), 1) }
}

/// The interval (1–24 h) and the hold switch (VAULT-MESSAGING §3.6.2, §3.6.7); the check itself is the owner-check screen's. Mirrors
/// vettid-android `OwnerCheckSettingsViewModel`.
@MainActor
@Observable
public final class OwnerCheckSettingsViewModel {
    public static let secondsPerHour: Int64 = 3_600
    /// The interval choices (VAULT-MESSAGING §3.6.2: 1–24 h).
    public static let intervalHours = [1, 2, 4, 8, 12, 24]

    private var busy = false
    private var error: FailureKind?
    private var offerCheck = false
    /// The checks passed (``OwnerCheckView/passes``) when the check was offered: a check passed since then ends the offer.
    private var offerPasses = 0
    /// The interval requests sent, and the one whose offer stands: an older request finishing last does not replace a
    /// newer offer, or bring back one dismissed since.
    private var requests = 0
    private var offerRequest = 0
    private var idleLongerNote = false

    @ObservationIgnored private let repo: any OwnerCheckRepository
    @ObservationIgnored private let work = Work()

    /// Reads the vault's owner check at once (quietly).
    public init(repo: any OwnerCheckRepository) {
        self.repo = repo
        work.launch { [repo] in try? await repo.refreshOwnerCheck() }
        // (Release L) Whether the vault has the idle lock, and its value.
        work.launch { [repo] in try? await repo.refreshIdleLockSetting() }
    }

    deinit { work.cancelAll() }

    public var state: OwnerCheckSettingsState {
        OwnerCheckSettingsState(
            view: repo.ownerCheck, busy: busy, error: error, offerCheck: offerStands, timeScale: repo.timeScale,
            idleLock: repo.idleLockSetting, idleLongerNote: idleLongerNote
        )
    }

    /// (Release L, VAULT-MESSAGING §3.6.8) The idle lock's value: a shorter one applies at once, a longer one after the next
    /// check, which the member is told.
    public func setIdleLock(_ seconds: Int64) {
        guard let before = repo.idleLockSetting, seconds != before.seconds else { return }
        act({ repo in try await repo.setIdleLockAfter(seconds: seconds) }, then: { m in
            if m.repo.idleLockSetting?.afterNextCheck == true { m.idleLongerNote = true }
        })
    }

    public func dismissIdleNote() { idleLongerNote = false }

    /// A shorter interval applies at once and may put the vault on hold: a check is offered with it.
    public func setIntervalHours(_ hours: Int) {
        let seconds = Int64(hours) * Self.secondsPerHour
        let before = repo.ownerCheck?.intervalSeconds ?? OwnerCheckView.maxIntervalSeconds
        guard seconds != before else { return }
        // Counted before the request: a check passed while it runs (the hold can come before its status read) ends
        // the offer too.
        let passes = repo.ownerCheck?.passes
        requests += 1
        let request = requests
        act({ repo in try await repo.setCheckInterval(seconds: seconds) }, then: { m in
            guard seconds < before, request > m.offerRequest else { return }
            m.offerCheck = true
            m.offerPasses = passes ?? m.repo.ownerCheck?.passes ?? 0
            m.offerRequest = request
        })
    }

    /// The offer stands until it is dismissed or a check is passed: a shorter interval that made the check due at once
    /// covers the app with the check first, and the offer then would ask for the check just passed (chosen; not in the
    /// spec).
    /// With no owner-check view (not read, or gone) nothing is offered.
    private var offerStands: Bool {
        guard offerCheck, let view = repo.ownerCheck else { return false }
        return view.passes <= offerPasses
    }

    /// Turning the hold back on is a plain setting; turning it off is a check (the shell's owner-check screen).
    public func turnHoldOn() { act({ repo in try await repo.turnHoldOn() }) }

    public func dismissOffer() { offerCheck = false }

    public func dismissError() { error = nil }

    /// Runs [body] against the repository (the model is not held while it runs: a screen that went away cancels it),
    /// then, on success, [then] on the model if it is still there.
    private func act(
        _ body: @escaping @MainActor (any OwnerCheckRepository) async throws -> Void,
        then: @escaping @MainActor (OwnerCheckSettingsViewModel) -> Void = { _ in }
    ) {
        busy = true
        error = nil
        let repo = repo
        work.launch { [weak self] in
            var failed: FailureKind?
            do {
                try await body(repo)
            } catch {
                failed = failureKind(error)
            }
            guard let self else { return }
            busy = false
            error = failed
            if failed == nil { then(self) }
        }
    }

    /// TEST ONLY: returns once the work started has run.
    func settle() async { await work.settle() }
}
