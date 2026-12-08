import Foundation
import Observation
import SwiftUI
import Testing
import UIKit
import VettIDData
import VettIDVault
@testable import VettID

/// A request a notification's tap opens settles for a second when the tap had to wait for a cover, and is live otherwise
/// (ANDROID-PLAN §4 "The approvals indicator" 9): what the shell's hook decides for the waiting tap, and what the release gate
/// and the mounted shell tell the notifications.
@MainActor
@Suite(.serialized) struct NotificationTapSettlingTests {
    private var item: FeedItem {
        FeedItem(itemID: "f1", seq: 1, kind: "grant.request", at: "2026-10-19T12:00:00.000Z", status: "active", ref: "g1")
    }

    private func mounted() -> NotificationOpenInbox {
        let taps = NotificationOpenInbox()
        taps.shellMounted = 1
        taps.offer("f1")
        return taps
    }

    private typealias Hook = ShellNotificationsHook

    private func apply(_ d: Hook.TapDecision, _ taps: NotificationOpenInbox, coverUp: Bool) -> Hook.Opening? {
        ShellNotificationsHook.apply(d, taps: taps, item: item, coverUp: coverUp, wait: {})
    }

    /// A tap that met the app lock or a daily check (a cover up while it waits) opens its request settling, once.
    @Test func aTapHeldBackByACoverOpensSettling() {
        let taps = mounted()
        #expect(apply(.later, taps, coverUp: true) == nil)
        #expect(apply(.open, taps, coverUp: false) == .init(item: item, settling: true))
        #expect(taps.itemID == nil && !taps.coverWaited, "taken once")
    }

    /// The banner's View: the announced request's key goes with the tap to the opening, once, and a plain tap carries none.
    @Test func theBannersKeyGoesWithTheTapToTheOpeningOnce() {
        let taps = mounted()
        taps.offer("f1", approvalKey: "auth:a2")
        #expect(apply(.open, taps, coverUp: false) == .init(item: item, settling: false, approvalKey: "auth:a2"))
        #expect(taps.approvalKey == nil, "taken once")
        taps.offer("f1")
        #expect(apply(.open, taps, coverUp: false)?.approvalKey == nil)
        // Dropped, or a stale tap: no key stays for the next one.
        taps.offer("f1", approvalKey: "auth:a2")
        _ = apply(.drop, taps, coverUp: false)
        #expect(taps.approvalKey == nil)
    }

    /// A return from the background with no app lock: nothing to wait for, the request is live.
    @Test func aTapOnAReturnFromTheBackgroundWithNoLockOpensLive() {
        let taps = mounted()
        #expect(apply(.later, taps, coverUp: false) == nil)
        #expect(apply(.open, taps, coverUp: false) == .init(item: item, settling: false))
    }

    @Test func aColdStartTapOpensSettling() {
        let taps = NotificationOpenInbox()
        taps.offer("f1")
        #expect(apply(.open, taps, coverUp: false) == .init(item: item, settling: true), "offered before the shell could open it")
    }

    @Test func aTapWithNothingToWaitForOpensLive() {
        #expect(apply(.open, mounted(), coverUp: false) == .init(item: item, settling: false))
    }

    @Test func aWaitStartsTheItemsWaitAndADropTakesTheTap() {
        let taps = mounted()
        var waited = false
        #expect(ShellNotificationsHook.apply(.wait, taps: taps, item: nil, coverUp: false, wait: { waited = true }) == nil)
        #expect(waited && taps.itemID == "f1")
        #expect(apply(.drop, taps, coverUp: false) == nil)
        #expect(taps.itemID == nil)
    }

    /// Unwired, the lock reads up: a request settles rather than opens live.
    @Test func anUnwiredLockReadsUp() {
        #expect(AppNotifications().lockUp())
    }

    /// The app lock going up over a tap that is waiting marks it; the lock going away does not.
    @Test func theAppLockGoingUpMarksAWaitingTap() {
        let taps = mounted()
        ShellNotificationsHook.coverCameUp(false, taps: taps)
        #expect(!taps.coverWaited)
        ShellNotificationsHook.coverCameUp(true, taps: taps)
        #expect(apply(.open, taps, coverUp: false) == .init(item: item, settling: true), "no decision ran under the cover")
    }

