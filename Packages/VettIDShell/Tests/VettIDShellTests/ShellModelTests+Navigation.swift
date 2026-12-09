import Foundation
import Testing
import VettIDConnections
import VettIDData
import VettIDDataTesting
import VettIDOnboarding
import VettIDVault
@testable import VettIDShell

/// Where the member is in the shell: the drawer's navigation, the asked owner check, the lock from the avatar sheet.
/// Mirrors vettid-android `AppShell`'s behaviour.
@MainActor
@Suite struct ShellNavigationTests {
    let repo = FakeVaultRepository(.unlocked)
    var model: ShellModel { ShellModel(account: repo, vault: repo, ownerChecks: repo) }

    /// The vault locks while the daily check covers the shell: nothing is covered after the reset.
    @Test func aResetEndsTheCheckCovering() {
        let m = model
        m.checkCovers = true
        #expect(!m.inFront(appLocked: false))
        m.reset()
        #expect(!m.checkCovers)
        #expect(m.inFront(appLocked: false))
    }

    /// (ANDROID-PLAN 0.1.124) An asked check that is out holds a due check back only while it is up: it is no longer out
    /// once done or cancelled, once the gated check took the shell's place, and after a reset.
    @Test func anAskedCheckIsNoLongerOutOnceItEnds() {
        let m = model
        for end in [{ m.ownerCheckDone() }, { m.shown() }, { m.reset() }] {
            m.ownerCheck(holdOff: false)
            m.askedCheck(out: true, message: nil)
            end()
            #expect(!m.askedOut && m.asked == nil)
        }
    }

    /// A failure is carried only shortly after its answer (on the monotonic clock), and only the check's own answers: never
    /// a backoff's line (its wait is carried instead) nor a failure (it may be the member's Lock vault's).
    @Test func aCarriedFailureIsRecentAndNeverABackoff() {
        let m = model
        let at = ContinuousClock.now
        m.askedCheck(out: false, message: .badPin(checksLeft: 8), now: at)
        #expect(m.carriedFailure(now: at.advanced(by: ShellModel.carriedFailureLife)) == .badPin(checksLeft: 8))
        #expect(m.carriedFailure(now: at.advanced(by: ShellModel.carriedFailureLife + .seconds(1))) == nil)
        m.askedCheck(out: false, message: .backoff, now: at)
        #expect(m.carriedFailure(now: at) == nil)
        // A failure may be the member's Lock vault's: not carried.
        m.askedCheck(out: false, message: .failed(.network, code: nil), now: at)
        #expect(m.carriedFailure(now: at) == nil)
        m.askedCheck(out: false, message: .maybeCounted(atLeast: 3), now: at)
        #expect(m.carriedFailure(now: at) == .maybeCounted(atLeast: 3))
    }

    /// The seconds the gated check would show at [now] of the carried deadline (0: none).
    private func left(_ m: ShellModel, _ now: ContinuousClock.Instant) -> Int64 {
        m.carriedDeadline(now: now)?.remaining(now: now) ?? 0
    }

    /// (chosen; not in the spec) The asked check's backoff is carried to the gated check that takes its place, as the same
    /// deadline on the monotonic clock: the gated one counts down what is left (shown rounded up), not from zero; told again
    /// while it runs, the deadline stays; a new check out, the end of the asked check or a reset drop it.
    @Test func anAskedChecksBackoffIsCarriedToTheSameMoment() {
        let m = model
        let at = ContinuousClock.now
        m.ownerCheck(holdOff: false)
        m.askedCheck(out: true, message: nil, now: at)
        m.askedCheck(out: false, message: .backoff, wait: 30, now: at)
        #expect(left(m, at) == 30)
        #expect(left(m, at.advanced(by: .milliseconds(10_500))) == 20, "what is left, rounded up")
        m.askedCheck(out: false, message: .backoff, wait: 25, now: at.advanced(by: .seconds(5)))
        #expect(left(m, at.advanced(by: .seconds(10))) == 20, "told again: the same moment")
        #expect(left(m, at.advanced(by: .seconds(30))) == 0, "over")
        m.shown()
        m.askedCheckGone()
        #expect(left(m, at.advanced(by: .seconds(1))) == 29, "kept for the gated check")
        m.gatedCheckDone()
        #expect(left(m, at) == 0)
        let ends: [() -> Void] = [
            { m.ownerCheck(holdOff: true) }, { m.ownerCheckDone() }, { m.reset() }, { m.askedCheck(out: true, message: nil) },
        ]
        for end in ends {
            m.askedCheck(out: false, message: .backoff, wait: 30)
            end()
            #expect(m.carriedDeadline() == nil)
        }
    }

