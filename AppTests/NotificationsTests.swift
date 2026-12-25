import Foundation
import Testing
import UIKit
import UserNotifications
@testable import VettID
import VettIDApprovals
@testable import VettIDData
import VettIDNotify
import VettIDOnboarding
import VettIDVault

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

    /// The notifications with nothing holding a request back, nothing presented over the shell, and every notification taken
    /// as posted (unwired, a request is held back, a sheet is taken as up, and nothing is posted, so that no banner shows).
    static func live() -> AppNotifications {
        let n = AppNotifications()
        n.requestBlocked = { false }
        n.presentedOver = { false }
        n.posting = { _ in 1 }
        return n
    }

    @MainActor final class Posting { var value = 1 }

    /// A request's notification replaced in place while its presentation waits: the old one's answer is none, and the
    /// replacement is not removed for it.
    @Test func aReplacementDuringTheWaitIsNotAnsweredForTheOldOne() async {
        let n = Self.live()
        let current = Posting()
        n.posting = { _ in current.value }
        let mark = RequestMark(kind: "connection.authenticate.requested", ref: "a1", connectionID: "c1")
        let task = Task { await n.present(mark, id: "i1", level: .timeSensitive, posting: 1) }
        for _ in 0..<200 { await Task.yield() }
        current.value = 2
        n.arrivals.choices.choose("auth:a1", .inApp)
        #expect(await task.value == [])
    }

    /// A request's notification whose `willPresent` comes after it was replaced in place: it carries the old posting, and is
    /// answered with none, and the replacement is not removed for it.
    @Test func aReplacementBeforeTheCallbackIsNotAnsweredForTheOldOne() async {
        let n = Self.live()
        n.posting = { _ in 2 }
        n.arrivals.choices.choose("auth:a1", .inApp)
        let mark = RequestMark(kind: "connection.authenticate.requested", ref: "a1", connectionID: "c1")
        #expect(await n.present(mark, id: "i1", level: .timeSensitive, posting: 1) == [])
        #expect(await n.present(mark, id: "i1", level: .timeSensitive, posting: 2) == [.list, .sound])
    }

    /// A request's notification that is no longer posted as it is answered (its item read or the feed cleared), answered at
    /// once by a choice already made: none.
    @Test func aNotificationNoLongerPostedGetsNone() async {
        let n = Self.live()
        n.posting = { _ in nil }
        n.arrivals.choices.choose("auth:a1", .inApp)
        let mark = RequestMark(kind: "connection.authenticate.requested", ref: "a1", connectionID: "c1")
        #expect(await n.present(mark, id: "i1", level: .timeSensitive, posting: 1) == [])
    }

    /// The extension's notification of a request whose item is read on another device during its wait: it goes (the item left the
    /// unread state, so no banner names it), where one still unread is answered by the choice made.
    @Test(arguments: [true, false]) func theExtensionsRequestReadDuringItsWaitGoes(_ read: Bool) async {
        let n = Self.live()
        let notifier = FeedNotifier(
            poster: QuietPoster(), previews: { .names }, open: { true }, visible: { nil }, allowed: { true },
            names: { FeedNames() }, messageText: { _, _ in nil }, refreshVotes: { true }, voteListWait: .milliseconds(10)
        )
        n.notifier = notifier
        let kind = "connection.authenticate.requested"
        let item = { (status: String) in
            FeedItem(itemID: "i1", seq: 1, kind: kind, at: "2026-10-09T12:00:00Z", status: status, connectionID: "c1", ref: "a1")
        }
        notifier.itemsChanged([item("active")])
        let mark = RequestMark(kind: kind, ref: "a1", connectionID: "c1")
        let task = Task { await n.present(mark, id: "i1", level: .timeSensitive, posting: nil, extern: "sys-1") }
        for _ in 0..<200 { await Task.yield() }
        if read { notifier.itemsChanged([item("read")]) }
        n.arrivals.choices.choose("auth:a1", .inApp)
        #expect(await task.value == (read ? [] : [.list, .sound]))
    }

    /// Unwired, nothing shows: the vault is taken as locked.
    @Test func unwiredNoInAppBannerShows() {
        let n = AppNotifications()
        n.presentedOver = { false }
        n.arrivals.arrived(kind: "connection.authenticate.requested", ref: "a1", itemID: "i1")
        n.arrivals.update(entries: [Self.signIn("a1")], mayShow: true) { $0.key }
        #expect(n.arrivals.current == nil)
    }

    static func signIn(_ id: String) -> PendingApproval {
        .authentication(AuthenticationRequest(
            requestID: id, connectionID: "c1", context: nil, receivedAt: Date(), exp: nil, purpose: .signin
        ))
    }

    /// A sheet, a full-screen cover or an alert over the shell (any of the app's, not only the account's): the request gets
    /// no in-app banner and its notification the usual options, its system banner (IOS-PLAN §4.12, "the banner unable to
    /// show in the front window").
    @Test func withASheetUpARequestsNotificationGetsItsSystemBanner() async {
        let n = Self.live()
        n.presentedOver = { true }
        n.arrivals.arrived(kind: "connection.authenticate.requested", ref: "a1", itemID: "i1")
        n.arrivals.update(entries: [Self.signIn("a1")], mayShow: true) { $0.key }
        #expect(n.arrivals.current == nil)
        let mark = RequestMark(kind: "connection.authenticate.requested", ref: "a1", connectionID: "c1")
        #expect(await n.present(mark, id: "i1", level: .timeSensitive, posting: 1) == [.banner, .list, .sound])
    }

    /// What counts as presented over the shell: a view controller presented from the root of a window at the normal level.
    /// The app lock's and the privacy shield's windows stand above it and are not the shell's.
    @Test func aViewControllerPresentedOverTheAppsWindowCounts() {
        final class Presenting: UIViewController {
            let over = UIViewController()
            override var presentedViewController: UIViewController? { over }
        }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIViewController()
        #expect(!AppNotifications.presented(over: [window]))
        window.rootViewController = Presenting()
        #expect(AppNotifications.presented(over: [window]))
        window.windowLevel = .alert + 0.5
        #expect(!AppNotifications.presented(over: [window]))
    }

    /// One banner per request (IOS-PLAN 0.1.95 §4.12): the request the in-app banner is for gets its sound and the list only;
    /// another gets its banner; one held back gets nothing.
    @Test func aRequestTheInAppBannerIsForGetsItsSoundAndTheListOnly() async {
        let n = Self.live()
        let request = PendingApproval.authentication(AuthenticationRequest(
            requestID: "a1", connectionID: "c1", context: nil, receivedAt: Date(), exp: nil, purpose: .signin
        ))
        n.arrivals.arrived(kind: "connection.authenticate.requested", ref: "a1", itemID: "i1")
        n.arrivals.update(entries: [request], mayShow: true) { $0.key }
        #expect(n.arrivals.current != nil)
        let mark = RequestMark(kind: "connection.authenticate.requested", ref: "a1", connectionID: "c1")
        #expect(await n.present(mark, id: "i1", level: .timeSensitive, posting: 1) == [.list, .sound])
        let other = RequestMark(kind: "connection.authenticate.requested", ref: "a2", connectionID: "c1")
        n.arrivals.choices.choose("auth:a2", .system)
        #expect(await n.present(other, id: "i2", level: .timeSensitive, posting: 1) == [.banner, .list, .sound])
        // The residual (one of the tests `OneBannerPerRequestTests` names): the other request's system banner may cover
        // View, and the first keeps its banner, its place in the open list and its options.
        #expect(n.arrivals.current?.arrival.key == "auth:a1" && n.arrivals.choices.isOpen("auth:a1"))
        #expect(await n.present(mark, id: "i1", level: .timeSensitive, posting: 1) == [.list, .sound])
        n.requestBlocked = { true }
        #expect(await n.present(mark, id: "i1", level: .timeSensitive, posting: 1) == [])
    }

    /// IOS-PLAN 0.1.95 §4.12: a batch's later ask is judged by its own ask, not by its batch item's `ref` (the first ask's,
    /// which got the system banner here, its notification showing it). New, it gets the sound and the list only, its in-app banner showing; updated in
    /// place, the list only, with no sound.
    @Test func aBatchsLaterAskIsJudgedByItsOwnAsk() async {
        let n = Self.live()
        let kind = "connection.authenticate.requested"
        let t = Date()
        let ask = { (id: String) in
            PendingApproval.authentication(AuthenticationRequest(
                requestID: id, connectionID: "c1", context: nil, receivedAt: t, exp: nil, purpose: .signin
            ))
        }
        let batch = { (count: Int?) in [ArrivalFeedItem(itemID: "batch-1", kind: kind, connectionID: "c1", count: count)] }
        let first = RequestMark(kind: kind, ref: "a1", connectionID: "c1")
        n.arrivals.itemsChanged(batch(nil))
        n.arrivals.arrived(kind: kind, ref: "a1", itemID: "batch-1")
        n.arrivals.update(entries: [ask("a1")], mayShow: false) { $0.key }
        #expect(await n.present(first, id: "batch-1", level: .timeSensitive, posting: 1) == [.banner, .list, .sound])
        n.arrivals.update(entries: [ask("a1")], mayShow: true) { $0.key }
        n.arrivals.itemsChanged(batch(2))
        n.arrivals.update(entries: [ask("a1"), ask("a2")], mayShow: true) { $0.key }
        #expect(n.arrivals.current?.arrival.key == "auth:a2")
        let later = RequestMark(kind: kind, ref: "a1", connectionID: "c1", laterAsk: 2)
        #expect(await n.present(later, id: "batch-1", level: .timeSensitive, posting: 1) == [.list, .sound])
        #expect(await n.present(later, id: "batch-1", level: .passive, posting: 1) == [.list])
        #expect(await n.present(first, id: "batch-1", level: .timeSensitive, posting: 1) == [.banner, .list, .sound])
    }

    /// Posts nothing, and takes every notification.
    final class QuietPoster: NotificationPoster {
        func post(_ n: LocalNotification, added: @escaping @MainActor (Bool) -> Void) { added(true) }
        func remove(_ ids: [String]) {}
        func removeLeftovers() {}
        func removeExtensionCopies(ofItems itemIDs: Set<String>) {}
        func removeExtensionSummaries(of categories: Set<NotifyCategory>) {}
    }

    /// The screen in front, as the notifier reads it.
    final class Screen { var visible: NotifyVisible? }

    /// IOS-PLAN 0.1.96 §4.12: a passed check's replay skipped (the Notifications list in front) leaves the ask's earlier
    /// posting, whose handoff is over; nothing waits for it, so another owed ask shows at once.
    @Test func aSkippedReplayHoldsNoOwedAsk() {
        let n = Self.live()
        let screen = Screen()
        let notifier = FeedNotifier(
            poster: QuietPoster(), previews: { .names }, open: { true }, visible: { screen.visible }, allowed: { true },
            names: { FeedNames() }, messageText: { _, _ in nil }, refreshVotes: { true }, voteListWait: .milliseconds(10)
        )
        let kind = "connection.authenticate.requested"
        let old = FeedItem(itemID: "i1", seq: 1, kind: kind, at: "2026-10-09T12:00:00Z", status: "active", connectionID: "c1", ref: "a1")
        notifier.arrived(old)
        #expect(notifier.posting("i1") != nil, "posted earlier")
        let ask = { (id: String) in
            PendingApproval.authentication(AuthenticationRequest(
                requestID: id, connectionID: "c1", context: nil, receivedAt: Date(), exp: nil, purpose: .signin
            ))
        }
        // Owed: it arrived while no banner could show.
        n.arrivals.arrived(kind: kind, ref: "b1", itemID: "i2")
        n.arrivals.update(entries: [ask("a1"), ask("b1")], mayShow: false) { $0.key }
        screen.visible = .notifications
        n.replay(old, notifier)
        n.arrivals.update(entries: [ask("a1"), ask("b1")], mayShow: true) { $0.key }
        #expect(n.arrivals.current?.arrival.key == "auth:b1", "nothing waits for the skipped replay")
    }

    @Test func eachAnswerHasItsOptions() {
        #expect(AppNotifications.options(.inApp, level: .timeSensitive) == [.list, .sound])
        #expect(AppNotifications.options(.usual, level: .active) == [.banner, .list, .sound])
        #expect(AppNotifications.options(.usual, level: .passive) == [.list])
        #expect(AppNotifications.options(.remove, level: .active) == [])
    }

    /// View on the app's banner reaches the notification inbox with the banner's key, which the shell's tap then opens.
    @Test func viewOnTheAppsBannerOffersTheRequestsKeyToTheTapInbox() async {
        let n = Self.live()
        let request = PendingApproval.authentication(AuthenticationRequest(
            requestID: "a2", connectionID: "c1", context: nil, receivedAt: Date(), exp: nil, purpose: .signin
        ))
        n.arrivals.arrived(kind: "connection.authenticate.requested", ref: "a2", itemID: "batch-1")
        n.arrivals.update(entries: [request], mayShow: true) { $0.key }
        for _ in 0..<200 where !n.arrivals.armed { try? await Task.sleep(for: .milliseconds(20)) }
        n.arrivals.view()
        #expect(n.taps.itemID == "batch-1" && n.taps.approvalKey == "auth:a2")
        n.reset()
        #expect(n.taps.approvalKey == nil)
    }

    /// Only banners switched on let a notification alert (a sound alone does not show a banner for VoiceOver).
    @Test func onlyEnabledBannersCountAsAlerting() {
        #expect(AppNotifications.alerts(.enabled, style: .banner) && AppNotifications.alerts(.enabled, style: .alert))
        #expect(!AppNotifications.alerts(.disabled, style: .banner) && !AppNotifications.alerts(.notSupported, style: .banner))
        // Banners off: the style is none while the setting stays on (Lock Screen or Notification Center).
        #expect(!AppNotifications.alerts(.enabled, style: .none))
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
            let n = Self.live()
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

    /// An ask due its in-app banner stays due through the app lock's cover and the list dropped under it, and shows once the
    /// list is back with it; a wipe forgets it.
    @Test func theCoverKeepsAnAskDueAndAWipeForgetsIt() {
        let a1 = PendingApproval.authentication(AuthenticationRequest(
            requestID: "a1", connectionID: "c1", context: nil, receivedAt: Date(), exp: nil, purpose: .signin
        ))
        for wipe in [false, true] {
            let n = Self.live()
            n.arrivals.arrived(kind: "connection.authenticate.requested", ref: "a1", itemID: "i1")
            n.arrivals.update(entries: [a1], mayShow: false) { $0.key }
            #expect(n.arrivals.current == nil, "on the list")
            n.covered()
            if wipe { n.reset() }
            n.arrivals.update(entries: [], mayShow: true, forgets: 1, loaded: false) { $0.key }
            n.arrivals.update(entries: [a1], mayShow: true, forgets: 1) { $0.key }
            #expect((n.arrivals.current?.arrival.key == "auth:a1") == !wipe, "wipe \(wipe)")
        }
    }

    /// The feed's clear: a hold keeps what is owed its in-app banner; a vault lock and a wipe clear it (IOS-PLAN 0.1.96
    /// §4.12).
    @Test func aHoldKeepsWhatIsOwedAndAVaultLockOrAWipeClearsIt() {
        let a1 = PendingApproval.authentication(AuthenticationRequest(
            requestID: "a1", connectionID: "c1", context: nil, receivedAt: Date(), exp: nil, purpose: .signin
        ))
        for reason in [FeedClearReason.hold, .lock, .wipe] {
            let n = Self.live()
            n.arrivals.arrived(kind: "connection.authenticate.requested", ref: "a1", itemID: "i1")
            n.arrivals.update(entries: [a1], mayShow: false) { $0.key }
            n.feedCleared(reason)
            n.arrivals.update(entries: [], mayShow: true, forgets: 1, loaded: false) { $0.key }
            n.arrivals.update(entries: [a1], mayShow: true, forgets: 1) { $0.key }
            #expect((n.arrivals.current?.arrival.key == "auth:a1") == (reason == .hold), "\(reason)")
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
