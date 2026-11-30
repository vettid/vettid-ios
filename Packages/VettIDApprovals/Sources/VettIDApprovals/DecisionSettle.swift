import Foundation
import Observation

/// The second a request's screen takes no decision after a notification or the feed swapped it in over another request's
/// screen (ANDROID-PLAN §4 "The approvals indicator" 9; vettid-android `ApprovalsDeciding`), so that a tap meant for the screen
/// it replaced cannot land on it. Only a swapped screen settles: any other opening (the list, a direct open, a feed item with
/// no request in front) is live at once.
///
/// The second counts only while the screen is in front (``front(_:)``: the scene active, the view shown, no daily-check
/// cover, no call screen). Leaving the front takes the decisions away at once and arms the second again. Back is never
/// blocked: it is not a decision and does not read ``settling``.
@MainActor
@Observable
public final class DecisionSettle {
    /// The second.
    public static let delay: Duration = .seconds(1)

    public let swapped: Bool
    /// The second has passed, counted in front.
    public private(set) var passed = false

    @ObservationIgnored private var inFront = false
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void

    /// How the second is waited by default; the tests replace it with virtual time where a screen makes its own.
    public nonisolated(unsafe) static var defaultSleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }

    /// [sleep]: how the second is waited (the tests' virtual time).
    public init(swapped: Bool, sleep: @escaping @Sendable (Duration) async throws -> Void = DecisionSettle.defaultSleep) {
        self.swapped = swapped
        self.sleep = sleep
    }

    /// Decisions are refused and shown disabled: a swapped screen whose second has not passed in front.
    public var settling: Bool { swapped && !passed }

    /// Whether the screen is in front now. Coming to the front starts the second; leaving it cancels it and arms it again.
    public func front(_ now: Bool) {
        guard now != inFront else { return }
        inFront = now
        timer?.cancel()
        timer = nil
        guard swapped else { return }
        passed = false
        guard now else { return }
        let sleep = sleep
        timer = Task { [weak self] in
            do { try await sleep(Self.delay) } catch { return }
            guard !Task.isCancelled else { return }
            self?.finished()
        }
    }

    private func finished() {
        passed = true
        timer = nil
    }

    /// Runs [decision] unless the screen is settling.
    public func guarded(_ decision: @MainActor () -> Void) {
        if !settling { decision() }
    }
}