    /// The asked check's failure stays for the gated check that takes its place (its screen going says nothing), and goes
    /// once that one passed, with a new asked check, when the asked one is closed, and after a reset.
    @Test func anAskedChecksFailureIsKeptForTheGatedCheck() {
        let m = model
        let wrong = OwnerCheckMessage.badPin(checksLeft: 8)
        m.ownerCheck(holdOff: false)
        m.askedCheck(out: true, message: nil)
        m.askedCheck(out: false, message: wrong)
        m.shown()
        m.askedCheckGone()
        #expect(m.askedFailure == wrong && !m.askedOut)
        m.gatedCheckDone()
        #expect(m.askedFailure == nil)
        let ends: [() -> Void] = [
            { m.ownerCheck(holdOff: true) }, { m.ownerCheckDone() }, { m.reset() }, { m.askedCheck(out: true, message: nil) },
            // The member typed again: the line went.
            { m.askedCheck(out: false, message: nil) },
        ]
        for end in ends {
            m.askedCheck(out: false, message: wrong)
            end()
            #expect(m.askedFailure == nil)
        }
    }

    /// A vote opens by the pair, once, over the Votes list; a service's votes over its page.
    @Test func aVoteOpensByThePairOnce() {
        let m = model
        m.navigate(.votes)
        m.openVote("c1", "p1")
        m.openVote("c1", "p1")
        m.openVote("c2", "p1")
        #expect(m.path == [.vote(connectionID: "c1", proposalID: "p1"), .vote(connectionID: "c2", proposalID: "p1")])
        m.navigate(.messages)
        m.openConnectionVotes("c1")
        m.openConnectionVotes("c1")
        #expect(m.path == [.connectionVotes("c1")])
    }

    /// One copy of each top-level screen: a drawer destination drops what was pushed and closes the drawer; Settings'
    /// back arrow returns to the start.
    @Test func theDrawerNavigates() {
        let m = model
        #expect(m.destination == .messages)
        m.navigate(.settings)
        m.push(.vaultStatus)
        m.push(.attestation)
        m.pop()
        #expect(m.path == [.vaultStatus])
        m.drawerOpen = true
        m.navigate(.history)
        #expect(m.destination == .history && m.path.isEmpty && !m.drawerOpen)
        m.navigate(.settings)
        m.back()
        #expect(m.destination == .messages)
        m.pop()
        #expect(m.path.isEmpty)
    }

    /// "Change name" and "Shared profile" from the avatar sheet close it and open over the current screen (VAULT-MESSAGING
    /// §10.8); the shared profile's "Change name" opens over it.
    @Test func theAvatarSheetOpensTheNamesAndTheSharedProfile() {
        let m = model
        m.navigate(.settings)
        m.showAccount = true
        m.sharedProfile()
        #expect(!m.showAccount && m.path == [.sharedProfile])
        m.push(.changeName)
        #expect(m.path == [.sharedProfile, .changeName])
        m.pop()
        m.pop()
        m.showAccount = true
        m.changeName()
        #expect(!m.showAccount && m.path == [.changeName])
    }

    /// "Check now" asks the voluntary check; the hold switch turned off asks the hold-off check (VAULT-MESSAGING §3.6.7);
    /// either closes the sheet and the drawer.
    @Test func theHoldSwitchAsksTheHoldOffCheck() {
        let m = model
        m.showAccount = true
        m.ownerCheck(holdOff: false)
        #expect(m.asked == .voluntary && !m.showAccount)
        m.ownerCheckDone()
        #expect(m.asked == nil)
        m.drawerOpen = true
        m.ownerCheck(holdOff: true)
        #expect(m.asked == .holdOff && !m.drawerOpen)
        m.shown()
        #expect(m.asked == nil)
    }

