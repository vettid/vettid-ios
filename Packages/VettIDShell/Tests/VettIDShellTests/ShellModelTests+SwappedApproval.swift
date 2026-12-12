import Foundation
import Testing
import VettIDData
import VettIDDataTesting
import VettIDVault
@testable import VettIDShell

/// Which openings of a request's screen are "swapped in" (ANDROID-PLAN §4 "The approvals indicator" 9; vettid-android
/// `ApprovalDetailRoute.swapped`): a notification or the feed opening a request while another request's screen is in front.
/// Every other opening is live at once.
@MainActor
@Suite struct SwappedApprovalTests {
    let repo = FakeVaultRepository(.unlocked)
    var model: ShellModel { ShellModel(account: repo, vault: repo, ownerChecks: repo) }

    @Test func theRoutesDefaultIsNotSwapped() {
        #expect(ShellRoute.approval("grant:g1") == .approval("grant:g1", swapped: false))
        #expect(ShellRoute.approval("grant:g1") != .approval("grant:g1", swapped: true))
    }

    @Test func aTapForAnotherRequestOverARequestScreenOpensSwappedIn() {
        let m = model
        m.path = [.approval("grant:g1")]
        m.openFeedTarget(.approval(key: "grant:g2"))
        #expect(m.path == [.approval("grant:g1"), .approval("grant:g2", swapped: true)])
        // And again over that one: swapped in over a request that was itself swapped in.
        m.openFeedTarget(.approval(key: "grant:g3"))
        #expect(m.path.last == .approval("grant:g3", swapped: true))
    }

