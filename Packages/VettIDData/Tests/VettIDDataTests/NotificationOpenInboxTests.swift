import Testing
@testable import VettIDData

/// A tapped notification's item waits in the inbox until the shell takes it; a wait for the item only ends, it never
/// takes the tap (the shell decides again, with what is in front then).
@MainActor
struct NotificationOpenInboxTests {
    @Test func oneWaitPerTapAndItsEndAsksForANewDecision() throws {
        let taps = NotificationOpenInbox()
        #expect(taps.startWaiting() == nil, "nothing tapped")
        taps.offer("f1")
        let token = try #require(taps.startWaiting())
        #expect(taps.startWaiting() == nil && taps.isWaiting(token), "one wait")
        taps.waitEnded(token)
        #expect(taps.itemID == "f1" && taps.waitOver && !taps.isWaiting(token), "the tap stays until the shell takes it")
        #expect(taps.startWaiting() == nil, "no second wait once it is over")
        taps.consume()
        #expect(taps.itemID == nil && !taps.waitOver)
    }

    /// The in-app banner's View for an owed ask with no feed item: it opens by its key alone; a tap or a View with an item
    /// is not key-only.
    @Test func aViewWithNoItemIsKeyOnly() {
        let taps = NotificationOpenInbox()
        taps.offer("", approvalKey: "auth:a2")
        #expect(taps.keyOnly && taps.approvalKey == "auth:a2")
        taps.offer("f1", approvalKey: "auth:a2")
        #expect(!taps.keyOnly)
        taps.consume()
        taps.offer("")
        #expect(!taps.keyOnly, "no key")
    }

    // A tap that had to wait for a screen to go away is marked, and the request it opens settles for a second.

    private func mounted() -> NotificationOpenInbox {
        let taps = NotificationOpenInbox()
        taps.shellMounted = 1
        return taps
    }

    @Test func aTapMeetingTheAppLockIsMarked() {
        let taps = mounted()
        taps.offer("f1")
        #expect(!taps.coverWaited, "the shell is in front: nothing to wait for")
        taps.noteCoverWait()
        #expect(taps.coverWaited)
    }

    @Test func aTapMeetingTheDailyCheckIsMarkedEvenWhenTheShellStaysMounted() {
        let taps = mounted()
        taps.offer("f1")
        taps.rearm()
        #expect(taps.coverWaited, "the check took the shell's place: the tap waits for it")
    }

    @Test func aTapWhileTheVaultIsLockedIsMarked() {
        let taps = NotificationOpenInbox()
        taps.shellMounted = 0
        taps.offer("f1")
        #expect(taps.coverWaited, "no shell on the unlock screen")
    }

    @Test func aColdStartTapIsMarked() {
        let taps = NotificationOpenInbox()
        taps.offer("f1")
        #expect(taps.coverWaited, "the tap came before the shell could open it")
    }

    @Test func aTapWhileTheReleaseGateIsUpIsMarked() {
        let taps = mounted()
        taps.offer("f0")
        taps.consume()
        taps.shellMounted = 0
        taps.offer("f1")
        #expect(taps.coverWaited, "the gate takes the shell's place")
    }

    @Test func aLiveTapAndAFeedItemWaitAreNotMarked() throws {
        let taps = mounted()
        taps.offer("f1")
        let token = try #require(taps.startWaiting())
        taps.waitEnded(token)
        #expect(!taps.coverWaited, "a wait for the feed item is no screen going away")
    }

    @Test func theMarkIsTakenOnceAndNotKeptForTheNextTap() {
        let taps = mounted()
        taps.offer("f1")
        taps.noteCoverWait()
        taps.noteCoverWait()
        taps.offer("f1")
        #expect(taps.coverWaited, "the same tap again keeps it")
        taps.offer("f2")
        #expect(!taps.coverWaited, "another tap starts over")
        taps.noteCoverWait()
        taps.consume()
        #expect(!taps.coverWaited && taps.itemID == nil)
        taps.noteCoverWait()
        #expect(!taps.coverWaited, "nothing tapped")
    }

    @Test func anotherTapReplacesTheWaitAndTheOldWaitsEndIsIgnored() throws {
        let taps = NotificationOpenInbox()
        taps.offer("f1")
        let old = try #require(taps.startWaiting())
        taps.offer("f2")
        #expect(!taps.isWaiting(old))
        taps.waitEnded(old)
        #expect(taps.itemID == "f2" && !taps.waitOver)
        let new = try #require(taps.startWaiting())
        taps.waitEnded(new)
        #expect(taps.waitOver)
    }

    @Test func theSameItemTappedAgainKeepsItsWait() throws {
        let taps = NotificationOpenInbox()
        taps.offer("f1")
        let token = try #require(taps.startWaiting())
        taps.offer("f1")
        taps.waitEnded(token)
        #expect(taps.waitOver)
    }

    @Test func aWaitEndedAfterTheTapWasTakenChangesNothing() throws {
        let taps = NotificationOpenInbox()
        taps.offer("f1")
        let token = try #require(taps.startWaiting())
        taps.consume()
        taps.waitEnded(token)
        #expect(taps.itemID == nil && !taps.waitOver)
    }

    /// The shell left and came back while the first wait still runs: only the new wait's end counts.
    @Test func aShellThatLeftWaitsAgainAndTheEarlierWaitCannotEndIt() throws {
        let taps = NotificationOpenInbox()
        taps.offer("f1")
        let first = try #require(taps.startWaiting())
        taps.rearm()
        let second = try #require(taps.startWaiting())
        #expect(!taps.isWaiting(first) && taps.isWaiting(second))
        taps.waitEnded(first)
        #expect(taps.itemID == "f1" && !taps.waitOver, "the earlier wait's end is ignored")
        taps.waitEnded(second)
        #expect(taps.waitOver)
    }

    /// The banner's View offers a request's key with the item; a tap offers none, and consuming forgets it.
    @Test func anApprovalKeyIsKeptWithTheOfferAndForgottenByTheNextOfferAndByConsume() {
        let taps = NotificationOpenInbox()
        taps.offer("f1", approvalKey: "auth:a2")
        #expect(taps.itemID == "f1" && taps.approvalKey == "auth:a2")
        // The same item again with another key, or with none (a tap on its notification): the latest offer's.
        taps.offer("f1", approvalKey: "auth:a3")
        #expect(taps.approvalKey == "auth:a3")
        taps.offer("f1")
        #expect(taps.approvalKey == nil)
        taps.offer("f2", approvalKey: "auth:a4")
        taps.rearm()
        #expect(taps.approvalKey == "auth:a4", "a tap waiting keeps its key when the shell comes back")
        taps.consume()
        #expect(taps.itemID == nil && taps.approvalKey == nil)
    }
}