    /// A lock or a gated check keeps nothing open; a lock starts the next open afresh.
    @Test func aResetStartsAfresh() {
        let m = model
        m.navigate(.settings)
        m.push(.attestation)
        m.showAccount = true
        m.reset()
        #expect(m.destination == .messages && m.path.isEmpty && !m.showAccount && m.asked == nil)
    }

    /// The connect flow (VAULT-MESSAGING §6.4): the scanner is replaced by the accept screen; an opened invitation link
    /// opens the accept screen over the current one, once, the drawer and the sheet closed (vettid-android `AppShell`).
    @Test func theConnectFlowAndAnOpenedInvitation() {
        let m = model
        m.navigate(.connections)
        m.push(.connect(.scan))
        m.replace(.connect(.accept(AcceptInput(link: "scanned"))))
        #expect(m.path == [.connect(.accept(AcceptInput(link: "scanned")))])
        m.pop()
        m.drawerOpen = true
        m.showAccount = true
        m.openInvite("an-opened-link")
        m.openInvite("an-opened-link")
        #expect(m.path == [.connect(.accept(AcceptInput(link: "an-opened-link", opened: true)))] && !m.drawerOpen && !m.showAccount)
        // The path never prints the link.
        #expect(!"\(m.path)".contains("an-opened-link") && !String(reflecting: m.path).contains("an-opened-link"))
        m.replace(.connect(.scan))
        #expect(m.path == [.connect(.scan)])
    }

    /// A connection's detail (VAULT-MESSAGING §10.4): pushed from the list; the accept screen's "Open the connection"
    /// takes the accept screen's place (vettid-android `host.replace`); a drawer destination drops it.
    @Test func aConnectionsDetail() {
        let m = model
        m.navigate(.connections)
        m.push(.connection("c1"))
        #expect(m.path == [.connection("c1")])
        m.pop()
        m.push(.connect(.accept(AcceptInput())))
        m.replace(.connection("c2"))
        #expect(m.path == [.connection("c2")])
        m.navigate(.connections)
        #expect(m.path.isEmpty && m.destination == .connections)
    }

    /// The messages (VAULT-MESSAGING §10.5): a conversation opens from Messages or the picker over the current screen,
    /// once if it is on top already (vettid-android's `launchSingleTop`); the connection's page from the conversation,
    /// and the conversation again from there; "Send a message" after connecting opens it over the accept screen.
    @Test func theMessagesFlow() {
        let m = model
        #expect(m.destination == .messages)
        m.push(.newMessage)
        m.openConversation("c1")
        m.openConversation("c1")
        #expect(m.path == [.newMessage, .conversation("c1")])
        m.push(.connection("c1"))
        m.openConversation("c1")
        #expect(m.path == [.newMessage, .conversation("c1"), .connection("c1"), .conversation("c1")])
        m.pop()
        m.pop()
        #expect(m.path == [.newMessage, .conversation("c1")])
        m.navigate(.connections)
        m.push(.connect(.accept(AcceptInput())))
        m.openConversation("c2")
        #expect(m.path == [.connect(.accept(AcceptInput())), .conversation("c2")])
        m.navigate(.messages)
        #expect(m.path.isEmpty && m.destination == .messages)
    }

    /// vettid-android `RootViewModel.lockVault`: the sheet closes and the vault locks; a lock that fails reads the phase
    /// again.
    @Test func lockVaultFromTheSheet() async {
        let m = model
        m.showAccount = true
        await m.lockVault()
        #expect(!m.showAccount && repo.calls.contains("lock") && repo.phase == .locked)
        repo.fail["lock"] = VaultFailure(.network)
        await m.lockVault()
        #expect(repo.calls.last == "refresh")
    }

    @Test func theBannersActions() async {
        repo.ownerCheck = OwnerCheckView(state: .ok, deadline: nil, hold: false)
        let m = model
        await m.turnHoldOn()
        #expect(repo.ownerCheck?.hold == true)
        await m.dismissNotices()
        #expect(repo.calls.contains("turnHoldOn"))
    }

