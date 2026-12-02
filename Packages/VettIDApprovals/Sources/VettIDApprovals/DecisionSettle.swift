import Foundation
import Observation

/// The second a request's screen takes no decision, so that a tap meant for what was on screen before cannot land on it
/// (ANDROID-PLAN §4 "The approvals indicator" 9; vettid-android `ApprovalsDeciding`). It settles when
/// - the request on top of it answered and closed, revealing it (``armRevealed(sleep:)``);
/// - it was swapped in by a notification or the feed over another request's screen, or opened by a tap that waited for a cover
///   (the app lock, the daily check, the vault unlock, a cold start, the release gate), or kept across the release gate: ``swapped``
///   (the route's `swapped` or `afterCover`);
/// - a cover (the app lock, the daily check, the asked check, the credential-required cover, the in-app call window, or the move's
///   hold: "Finish the move" running or its sheet up) came up over it, whether or not it was swapped in: ``arm()`` when the cover
///   comes up, so that the first frame after it lifts is already settling, and the second counts once it is in front again.
/// Any other opening (the list, a direct open, a tap with nothing to wait for) is live at once, and a screen that merely went
/// to the background and came back, with no cover shown, follows the same rules as before.
///
/// The second counts only while the screen is in front (``front(_:pushed:sleep:)``: the scene active, the view
/// shown, no cover, no call screen, no move hold). Leaving the front takes the decisions away at once and arms the second again (for a
/// screen not swapped in, only while a cover's second has not passed). Back is never blocked: it is not a decision and does
/// not read ``settling``.
@MainActor
@Observable
public final class DecisionSettle {
    /// The second.
    public static let delay: Duration = .seconds(1)

    public let swapped: Bool
    /// The second has passed, counted in front.
    public private(set) var passed = false
    /// A screen not swapped in: a cover went away over it and its second has not passed.
    public private(set) var armed = false

    /// Whether the screen is in front now (the tests read it).
    @ObservationIgnored private(set) var inFront = false
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void

    /// What a screen that has just come to the front by appearing adds to that second: the navigation's slide (UIKit's push or
    /// pop takes about 0.35 s), so that the second counts with the screen fully shown, as an Android screen's does from the end
    /// of its transition (chosen; not in the spec). Added whenever the screen appears, pushed or popped back to; a second armed
    /// again by a cover, a call, an overlay or the background is a plain second.
    public static let pushAllowance: Duration = .milliseconds(350)

    /// [sleep]: how the second is waited (the tests' virtual time).
    public init(swapped: Bool, sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.swapped = swapped
        self.sleep = sleep
    }

    /// Decisions are refused and shown disabled: a swapped screen whose second has not passed in front, or a screen over which a
    /// cover went away and whose second has not passed.
    public var settling: Bool { (swapped && !passed) || armed }

    /// Whether the screen is in front now. Coming to the front starts the second; leaving it cancels it and arms it again.
    /// [pushed]: the screen came to the front by appearing (a push, or a pop back to it), so ``pushAllowance`` is added to this
    /// second. [sleep]: how this second is waited, instead of the one given at init (the tests' virtual time, from a screen's
    /// environment).
    public func front(
        _ now: Bool, pushed: Bool = false, sleep override: (@Sendable (Duration) async throws -> Void)? = nil
    ) {
        guard now != inFront else { return }
        inFront = now
        timer?.cancel()
        timer = nil
        if swapped { passed = false }
        guard now, swapped || armed else { return }
        startSecond(sleep: override ?? sleep, pushed: pushed)
    }

    private func startSecond(sleep: @escaping @Sendable (Duration) async throws -> Void, pushed: Bool) {
        let wait = pushed ? Self.delay + Self.pushAllowance : Self.delay
        timer = Task { [weak self] in
            do { try await sleep(wait) } catch { return }
            guard !Task.isCancelled else { return }
            self?.finished()
        }
    }

    /// A cover came up over the screen (the app lock, the daily check, the asked check, the credential-required cover, the move's hold; the account sheet only
    /// stops the second from counting): a screen not swapped in settles at once, and counts its second
    /// once it is in front again, so that its first frame after the cover is not live. A swapped screen settles on leaving the front.
    public func arm() {
        if !swapped && !armed { armed = true }
    }

    /// A screen the request on top of it closed to reveal: ``arm()``, and when it is in front already (it is shown before the mark
    /// reaches it) the second starts at once, with the slide of the pop that revealed it (``pushAllowance``). [sleep]: as in ``front(_:pushed:sleep:)``.
    public func armRevealed(sleep override: (@Sendable (Duration) async throws -> Void)? = nil) {
        guard !swapped && !armed else { return }
        armed = true
        if inFront && timer == nil { startSecond(sleep: override ?? sleep, pushed: true) }
    }

    private func finished() {
        passed = true
        armed = false
        timer = nil
    }

    /// Runs [decision] unless the screen is settling.
    public func guarded(_ decision: @MainActor () -> Void) {
        if !settling { decision() }
    }
}