    /// The same for the asked daily check starting over a tap still waiting for its item.
    @Test func theAskedCheckStartingMarksATapWaitingForItsItem() {
        let taps = mounted()
        #expect(apply(.wait, taps, coverUp: false) == nil)
        ShellNotificationsHook.coverCameUp(true, taps: taps)
        #expect(apply(.open, taps, coverUp: false) == .init(item: item, settling: true))
    }

    /// A tap met while "Finish the move" holds the screen (the shell stays mounted, the vault locks and unlocks under it) is
    /// marked and opens settling; with no hold, nothing is marked.
    @Test func aTapDuringTheFinishTheMoveHoldOpensSettling() {
        let n = AppNotifications()
        #expect(n.finishingMove(), "unwired, a hold: a request settles rather than opens live")
        n.finishingMove = { false }
        let taps = mounted()
        ShellNotificationsHook.coverCameUp(n.finishingMove(), taps: taps)
        #expect(apply(.open, taps, coverUp: false) == .init(item: item, settling: false), "nothing to wait for: live")
        n.finishingMove = { true }
        let held = mounted()
        #expect(apply(.later, held, coverUp: false) == nil)
        ShellNotificationsHook.coverCameUp(n.finishingMove(), taps: held)
        #expect(apply(.open, held, coverUp: false) == .init(item: item, settling: true), "it waited for the hold")
    }

    /// The hold of "Finish the move" beginning marks a tap waiting; its end makes the shell decide again, and marks nothing.
    @Test func theMoveHoldMarksAWaitingTapAndItsEndDecidesAgain() {
        let taps = mounted()
        var updates = 0
        ShellNotificationsHook.moveHoldChanged(true, taps: taps, update: { updates += 1 })
        #expect(updates == 0, "nothing is decided under the hold")
        ShellNotificationsHook.moveHoldChanged(false, taps: taps, update: { updates += 1 })
        #expect(updates == 1, "decided again once it is over")
        #expect(apply(.open, taps, coverUp: false) == .init(item: item, settling: true), "marked at the hold's beginning")
        let live = mounted()
        ShellNotificationsHook.moveHoldChanged(false, taps: live, update: {})
        #expect(apply(.open, live, coverUp: false) == .init(item: item, settling: false), "its end alone marks nothing")
    }

    // MARK: Hosted

    private func host(_ view: some View) -> UIWindow {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIHostingController(rootView: view)
        window.isHidden = false
        return window
    }

    @MainActor @Observable final class Shown { var on = true }

    private struct MountedHarness: View {
        let shown: Shown
        let taps: NotificationOpenInbox
        var body: some View {
            if shown.on { Color.clear.modifier(ShellMounted(taps: taps)) }
        }
    }

    /// The mounted shell is counted while it is on screen, and not once it is gone.
    @Test func theShellIsCountedMountedWhileItIsOnScreen() async {
        let taps = NotificationOpenInbox()
        let shown = Shown()
        let window = host(MountedHarness(shown: shown, taps: taps))
        for _ in 0..<200 where taps.shellMounted == 0 { await Task.yield() }
        #expect(taps.shellMounted == 1)
        taps.offer("f1")
        #expect(!taps.coverWaited, "a tap while the shell is up has nothing to wait for")
        shown.on = false
        for _ in 0..<200 where taps.shellMounted != 0 { await Task.yield() }
        #expect(taps.shellMounted == 0)
        taps.offer("f2")
        #expect(taps.coverWaited, "none mounted: the tap waited")
        window.isHidden = true
    }

    /// The release gate tells the shell to mark its path.
    @Test func theReleaseGateMarksThePath() async {
        var marked = 0
        let window = host(Color.clear.modifier(GateCoversShell(notifications: nil) { marked += 1 }))
        for _ in 0..<200 where marked == 0 { await Task.yield() }
        #expect(marked == 1)
        window.isHidden = true
    }
}