    /// A banner action that fails says why, and clears when read; it is not left silent.
    @Test func aFailedBannerActionIsSaid() async {
        repo.ownerCheck = OwnerCheckView(state: .ok, deadline: nil, hold: false)
        repo.fail["turnHoldOn"] = VaultFailure(.network)
        let m = model
        await m.turnHoldOn()
        #expect(m.bannerError == .network && !m.bannerBusy)
        m.clearBannerError()
        #expect(m.bannerError == nil)
        await m.turnHoldOn()
        #expect(m.bannerError == nil && repo.ownerCheck?.hold == true)
        // A stale failure does not come back after a lock and unlock.
        repo.fail["turnHoldOn"] = VaultFailure(.network)
        repo.ownerCheck = OwnerCheckView(state: .ok, deadline: nil, hold: false)
        await m.turnHoldOn()
        #expect(m.bannerError == .network)
        m.reset()
        #expect(m.bannerError == nil && !m.bannerBusy)
    }

    /// A banner action still running at a lock writes nothing when it ends: no stale error after the next unlock.
    @Test func aBannerActionEndingAfterTheResetLeavesNoError() async {
        repo.ownerCheck = OwnerCheckView(state: .ok, deadline: nil, hold: false)
        let gate = TestDeferred<Void>()
        repo.turnHoldOnGate = gate
        let m = model
        let running = Task { await m.turnHoldOn() }
        await Task.yield()
        #expect(m.bannerBusy)
        m.reset()
        #expect(!m.bannerBusy)
        gate.fail(VaultFailure(.network))
        await running.value
        #expect(m.bannerError == nil && !m.bannerBusy)
    }

