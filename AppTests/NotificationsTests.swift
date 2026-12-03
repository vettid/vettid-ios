import Foundation
import Testing
import UserNotifications
@testable import VettID
import VettIDApprovals
@testable import VettIDData
import VettIDNotify
import VettIDOnboarding

/// The feed's notifications in the app (IOS-PLAN §6.7): the system poster's sweep runs against the real notification
/// center without leaving the main actor's rules (its answer comes on the center's own queue), and a wipe resets what
/// the notifications keep in memory.
@MainActor
struct NotificationsTests {
    @Test func theLeftoverSweepRunsAgainstTheRealCenter() async throws {
        let poster = SystemNotificationPoster()
        poster.removeLeftovers()
        poster.remove(["none"])
        try await Task.sleep(for: .milliseconds(500))
        let delivered = await UNUserNotificationCenter.current().deliveredNotifications()
        #expect(delivered.allSatisfy { SystemNotificationPoster.itemID($0.request.content.userInfo) == nil })
    }

    @Test func aWipeResetsWhatNotificationsShowAndATapWaiting() throws {
        let n = AppNotifications()
        n.taps.offer("f1")
        n.reset()
        #expect(n.taps.itemID == nil && n.previews.previews == .names)
    }

    /// One alert, not two: the in-app banner showing the request takes the banner and the sound from its notification.
    @Test func aNotificationForTheRequestTheBannerShowsGoesToTheListOnly() {
        #expect(AppNotifications.presentation(.active, bannerShowing: true) == [.list])
        #expect(AppNotifications.presentation(.timeSensitive, bannerShowing: true) == [.list])
        #expect(AppNotifications.presentation(.active, bannerShowing: false) == [.banner, .list, .sound])
        #expect(AppNotifications.presentation(.passive, bannerShowing: false) == [.list])
    }

    /// The notification is presented a turn before the shell lists the entry and shows the banner: it waits for the claim.
    @Test func aNotificationPresentedBeforeTheEntryIsListedWaitsForTheBanner() async {
        let n = AppNotifications()
        let request = PendingApproval.authentication(AuthenticationRequest(
            requestID: "a1", connectionID: "c1", context: nil, receivedAt: Date(), exp: nil, purpose: .signin
        ))
        n.arrivals.arrived(kind: "connection.authenticate.requested", ref: "a1", itemID: "i1")
        let arrivals = n.arrivals
        // The shell lists the entry during the wait's first step.
        let shows = await AppNotifications.bannerShows("i1", arrivals: arrivals) { _ in
            await MainActor.run { arrivals.update(entries: [request], mayShow: true) { $0.key } }
        }
        #expect(shows)
        #expect(AppNotifications.presentation(.active, bannerShowing: shows) == [.list])
    }

    @Test func aClaimThatNeverBecomesABannerGivesTheNormalPresentationWithinTheBound() async {
        let n = AppNotifications()
        n.arrivals.arrived(kind: "connection.authenticate.requested", ref: "a1", itemID: "i1")
        let steps = SleepCount()
        let shows = await AppNotifications.bannerShows("i1", arrivals: n.arrivals) { _ in steps.add() }
        #expect(!shows && steps.count == AppNotifications.bannerWaitSteps)
        #expect(AppNotifications.presentation(.active, bannerShowing: shows) == [.banner, .list, .sound])
        #expect(await AppNotifications.bannerShows("other", arrivals: n.arrivals) { _ in steps.add() } == false)
        #expect(steps.count == AppNotifications.bannerWaitSteps, "an item nobody claims waits for nothing")
    }

    /// The reset of what waits and shows, from a wipe, the app lock's cover and the background.
    @Test func theCoverTheBackgroundAndAWipeClearTheArrivalBanner() {
        func auth(_ id: String) -> PendingApproval {
            .authentication(AuthenticationRequest(
                requestID: id, connectionID: "c1", context: nil, receivedAt: Date(), exp: nil, purpose: .signin
            ))
        }
        let clears: [(String, (AppNotifications) -> Void)] = [
            ("wipe", { $0.reset() }), ("cover", { $0.covered() }), ("background", { $0.enteredBackground() }),
        ]
        for (name, clear) in clears {
            let n = AppNotifications()
            n.arrivals.arrived(kind: "connection.authenticate.requested", ref: "a1", itemID: "i1")
            n.arrivals.update(entries: [auth("a1")], mayShow: true) { $0.key }
            #expect(n.arrivals.current != nil, "\(name): shows")
            clear(n)
            #expect(n.arrivals.current == nil, "\(name): what showed is gone")
            n.arrivals.arrived(kind: "connection.authenticate.requested", ref: "a2", itemID: "i2")
            clear(n)
            n.arrivals.update(entries: [auth("a2")], mayShow: true) { $0.key }
            #expect(n.arrivals.current == nil, "\(name): what waited is gone")
        }
    }