    @Test func theSameRequestInFrontStaysAsItIs() {
        let m = model
        m.path = [.approval("grant:g1")]
        m.openFeedTarget(.approval(key: "grant:g1"))
        #expect(m.path == [.approval("grant:g1")])
        m.path = [.approval("grant:g1"), .approval("grant:g2", swapped: true)]
        m.openFeedTarget(.approval(key: "grant:g2"))
        #expect(m.path == [.approval("grant:g1"), .approval("grant:g2", swapped: true)],
                "a screen settling is not made live, nor pushed again")
    }

    @Test func theFeedOpensLiveWithNoRequestInFront() {
        let m = model
        m.openNotifications()
        m.openFeedTarget(.approval(key: "grant:g1"))
        #expect(m.path == [.notifications(archived: false), .approval("grant:g1")])
        // Over a request's screen that is not in front: a conversation over it, then the feed.
        m.path = [.approval("grant:g1"), .conversation("c1")]
        m.openFeedTarget(.approval(key: "grant:g2"))
        #expect(m.path.last == .approval("grant:g2"))
        m.navigate(.messages)
        m.openFeedTarget(.approval(key: "grant:g3"))
        #expect(m.path == [.approval("grant:g3")])
    }

    @Test func aNotificationTapOpensLiveWithNothingInFrontAndSwappedOverARequest() {
        func tap(_ id: String, _ ref: String) -> FeedItem {
            FeedItem(itemID: id, seq: 1, kind: "grant.request", at: "2026-10-19T12:00:00.000Z", status: "active", ref: ref)
        }
        let m = model
        m.openNotified(tap("f1", "g1"))
        #expect(m.path == [.approval("grant:g1")])
        m.openNotified(tap("f2", "g2"))
        #expect(m.path == [.approval("grant:g1"), .approval("grant:g2", swapped: true)])
    }

    /// The banner's View carries the announced ask's key; the batch's feed item names its first ask (VAULT-MESSAGING §10.4.1).
    @Test func aNotificationTapWithTheBannersKeyOpensThatAskNotTheItemsOwn() {
        func batch(_ kind: String, _ ref: String) -> FeedItem {
            FeedItem(itemID: "b1", seq: 1, kind: kind, at: "2026-10-19T12:00:00.000Z", status: "active", ref: ref)
        }
        // A later ask of a same-kind batch.
        let m = model
        m.openNotified(batch("grant.request", "g1"), approvalKey: "grant:g2")
        #expect(m.path == [.approval("grant:g2")])
        // A challenge that joined another kind's batch.
        let n = model
        n.openNotified(batch("grant.request", "g1"), approvalKey: "auth:a1")
        #expect(n.path == [.approval("auth:a1")])
        // The same guards as a tap: settling after a cover, and swapped over a request.
        let k = model
        k.openNotified(batch("grant.request", "g1"), settling: true, approvalKey: "grant:g2")
        #expect(k.path == [.approval("grant:g2", afterCover: true)])
        k.openNotified(batch("grant.request", "g1"), approvalKey: "grant:g3")
        #expect(k.path.last == .approval("grant:g3", swapped: true))
    }

    /// The banner's View for an owed ask with no feed item opens that ask by its key, settling after a cover as a tap does.
    @Test func theBannersKeyWithNoItemOpensThatAsk() {
        let m = model
        m.openNotified(nil, approvalKey: "auth:a2")
        #expect(m.path == [.approval("auth:a2")])
        let k = model
        k.openNotified(nil, settling: true, approvalKey: "auth:a2")
        #expect(k.path == [.approval("auth:a2", afterCover: true)])
    }

    private func swappedRoutes(_ m: ShellModel) -> [ShellRoute] {
        m.path.filter { if case .approval(_, true, _, _) = $0 { true } else { false } }
    }

    @Test func theMarkNeverCarriesToAnotherRequest() {
        let m = model
        m.path = [.approval("grant:g1")]
        m.openFeedTarget(.approval(key: "grant:g2"))
        // The list opens a request (a direct open): live, though a swapped one is in front.
        m.push(.approval("grant:g3"))
        #expect(m.path.last == .approval("grant:g3", swapped: false))
        #expect(swappedRoutes(m) == [.approval("grant:g2", swapped: true)])
    }

    // MARK: Opened as a cover lifts

    private func tap(_ ref: String) -> FeedItem {
        FeedItem(itemID: "f\(ref)", seq: 1, kind: "grant.request", at: "2026-10-19T12:00:00.000Z", status: "active", ref: ref)
    }

    /// The tap waited for the app lock (the shell asks `inFront(appLocked:)` first): once it lifts the request settles.
    @Test func aTapThatWaitedForTheAppLockOpensSettling() {
        let m = model
        #expect(!m.inFront(appLocked: true), "the app lock is up")
        #expect(m.inFront(appLocked: false))
        m.openNotified(tap("g1"), settling: true)
        #expect(m.path == [.approval("grant:g1", afterCover: true)])
    }

    @Test func aTapThatWaitedForTheDailyCheckOpensSettling() {
        let m = model
        m.ownerCheck(holdOff: false)
        #expect(!m.inFront(appLocked: false), "the daily check is up")
        m.ownerCheckDone()
        m.openNotified(tap("g1"), settling: true)
        #expect(m.path == [.approval("grant:g1", afterCover: true)])
        let feed = model
        feed.openFeedTarget(.approval(key: "grant:g2"), settling: true)
        #expect(feed.path == [.approval("grant:g2", afterCover: true)])
        #expect(!feed.path.contains(.approval("grant:g2", swapped: true)), "not marked swapped")
    }

    @Test func aTapWithNothingUpAndNothingInFrontStaysLive() {
        let m = model
        m.openNotified(tap("g1"))
        #expect(m.path == [.approval("grant:g1", swapped: false, afterCover: false)])
    }

    @Test func aListOpenStaysLive() {
        let m = model
        m.push(.approval("grant:g1"))
        #expect(m.path == [.approval("grant:g1", swapped: false)])
    }

    @Test func aSettlingTapForTheRequestAlreadyInFrontChangesNothing() {
        let m = model
        m.path = [.approval("grant:g1")]
        m.openNotified(tap("g1"), settling: true)
        #expect(m.path == [.approval("grant:g1")])
    }

    // MARK: The release gate replaces the shell

    @Test func theGateMarksEveryRequestScreenInThePathAfterACover() {
        let m = model
        m.path = [.approval("grant:g1"), .conversation("c1"), .approval("grant:g2", swapped: true), .alarm]
        m.markApprovalsCovered()
        #expect(m.path == [
            .approval("grant:g1", afterCover: true), .conversation("c1"), .approval("grant:g2", swapped: true, afterCover: true), .alarm,
        ], "keys, swapped marks and order stay; the path is not reset")
        m.markApprovalsCovered()
        #expect(m.path.count == 4)
    }

    // MARK: A request answered while another screen is in front

    @Test func anAnswerLandingWhileAnotherRequestIsInFrontClosesOnlyItsOwnScreen() {
        let m = model
        let a = ShellRoute.approval("grant:g1")
        let b = ShellRoute.approval("grant:g2", swapped: true)
        m.path = [a, b]
        m.close(a)
        #expect(m.path == [b], "B stays in front and A is gone")
        m.path = [.approval("grant:g0"), a, b, .conversation("c1")]
        m.close(a)
        #expect(m.path == [.approval("grant:g0"), b, .conversation("c1")])
    }

    @Test func anAnswerWithItsScreenOnTopPopsIt() {
        let m = model
        let a = ShellRoute.approval("grant:g1")
        m.path = [.approval("grant:g0"), a]
        m.close(a)
        #expect(m.path == [.approval("grant:g0")] && m.revealed == ["grant:g0": 1], "the request revealed settles")
    }

    // MARK: A request that closes itself reveals another request

    @Test func aRequestAnsweredOnTopRevealsTheRequestUnderItSettling() {
        let m = model
        let b = ShellRoute.approval("grant:g2", swapped: true)
        m.path = [.conversation("c1"), .approval("grant:g1"), b]
        m.close(b)
        #expect(m.path == [.conversation("c1"), .approval("grant:g1")], "the path itself is not rewritten")
        #expect(m.revealed == ["grant:g1": 1])
        m.path = [.approval("grant:g0", swapped: true), b]
        m.close(b)
        #expect(m.revealed == ["grant:g1": 1, "grant:g0": 1])
        m.path = [.approval("grant:g1"), b]
        m.close(b)
        #expect(m.revealed["grant:g1"] == 2, "each reveal counts")
    }

    /// Both requests end in one update: the lower one's close, built before, still closes its screen.
    @Test func aCloseBuiltBeforeTheRevealStillClosesItsScreen() {
        let m = model
        let a = ShellRoute.approval("grant:g1")
        let b = ShellRoute.approval("grant:g2", swapped: true)
        m.path = [a, b]
        m.close(b)
        m.close(a)
        #expect(m.path.isEmpty)
    }

    /// Only a request on top that closes reveals what is under it: one closed below a screen reveals nothing.
    @Test func aRequestClosedUnderAnotherRequestCountsNothing() {
        let m = model
        let a = ShellRoute.approval("grant:g1")
        let b = ShellRoute.approval("grant:g2")
        let c = ShellRoute.approval("grant:g3", swapped: true)
        m.path = [a, b, c]
        m.close(b)
        #expect(m.path == [a, c] && m.revealed.isEmpty, "C stays in front, nothing is revealed")
    }

    /// The count a screen settles against is the one when it was pushed, so a request opened afresh later starts live.
    @Test func aRequestsBaseIsTheCountWhenItWasPushed() {
        let m = model
        let a = ShellRoute.approval("grant:g1")
        m.push(a)
        #expect(m.revealedBase["grant:g1"] == 0)
        let b = ShellRoute.approval("grant:g2", swapped: true)
        m.push(b)
        m.close(b)
        #expect(m.revealed == ["grant:g1": 1] && m.revealedBase["grant:g1"] == 0, "the screen under it sees the count grow")
        m.close(a)
        m.push(a)
        #expect(m.revealedBase["grant:g1"] == 1, "opened afresh: starts from the count then")
        m.reset()
        #expect(m.revealed.isEmpty && m.revealedBase.isEmpty && m.path.isEmpty)
    }

    /// The release gate marks the path; a close built before it still finds its route.
    @Test func aCloseInFlightAcrossTheGateStillClosesItsScreen() {
        let m = model
        let a = ShellRoute.approval("grant:g1")
        m.path = [a]
        m.markApprovalsCovered()
        #expect(m.path == [.approval("grant:g1", afterCover: true)])
        m.close(a)
        #expect(m.path.isEmpty)
    }

    /// The exact route is preferred: the lower copy's answer closes the lower copy, not the front one.
    @Test func theExactRouteIsClosedBeforeOneThatOnlyMatchesByKey() {
        let m = model
        let a = ShellRoute.approval("grant:g1")
        let marked = ShellRoute.approval("grant:g1", afterCover: true)
        m.path = [a, .alarm, marked]
        m.close(a)
        #expect(m.path == [.alarm, marked])
        m.path = [marked, .alarm, a]
        m.close(marked)
        #expect(m.path == [.alarm, a])
    }

    /// Two copies differing in `swapped` are two screens: the lower one's close closes the lower one.
    @Test func twoCopiesDifferingInSwappedCloseEachOwn() {
        let m = model
        let lower = ShellRoute.approval("grant:g1", swapped: true)
        let top = ShellRoute.approval("grant:g1")
        m.path = [lower, .alarm, top]
        m.close(lower)
        #expect(m.path == [.alarm, top])
        m.path = [.approval("grant:g1", swapped: true, afterCover: true), .alarm, top]
        m.close(lower)
        #expect(m.path == [.alarm, top], "built before the mark: the lower copy, matched by key and swapped")
    }

    @Test func aRequestAnsweredOnTopRevealingNoRequestChangesNoCount() {
        let m = model
        let a = ShellRoute.approval("grant:g1")
        m.path = [.conversation("c1"), a]
        m.close(a)
        #expect(m.path == [.conversation("c1")] && m.revealed.isEmpty)
        m.path = [.approval("grant:g0"), .alarm, a]
        m.close(a)
        #expect(m.path == [.approval("grant:g0"), .alarm] && m.revealed.isEmpty, "a screen that is not a request is revealed as it was")
        m.path = [a]
        m.close(a)
        #expect(m.path.isEmpty && m.revealed.isEmpty, "the list is revealed live")
    }

    @Test func aRequestUnderAnotherScreenIsNotCountedWhenAnotherOneCloses() {
        let m = model
        let a = ShellRoute.approval("grant:g1")
        m.path = [.approval("grant:g0"), a, .conversation("c1")]
        m.close(a)
        #expect(m.path == [.approval("grant:g0"), .conversation("c1")] && m.revealed.isEmpty, "nothing is revealed")
    }

    @Test func anAnswerForAScreenAlreadyLeftChangesNothing() {
        let m = model
        m.path = [.approval("grant:g2", swapped: true)]
        m.close(.approval("grant:g1"))
        #expect(m.path == [.approval("grant:g2", swapped: true)])
    }

    @Test func backIsStillAPlainPop() {
        let m = model
        m.path = [.approval("grant:g1"), .approval("grant:g2", swapped: true)]
        m.pop()
        #expect(m.path == [.approval("grant:g1")] && m.revealed.isEmpty, "a Back reveals the request live")
    }

    private func pushIDs(_ m: ShellModel) -> [Int] {
        m.path.compactMap { if case .approval(_, _, _, let id) = $0 { id.value } else { nil } }
    }

    /// A tap on a request already open lower in the stack pushes a copy (equal to the first): each copy's close removes that copy.
    @Test func twoIdenticalCopiesOfOneRequestCloseEachOwn() {
        let m = model
        m.push(.approval("grant:g1"))
        m.push(.conversation("c1"))
        m.push(.approval("grant:g1"))
        #expect(m.path[0] == m.path[2], "a copy is an equal route")
        let lower = m.path[0], top = m.path[2]
        let ids = pushIDs(m)
        #expect(ids.count == 2 && ids[0] != ids[1])
        #expect(m.close(lower))
        #expect(m.path == [.conversation("c1"), .approval("grant:g1")] && pushIDs(m) == [ids[1]], "the lower copy went, the top stays")
        #expect(m.revealed.isEmpty, "the top request was not on top of anything revealed")
        #expect(m.close(top) && m.path == [.conversation("c1")])
    }

    /// A second close of a lower copy that is gone changes nothing: the same request's copy on top stays.
    @Test func aSecondCloseOfAGoneLowerCopyChangesNothing() {
        let m = model
        m.push(.approval("grant:g1"))
        m.push(.approval("grant:g2"))
        m.push(.approval("grant:g1"))
        let lower = m.path[0]
        let top = m.path[2]
        #expect(m.close(lower) && m.path.count == 2)
        #expect(!m.close(lower), "that push was closed already")
        #expect(m.path == [.approval("grant:g2"), .approval("grant:g1")] && m.revealed.isEmpty)
        #expect(m.close(top) && m.path == [.approval("grant:g2")] && m.revealed == ["grant:g2": 1], "the copy on top still closes its own")
    }

    /// A fast double tap on a request screen's Close sends its route twice: one screen goes, the one it reveals is counted once,
    /// and the screen under that stays. The first two sub-cases (another request, then the same key not swapped, on top after
    /// the first close) pin `sameScreen`'s key and `swapped` checks; the identical copy pins the closed pushes.
    @Test func aDoubleCloseRemovesOneScreenAndCountsTheRevealOnce() {
        let m = model
        m.push(.approval("grant:g0"))
        m.push(.approval("grant:g1"))
        m.push(.approval("grant:g2", swapped: true))
        let route = m.path[2]
        #expect(m.close(route) && !m.close(route))
        #expect(m.path == [.approval("grant:g0"), .approval("grant:g1")] && m.revealed == ["grant:g1": 1])
        // The screen now on top is the same request, not swapped in: it is another screen.
        m.reset()
        m.push(.approval("grant:g1"))
        m.push(.approval("grant:g1", swapped: true))
        let swapped = m.path[1]
        #expect(m.close(swapped) && !m.close(swapped))
        #expect(m.path == [.approval("grant:g1")] && m.revealed == ["grant:g1": 1])
        // The screen now on top is an identical copy: the push that closed is not closed again.
        m.reset()
        m.push(.approval("grant:g1"))
        m.push(.approval("grant:g1"))
        let copy = m.path[1]
        #expect(m.close(copy) && !m.close(copy))
        #expect(m.path == [.approval("grant:g1")] && m.revealed == ["grant:g1": 1])
    }

    /// A view kept across a pop and push of the same request still carries the old push (P2), whose copy is gone: its close finds
    /// the new copy (P3) by the fallback, and both ids are remembered, so a second close of either changes nothing.
    @Test func aKeptViewsSecondCloseChangesNothingWhetherItCarriesTheOldPushOrTheNew() {
        func setup() -> (ShellModel, [ShellRoute]) {
            let m = model
            m.push(.approval("grant:g1"))
            m.push(.approval("grant:g1"))
            let old = m.path[1]
            m.pop()
            m.push(.approval("grant:g1"))
            return (m, [old, m.path[1]])
        }
        var (m, routes) = setup()
        var old = routes[0]
        #expect(pushIDs(m).count == 2)
        #expect(m.close(old) && pushIDs(m).count == 1, "the fallback closed the new copy")
        #expect(!m.close(old), "the old push is remembered")
        #expect(m.path.count == 1 && m.revealed == ["grant:g1": 1], "the first copy stays, revealed once by the first close")
        (m, routes) = setup()
        old = routes[0]
        let new = routes[1]
        #expect(m.close(old) && m.path.count == 1)
        #expect(!m.close(new), "the copy that was closed in its place is remembered by its own push")
        #expect(m.path.count == 1 && m.revealed == ["grant:g1": 1], "the first copy stays, revealed once")
    }

    /// The closed pushes are bounded: past 256 the one recorded first is forgotten first, whatever its id (here the highest ids
    /// are recorded first, so the lowest are the newest records), the recent ones still refused.
    @Test func theClosedPushesAreBoundedAndTheOldestAreDroppedFirst() {
        let m = model
        for _ in 0..<259 { m.push(.approval("grant:g1")) }
        let routes = m.path
        // Close every copy but the first, highest push first: 258 records, so the two recorded first (the highest ids) go.
        for route in routes.dropFirst().reversed() { #expect(m.close(route)) }
        #expect(m.path == [routes[0]])
        #expect(!m.close(routes[1]), "the lowest closed id was recorded last: still remembered")
        #expect(m.path.count == 1)
        #expect(m.close(routes[258]) && m.path.isEmpty, "the first recorded was forgotten: its close finds the copy on top")
    }

    /// A close of a push that was closed, when the same screen was pushed again since (a view the stack kept across the pop and
    /// push still carries the old push), closes the new copy through the fallback; a second close changes nothing.
    @Test func aClosedPushIsForgottenWhenItsScreenIsPushedAgain() {
        let m = model
        m.push(.approval("grant:g0"))
        m.push(.approval("grant:g1"))
        let old = m.path[1]
        let oldID = pushIDs(m)[1]
        #expect(m.close(old) && m.path.count == 1)
        m.push(.approval("grant:g1"))
        #expect(m.path.count == 2 && pushIDs(m)[1] != oldID, "a new copy with its own push")
        #expect(m.close(old), "the same screen was pushed again: the kept view's Close works")
        #expect(m.path == [.approval("grant:g0")] && m.revealed == ["grant:g0": 2], "each close revealed g0 once")
        #expect(!m.close(old), "now closed again")
        #expect(m.path == [.approval("grant:g0")] && m.revealed == ["grant:g0": 2])
    }

    /// Pushing another screen (another request, or the same one swapped in) forgets no closed push.
    @Test func pushingADifferentScreenForgetsNoClosedPush() {
        let m = model
        m.push(.approval("grant:g1"))
        m.push(.approval("grant:g1"))
        let old = m.path[0]
        #expect(m.close(old) && m.path.count == 1)
        m.push(.approval("grant:g2"))
        m.push(.approval("grant:g1", swapped: true))
        m.pop()
        m.pop()
        // The copy of g1 is on top again, so a close that is not refused would remove it by the fallback.
        #expect(!m.close(old), "g2 and the swapped g1 are other screens: the close is still remembered")
        #expect(m.path.count == 1 && m.revealed.isEmpty)
    }

    @Test func aResetForgetsTheClosedPushes() {
        let m = model
        m.push(.approval("grant:g1"))
        let a = m.path[0]
        #expect(m.close(a))
        m.reset()
        m.path = [a]
        #expect(m.close(a), "a new session: the route is found by its own push again")
    }

    /// A second close of a screen that is gone removes nothing, and counts nothing.
    @Test func aSecondCloseOfAScreenThatIsGoneChangesNothing() {
        let m = model
        m.push(.approval("grant:g0"))
        m.push(.approval("grant:g1"))
        m.push(.approval("grant:g2", swapped: true))
        let a = m.path[2]
        #expect(m.close(a))
        #expect(m.path == [.approval("grant:g0"), .approval("grant:g1")] && m.revealed == ["grant:g1": 1])
        #expect(!m.close(a))
        #expect(m.path == [.approval("grant:g0"), .approval("grant:g1")] && m.revealed == ["grant:g1": 1], "nothing else was closed")
    }

    /// A view kept across a pop and push of the same request carries the old push, which was never closed: the same screen on
    /// top is closed, and counted.
    @Test func aStalePushIdClosesTheSameScreenOnTop() {
        let m = model
        m.push(.approval("grant:g0"))
        m.push(.approval("grant:g1"))
        let old = m.path[1]
        guard case .approval(_, _, _, let oldID) = old else { return }
        m.pop()
        m.push(.approval("grant:g1"))
        #expect(pushIDs(m).last != oldID.value, "the new copy has another push")
        #expect(m.close(old))
        #expect(m.path == [.approval("grant:g0")] && m.revealed == ["grant:g0": 1], "removed and counted as a top close")
    }

    @Test func aDifferentScreenOnTopIsNeverClosedInItsPlace() {
        let m = model
        m.push(.approval("grant:g1"))
        let a = m.path[0]
        m.pop()
        m.push(.approval("grant:g2"))
        #expect(!m.close(a))
        #expect(m.path == [.approval("grant:g2")] && m.revealed.isEmpty)
    }

    /// The release gate marks the copies as opened after a cover; a close built before still finds its own copy.
    @Test func aPushedCopyIsFoundAfterTheGateMarkedIt() {
        let m = model
        m.push(.approval("grant:g1"))
        m.push(.alarm)
        m.push(.approval("grant:g1"))
        let lower = m.path[0]
        m.markApprovalsCovered()
        #expect(m.close(lower))
        #expect(m.path == [.alarm, .approval("grant:g1", afterCover: true)])
    }

    @Test func closeSaysWhetherItRemovedAnything() {
        let m = model
        let a = ShellRoute.approval("grant:g1")
        m.path = [a, .alarm]
        #expect(m.close(a))
        #expect(!m.close(a), "gone already")
        #expect(!m.close(.approval("grant:g9")))
        #expect(m.close(.alarm) && m.path.isEmpty)
    }
}