    /// The bell opens Notifications once; a feed item's target opens its screen as vettid-android's `openFeedTarget`.
    @Test func theBellAndAFeedItemOpenTheirScreens() {
        let m = model
        m.openNotifications()
        m.openNotifications()
        #expect(m.path == [.notifications(archived: false)])
        m.openNotifications(archived: true)
        m.openFeedTarget(.approval(key: "grant:g1"))
        m.openFeedTarget(.approval(key: "grant:g1"))
        #expect(m.path == [.notifications(archived: false), .notifications(archived: true), .approval("grant:g1")])
        m.path = [.notifications(archived: false)]
        m.openFeedTarget(.conversation("c1"))
        m.openFeedTarget(.connection("c2"))
        m.openFeedTarget(.sharedWithYou("c3"))
        m.openFeedTarget(.shareRule(connectionID: "c4", ruleID: "r"))
        m.openFeedTarget(.alarm)
        m.openFeedTarget(.credential)
        // The transfer, replacement and signer notices stay in Settings → Vault; a paired device opens its page.
        m.openFeedTarget(.devices)
        m.openFeedTarget(.device("d1"))
        m.openFeedTarget(.device("d1"))
        m.openFeedTarget(.item("i"))
        m.openFeedTarget(.sheet)
        #expect(m.path == [
            .notifications(archived: false), .conversation("c1"), .connection("c2"), .sharedWithYou(connectionID: "c3", ask: false),
            .ruleEdit(connectionID: "c4", ruleID: "r"), .alarm, .credential, .vaultStatus, .device("d1"), .item("i"),
        ])
        // An item once (a History entry's "Open the item" over the item it opened).
        m.openItem("i")
        #expect(m.path.last == .item("i") && m.path.count { $0 == .item("i") } == 1)
        m.openFeedTarget(.connections)
        #expect(m.destination == .connections && m.path.isEmpty)
        m.openFeedTarget(.history)
        #expect(m.destination == .history)
        // The list of Devices & agents is a drawer destination, its pushed screens dropped.
        m.push(.notifications(archived: false))
        m.openFeedTarget(.deviceList)
        #expect(m.destination == .devices && m.path.isEmpty)
        m.push(.notifications(archived: false))
        m.openFeedTarget(.security)
        #expect(m.destination == .settings && m.path.isEmpty)
        // (ANDROID-PLAN 0.1.124) The check and the hold: Advanced security over Settings, whose back returns to Settings.
        m.navigate(.messages)
        m.push(.notifications(archived: false))
        m.openFeedTarget(.advancedSecurity)
        #expect(m.destination == .settings && m.path == [.advancedSecurity])
        m.pop()
        #expect(m.destination == .settings && m.path.isEmpty)
    }

    /// A notification's tap opens its item's screen, or the Notifications screen for an item with only a sheet or one no
    /// longer in the feed (vettid-android `AppShell`'s tap).
    @Test func aNotificationsTapOpensItsItemsScreen() {
        let m = model
        let at = "2026-10-09T12:00:00Z"
        m.openNotified(FeedItem(itemID: "f1", seq: 1, kind: "message.received", at: at, status: "active", connectionID: "c1"))
        #expect(m.path == [.conversation("c1")])
        m.openNotified(FeedItem(itemID: "f2", seq: 2, kind: "guide", at: at, status: "active"))
        #expect(m.path.last == .notifications(archived: false))
        m.path = []
        m.openNotified(nil)
        #expect(m.path == [.notifications(archived: false)])
    }

    /// How an agent may use an item (AA7): the item's page opens over the agent's page, once.
    @Test func anItemsWaysOpenOverTheAgentsPageOnce() {
        let m = model
        m.openDevice("a1")
        m.openItemWays(agentID: "a1", itemID: "i1")
        m.openItemWays(agentID: "a1", itemID: "i1")
        #expect(m.path == [.device("a1"), .itemWays(agentID: "a1", itemID: "i1")])
        m.openItemWays(agentID: "a1", itemID: "i2")
        #expect(m.path.count == 3)
    }

    /// Devices & agents (ANDROID-PLAN 0.1.53 AA1): a feed item of a paired device opens its page over the screen in front, one
    /// without a device the list; a device's page opens its History once, searched for its name.
    @Test func devicesOpenTheirPageAndTheirHistoryOnce() {
        let m = model
        let at = "2026-10-09T12:00:00Z"
        m.openNotified(FeedItem(itemID: "f1", seq: 1, kind: "device.paired", at: at, status: "active", deviceID: "d1"))
        #expect(m.path == [.device("d1")])
        m.openDeviceHistory("Claude")
        m.openDeviceHistory("Claude")
        #expect(m.path == [.device("d1"), .deviceHistory(query: "Claude")])
        m.openDevice("d1")
        #expect(m.path.count == 3)
        m.openNotified(FeedItem(itemID: "f2", seq: 2, kind: "device.unlinked", at: at, status: "active", deviceID: "d1"))
        #expect(m.destination == .devices && m.path.isEmpty)
        m.openNotified(FeedItem(itemID: "f3", seq: 3, kind: "device.paired", at: at, status: "active"))
        #expect(m.destination == .devices && m.path.isEmpty)
    }

    /// Pairing (ANDROID-PLAN 0.1.53 AA2; vettid-android #291): the list's button opens the agent's or the desktop's pairing once; a feed
    /// item "A device asks to pair" opens the held one; the drawer drops it.
    @Test func pairingOpensOnceAndTheDrawerDropsIt() {
        let m = model
        m.navigate(.devices)
        m.openPair(desktop: false)
        m.openPair(desktop: false)
        #expect(m.path == [.pair(held: false, desktop: false)])
        m.openPair(desktop: true)
        #expect(m.path == [.pair(held: false, desktop: false)], "one pairing screen at a time")
        m.navigate(.devices)
        #expect(m.path.isEmpty && m.destination == .devices)
        // The feed item of a pairing in wait: what is held, never a new code (once).
        let at = "2026-10-09T12:00:00Z"
        m.openNotified(FeedItem(itemID: "f1", seq: 1, kind: "device.pair.pending", at: at, status: "active", ref: "x"))
        m.openNotified(FeedItem(itemID: "f1", seq: 1, kind: "device.pair.pending", at: at, status: "active", ref: "x"))
        #expect(m.path == [.pair(held: true, desktop: false)])
    }

    /// One pairing screen at a time: the feed item "A device asks to pair" while the member is pairing goes back to that screen, and
    /// never stacks a second view model on the one pairing.
    @Test func aPairingInWaitNeverStacksOnARunningPairing() {
        let m = model
        let at = "2026-10-09T12:00:00Z"
        let item = FeedItem(itemID: "f1", seq: 1, kind: "device.pair.pending", at: at, status: "active", ref: "x")
        m.navigate(.devices)
        m.openPair(desktop: true)
        m.push(.device("d1"))
        m.openNotified(item)
        #expect(m.path == [.pair(held: false, desktop: true)])
        m.openPair(desktop: false)
        #expect(m.path == [.pair(held: false, desktop: true)])
        // With none on the path it is pushed, once.
        m.navigate(.devices)
        m.openNotified(item)
        m.openNotified(item)
        #expect(m.path == [.pair(held: true, desktop: false)])
    }

    /// A notification's tap, the screen in front and the permission wait while the shell is not really in front: under the
    /// app lock's cover or an asked daily check.
    @Test func theShellIsInFrontOnlyWithoutTheAppLockOrAnAskedCheck() {
        let m = model
        #expect(m.inFront(appLocked: false))
        #expect(!m.inFront(appLocked: true))
        m.ownerCheck(holdOff: false)
        #expect(!m.inFront(appLocked: false))
        m.ownerCheckDone()
        #expect(m.inFront(appLocked: false))
    }

    /// The screen in front as the notifications see it (vettid-android `visibleOf`): the Notifications list, a
    /// conversation, an approval, a connection or a vote; nothing for any other screen.
    @Test func theScreenInFrontForTheNotifications() {
        let m = model
        #expect(m.notifyVisible == nil)
        m.path = [.notifications(archived: true)]
        #expect(m.notifyVisible == .notifications)
        m.path = [.conversation("c1")]
        #expect(m.notifyVisible == .target(.conversation("c1")))
        m.path = [.approval("grant:g1")]
        #expect(m.notifyVisible == .target(.approval(key: "grant:g1")))
        m.path = [.connection("c2")]
        #expect(m.notifyVisible == .target(.connection("c2")))
        m.path = [.vote(connectionID: "c3", proposalID: "p1")]
        #expect(m.notifyVisible == .target(.vote(connectionID: "c3", proposalID: "p1")))
        m.path = [.alarm]
        #expect(m.notifyVisible == nil)
    }

    /// A vote item opens the vote by the pair over the screen on top, or the Votes list as a drawer destination.
    @Test func aVoteItemOpensTheVoteOrTheList() {
        let m = model
        m.openNotifications()
        m.openFeedTarget(.vote(connectionID: "c1", proposalID: "p1"))
        m.openFeedTarget(.vote(connectionID: "c1", proposalID: "p1"))
        #expect(m.path == [.notifications(archived: false), .vote(connectionID: "c1", proposalID: "p1")])
        m.openFeedTarget(.voteList)
        #expect(m.destination == .votes && m.path.isEmpty)
    }

    /// History's entry over the list, and a connection's History over its page, each once.
    @Test func historyEntriesAndAConnectionsHistoryOpenOnce() {
        let m = model
        m.navigate(.history)
        m.openHistoryEntry(12)
        m.openHistoryEntry(12)
        #expect(m.destination == .history && m.path == [.historyEntry(12)])
        m.navigate(.connections)
        m.push(.connection("c1"))
        m.openConnectionHistory("c1")
        m.openConnectionHistory("c1")
        m.openHistoryEntry(3)
        #expect(m.path == [.connection("c1"), .connectionHistory("c1"), .historyEntry(3)])
    }

    /// What a connection can see, a share rule of it and what it shares open over its page, each once (IOS-PLAN §8 I3.2); a
    /// new rule has no rule id, and a tag another rule shares opens that rule over the editor.
    @Test func theSharingScreensOpenOnce() {
        let m = model
        m.navigate(.connections)
        m.push(.connection("c1"))
        m.openSharing("c1")
        m.openSharing("c1")
        m.openRule("c1", nil)
        m.openRule("c1", nil)
        m.openRule("c1", "r1")
        let rules: [ShellRoute] = [.ruleEdit(connectionID: "c1", ruleID: nil), .ruleEdit(connectionID: "c1", ruleID: "r1")]
        #expect(m.path == [.connection("c1"), .connectionSharing("c1")] + rules)
        m.navigate(.connections)
        m.push(.connection("c2"))
        m.openShared("c2")
        m.openShared("c2")
        m.openShared("c2", ask: true)
        let shared: [ShellRoute] = [.sharedWithYou(connectionID: "c2", ask: false), .sharedWithYou(connectionID: "c2", ask: true)]
        #expect(m.path == [.connection("c2")] + shared)
    }
}