    @Test func passiveNotificationsDoNotBannerInTheForeground() {
        #expect(SystemNotificationPoster.presentation(.passive) == [.list])
        #expect(SystemNotificationPoster.presentation(.active) == [.banner, .list, .sound])
    }
}

/// A notification's tap, decided from what holds now (``ShellNotificationsHook/decision(stale:active:inFront:found:waitOver:)``).
@MainActor
struct NotificationTapDecisionTests {
    typealias Decision = ShellNotificationsHook.TapDecision

    @Test func aTapWaitsForTheAppAndTheShellThenForItsItem() {
        let d = ShellNotificationsHook.decision
        #expect(d(true, true, true, true, false) == Decision.drop, "stale: dropped whatever holds")
        #expect(d(false, false, true, true, false) == Decision.later, "the app not active")
        #expect(d(false, true, false, true, false) == Decision.later, "under the app lock or an asked check")
        #expect(d(false, true, true, false, false) == Decision.wait, "the item not in the feed yet")
        #expect(d(false, true, true, true, false) == Decision.open)
        #expect(d(false, true, true, false, true) == Decision.open, "the wait is over: the Notifications screen")
    }
}

/// The shell's live state for a tap: the daily check's gate read with the clock, not on the gate view's tick.
@MainActor
struct NotificationShellOpenTests {
    @Test func aDeadlinePastByTheClockClosesTheShellForATap() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let past = OwnerCheckView(state: .ok, deadline: now.addingTimeInterval(-1))
        let ahead = OwnerCheckView(state: .ok, deadline: now.addingTimeInterval(3_600))
        #expect(AppNotifications.shellOpen(unlocked: true, checkAfterCancel: false, check: ahead, now: now, releaseRequired: false))
        #expect(!AppNotifications.shellOpen(unlocked: true, checkAfterCancel: false, check: past, now: now, releaseRequired: false))
        #expect(!AppNotifications.shellOpen(unlocked: true, checkAfterCancel: true, check: ahead, now: now, releaseRequired: false))
        #expect(!AppNotifications.shellOpen(unlocked: false, checkAfterCancel: false, check: ahead, now: now, releaseRequired: false))
        // With the shell still mounted, a tap then waits: nothing is opened or marked read.
        let inFront = AppNotifications.shellOpen(unlocked: true, checkAfterCancel: false, check: past, now: now, releaseRequired: false)
        #expect(ShellNotificationsHook.decision(stale: false, active: true, inFront: inFront, found: true, waitOver: false) == .later)
    }

    /// While the vault must first move to the current release, only the update is shown: nothing posts and a tap waits.
    @Test func aRequiredUpdateClosesTheShell() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let ahead = OwnerCheckView(state: .ok, deadline: now.addingTimeInterval(3_600))
        #expect(!AppNotifications.shellOpen(unlocked: true, checkAfterCancel: false, check: ahead, now: now, releaseRequired: true))
        #expect(!AppNotifications.mayPost(
            covered: false,
            shellOpen: AppNotifications.shellOpen(unlocked: true, checkAfterCancel: false, check: ahead, now: now, releaseRequired: true)
        ))
    }

    /// What the open vault shows: the gate with the update while behind (also while its release is read again), the gate
    /// with the check while only checking, the shell otherwise.
    @Test func theOpenVaultShowsTheGateTheStartingScreenOrTheShell() {
        #expect(OpenAppScreen.of(behind: true, checking: false) == .releaseGate)
        #expect(OpenAppScreen.of(behind: true, checking: true) == .releaseGate)
        #expect(OpenAppScreen.of(behind: false, checking: true) == .releaseCheck)
        #expect(OpenAppScreen.of(behind: false, checking: false) == .shell)
    }

    /// No feed item notification posts while the app lock covers the app, so no name shows over it.
    @Test func nothingPostsWhileTheAppLockCoversTheApp() {
        #expect(AppNotifications.mayPost(covered: false, shellOpen: true))
        #expect(!AppNotifications.mayPost(covered: true, shellOpen: true))
        #expect(!AppNotifications.mayPost(covered: false, shellOpen: false))
    }

    @Test func withoutTheVaultTheShellIsNotOpen() {
        #expect(!AppNotifications().shellOpen())
    }
}

/// Counts the steps of a wait.
final class SleepCount: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    var count: Int { lock.withLock { n } }
    func add() { lock.withLock { n += 1 } }
}
