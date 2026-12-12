import Foundation
import Observation
import VettIDConnections
import VettIDData
import VettIDOnboarding
import VettIDVault

/// What the shell shows and where the member is: the destination, the screens pushed over it, the drawer, the avatar
/// sheet, and the owner check the member asked for. Owned above the owner check's gate (VAULT-MESSAGING §3.6.5), so that
/// a check past the deadline, which covers the whole shell, leaves the member where they were. Mirrors the
/// state of vettid-android `AppShell` (its NavController, drawer state, `showAccount` and `asked`).
@MainActor
@Observable
public final class ShellModel {
    public private(set) var destination = TopLevelDestination.start
    public var path: [ShellRoute] = []
    public var drawerOpen = false
    public var showAccount = false
    /// The voluntary check or the hold-off check, shown over the shell; nil: none.
    public private(set) var asked: OwnerCheckMode?
    /// (ANDROID-PLAN 0.1.124) The asked check is with the vault or shows its "Check passed" tick: a check coming due waits
    /// for it (``OwnerCheckFlow``'s `onOut`), so that no second check goes alongside it.
    public private(set) var askedOut = false
    /// The last failure the asked check was answered (a wrong PIN, say), kept for the gated check should it take the asked
    /// one's place, which would otherwise never say it (vettid-android keeps one screen for both).
    public private(set) var askedFailure: OwnerCheckMessage?
    /// When ``askedFailure`` was answered, on the monotonic clock (a change of the phone's clock moves nothing): it is
    /// carried only for ``carriedFailureLife`` (``carriedFailure(now:)``).
    private var askedFailureAt: ContinuousClock.Instant?
    /// How long an asked check's failure is carried to a gated check: the gate takes the asked check's place at once once
    /// its check is back, so an older one is not this answer's.
    public static let carriedFailureLife: Duration = .seconds(60)
    /// When the backoff the asked check was answered ends, on the monotonic clock: a gated check taking its place counts
    /// down to the same moment (``carriedDeadline(now:)``), rather than offering Check at once.
    private var askedBackoff: WaitDeadline?
    /// The daily check covers the shell (``shown()``'s case): the shell is not in front for a notification's tap, and the
    /// root's own presentations close.
    public var checkCovers = false

    @ObservationIgnored private let account: any AccountRepository
    @ObservationIgnored private let vault: any VaultRepository
    @ObservationIgnored private let ownerChecks: any OwnerCheckRepository

    public init(account: any AccountRepository, vault: any VaultRepository, ownerChecks: any OwnerCheckRepository) {
        self.account = account
        self.vault = vault
        self.ownerChecks = ownerChecks
    }

    /// Drawer navigation: one copy of each top-level screen, its pushed screens dropped, the drawer closed.
    public func navigate(_ d: TopLevelDestination) {
        path = []
        destination = d
        drawerOpen = false
    }

    /// Settings' back arrow: the start destination, as vettid-android's back stack returns to it.
    public func back() { navigate(.start) }

    /// How many request routes were pushed: the next one's ``ShellPushID``. Never reset, so that an id is not used twice.
    private var pushCount = 0

    public func push(_ r: ShellRoute) {
        // A request's screen starts from the reveals it has seen already: only one that comes after this push settles it.
        // Popping and pushing the same request in one update keeps the old view, whose route carries the old push id: the model
        // then closes it by the same-screen fallback of ``close(_:)``. Any later push of the same screen, in this update or a
        // later one, forgets the closes of that screen's earlier pushes, so that a kept view's bottom Close works again and
        // closes the screen on top when that is the same screen; the navigation bar's Back and the swipe leave as always.
        var r = r
        if case .approval(let key, let swapped, let afterCover, _) = r {
            revealedBase[key] = revealed[key, default: 0]
            closedPushes.removeAll { $0.key == key && $0.swapped == swapped }
            pushCount += 1
            r = .approval(key, swapped: swapped, afterCover: afterCover, push: ShellPushID(pushCount))
        }
        path.append(r)
    }

    /// "Change name" from the avatar sheet: the sheet closes and the name change opens over the current screen.
    public func changeName() {
        showAccount = false
        push(.changeName)
    }

    /// "Shared profile" from the avatar sheet: the sheet closes and the shared profile opens over the current screen.
    public func sharedProfile() {
        showAccount = false
        push(.sharedProfile)
    }

    public func pop() {
        if !path.isEmpty { path.removeLast() }
    }

    /// The release gate replaces the shell and keeps its path: every request screen in it comes back as one opened after a
    /// cover (``ShellRoute/approval(_:swapped:afterCover:push:)``), so that its decisions wait a second under where the gate's
    /// button was. Keys, marks and order stay.
    public func markApprovalsCovered() {
        path = path.map {
            if case .approval(let key, let swapped, _, let push) = $0 {
                .approval(key, swapped: swapped, afterCover: true, push: push)
            } else { $0 }
        }
    }

    /// How many times each request's screen was revealed by the request on top of it closing, by key. The screen reads its own
    /// count (``ApprovalsHost/revealed``) and settles when it grows, so that the path, which the stack keeps as it was, is not
    /// rewritten under a pop.
    public private(set) var revealed: [String: Int] = [:]
    /// ``revealed`` as it was when the request's screen was pushed: a screen first built after the count grew (not kept by the
    /// stack) settles against it, and one the list opens afresh later starts live.
    public private(set) var revealedBase: [String: Int] = [:]

    /// The push ids of request screens that ``close(_:)`` removed, with their screens, oldest first: a second close with one of
    /// them (a double tap, an answer landing twice) changes nothing, unless the same screen was pushed again since
    /// (``push(_:)`` forgets them). The oldest recorded are dropped past a bound, being the least likely to be closed again;
    /// cleared by ``reset()``.
    private var closedPushes: [ClosedPush] = []
    private struct ClosedPush { let push: Int; let key: String; let swapped: Bool }
    private static let closedPushesBound = 256

    /// Removes [route] itself from the path, whatever is on top (a screen whose answer lands while another screen is in front of
    /// it), and tells whether it removed anything. A request's route that was pushed (``ShellPushID``) removes its own copy, found
    /// by that push, whatever its marks (the release gate sets `afterCover` under a close still in flight), also when the same
    /// request is on the path twice. When no copy has that push (a view kept across a pop and push of the same request carries
    /// the old one), the screen on top is removed if it is the same screen (key and `swapped`), which may be another copy of the
    /// same request; a different request's screen is never removed in its place, so a second close of a screen that is gone
    /// removes nothing. A push that was closed already is not looked for again: a second close of a copy that is gone, however
    /// many copies of the request are left, changes nothing, until the same screen is pushed again, which forgets the closes of its
    /// earlier copies, so that a kept view's bottom Close works again (all chosen; not in the spec). Any other
    /// route: the topmost one equal to it, or for a request's route built without a push, the topmost with its key and `swapped`.
    ///
    /// A request screen on top that closes itself, over another request's screen, reveals that screen as one opened after a cover
    /// (``revealed``), so that its decisions wait a second: a tap meant for the screen that closed cannot land on the one that
    /// appears (chosen; not in the spec). That includes the result screen's Back and the bottom Back or Close of the gone, not-held
    /// and withdrawn screens (they close through this). Only the system Back (the navigation bar's or the swipe, ``pop()``, a
    /// plain pop) reveals live, as does the list.
    @discardableResult
    public func close(_ route: ShellRoute) -> Bool {
        if case .approval(_, _, _, let push) = route, closedPushes.contains(where: { $0.push == push.value }) { return false }
        guard let i = index(of: route) else { return false }
        let wasTop = i == path.count - 1
        if case .approval(let key, let swapped, _, let own) = path[i] { remember(own.value, key, swapped) }
        if case .approval(let key, let swapped, _, let push) = route { remember(push.value, key, swapped) }
        path.remove(at: i)
        if wasTop, case .approval = route, case .approval(let key, _, _, _)? = path.last { revealed[key, default: 0] += 1 }
        return true
    }

    private func remember(_ push: Int, _ key: String, _ swapped: Bool) {
        guard push != 0, !closedPushes.contains(where: { $0.push == push }) else { return }
        closedPushes.append(ClosedPush(push: push, key: key, swapped: swapped))
        if closedPushes.count > Self.closedPushesBound { closedPushes.removeFirst() }
    }

    private func index(of route: ShellRoute) -> Int? {
        if case .approval(_, _, _, let push) = route, push.value != 0 {
            let own = path.lastIndex { if case .approval(_, _, _, let p) = $0 { p.value == push.value } else { false } }
            if let own { return own }
            guard let last = path.last, Self.sameScreen(last, route) else { return nil }
            return path.count - 1
        }
        return path.lastIndex(of: route) ?? path.lastIndex { Self.sameScreen($0, route) }
    }

    private static func sameScreen(_ a: ShellRoute, _ b: ShellRoute) -> Bool {
        if case .approval(let ka, let sa, _, _) = a, case .approval(let kb, let sb, _, _) = b { return ka == kb && sa == sb }
        return a == b
    }

    /// Replaces the screen on top (the connect flow's scanner with the accept screen, and back), as vettid-android's
    /// `host.replace` does.
    public func replace(_ r: ShellRoute) {
        if !path.isEmpty { path.removeLast() }
        path.append(r)
    }

    /// A conversation over the current screen, unless it is the one on top already (vettid-android's `launchSingleTop`
    /// for `ConversationRoute`).
    public func openConversation(_ connectionID: String) {
        let route = ShellRoute.conversation(connectionID)
        if path.last != route { push(route) }
    }

    /// The bell: the Notifications screen (or its Archived view) over the current screen, once.
    public func openNotifications(archived: Bool = false) {
        let route = ShellRoute.notifications(archived: archived)
        if path.last != route { push(route) }
    }

    /// The screen a feed item opens (ANDROID-PLAN §4 Notifications, 4), as vettid-android's `openFeedTarget`: Connections,
    /// History and Settings (the lock; the daily check and the hold in Advanced security, over it) as drawer destinations, the others over the current screen: Shared with you
    /// and a share rule open their own screens (the rule editor, IOS-PLAN §8 I3.2). An item opens over the current screen;
    /// ``FeedTarget/sheet`` stays with the Notifications screen's sheet.
    /// [settling]: the tap had to wait for a screen to go away: the app lock, the daily check, the vault unlock, a cold start or
    /// the release gate (``openApproval(_:settling:)``). The account sheet only stops a second from counting.
    public func openFeedTarget(_ t: FeedTarget, settling: Bool = false) {
        if let d = Self.drawerDestination(t) {
            navigate(d)
            if t == .advancedSecurity { push(.advancedSecurity) }
            return
        }
        switch t {
        case .conversation(let id): openConversation(id)
        case .pairing: pushPairing(.pair(held: true, desktop: false))
        case .sheet: break
        case .approval(let key): openApproval(key, settling: settling)
        default: if let r = Self.screen(t) { pushOnce(r) }
        }
    }

    /// A request's screen from a notification or the feed. The same request in front stays. A request swapped in over another
    /// request's screen opens swapped, and one opened by a tap that waited for a cover ([settling]: the app lock, the daily check,
    /// the vault unlock, a cold start, the release gate) opens after a cover
    /// (``ShellRoute/approval(_:swapped:afterCover:push:)``: its decisions wait a second once it is in front, so a tap meant for
    /// the screen it covers, or made as the cover went, cannot land on them); any other opening is live at once.
    func openApproval(_ key: String, settling: Bool = false) {
        if case .approval(let front, _, _, _)? = path.last {
            if front != key { push(.approval(key, swapped: true)) }
        } else {
            push(.approval(key, afterCover: settling))
        }
    }

    /// The drawer destination a feed target opens (its pushed screens dropped); nil for one opened over the current screen.
    static func drawerDestination(_ t: FeedTarget) -> TopLevelDestination? {
        switch t {
        case .connections: .connections
        case .history: .history
        case .security, .advancedSecurity: .settings
        case .voteList: .votes
        case .deviceList: .devices
        default: nil
        }
    }

    /// A notification's tap (ANDROID-PLAN §4 Notification modes 7): the item's screen, or the Notifications screen when
    /// it has none (its sheet is the Notifications screen's own) or the item is not in the feed. Mirrors the tap of
    /// vettid-android's `AppShell`.
    /// [settling]: the tap waited for a cover (the app lock, the daily check, the vault unlock, a cold start, the release gate),
    /// so a request it opens settles.
    /// [approvalKey]: the request to open instead of the item's own target (the in-app banner's View for a later ask of a batch),
    /// or with no item (an owed ask the feed never replayed).
    public func openNotified(_ item: FeedItem?, settling: Bool = false, approvalKey: String? = nil) {
        guard let item else {
            guard let approvalKey else { return openNotifications() }
            return openFeedTarget(.approval(key: approvalKey), settling: settling)
        }
        let t = approvalKey.map { FeedTarget.approval(key: $0) } ?? FeedKinds.target(item)
        if t == .sheet { openNotifications() } else { openFeedTarget(t, settling: settling) }
    }

    /// Whether the shell is really in front for a notification's tap, the screen in front and the permission: not under
    /// the app lock's cover ([appLocked]; the shell stays mounted under it) nor under a daily check, asked (``asked``) or past the deadline (``checkCovers``).
    /// The vault's own lock takes the shell away altogether.
    public func inFront(appLocked: Bool) -> Bool { !appLocked && asked == nil && !checkCovers }

    /// The screen in front as the notifications see it: the Notifications list, a conversation, an approval, a
    /// connection or a vote; nil for any other screen. Mirrors vettid-android `visibleOf`.
    public var notifyVisible: NotifyVisible? {
        switch path.last {
        case .notifications: .notifications
        case .conversation(let id): .target(.conversation(id))
        case .approval(let key, _, _, _): .target(.approval(key: key))
        case .connection(let id): .target(.connection(id))
        case .vote(let c, let p): .target(.vote(connectionID: c, proposalID: p))
        default: nil
        }
    }

    /// The screen a feed target opens over the current one.
    static func screen(_ t: FeedTarget) -> ShellRoute? { // swiftlint:disable:this cyclomatic_complexity
        switch t {
        case .devices: .vaultStatus
        case .device(let id): .device(id)
        case .pairing: .pair(held: true, desktop: false)
        case .approval(let key): .approval(key)
        case .connection(let id): .connection(id)
        case .sharedWithYou(let id): .sharedWithYou(connectionID: id, ask: false)
        case .shareRule(let id, let ruleID): .ruleEdit(connectionID: id, ruleID: ruleID)
        case .alarm: .alarm
        case .credential: .credential
        case .item(let id): .item(id)
        case .vote(let connectionID, let proposalID): .vote(connectionID: connectionID, proposalID: proposalID)
        default: nil
        }
    }

    /// A device's page over Devices & agents (or the screen on top), once.
    public func openDevice(_ id: String) { pushOnce(.device(id)) }

    /// How an agent may use an item (AA7), over the agent's page, once.
    public func openItemWays(agentID: String, itemID: String) { pushOnce(.itemWays(agentID: agentID, itemID: itemID)) }

    /// Pairing an agent, or [desktop] a desktop, over Devices & agents, once. The drawer drops it (``navigate(_:)``): a pairing not
    /// approved is then rejected by its screen going.
    public func openPair(desktop: Bool) { pushPairing(.pair(held: false, desktop: desktop)) }

    /// One pairing screen at a time: with one already on the path (the member is pairing and taps the feed item "A device asks to
    /// pair"), the path goes back to it. A second screen over the first would be a second view model on the one pairing, and the
    /// top one's leaving would reject the comparison the lower one is about to show. The screen kept is the one already there,
    /// whatever role was asked: the one repository holds the single pairing (no path in the app asks for the other role with a
    /// pairing screen open, as the Devices list sits under it).
    private func pushPairing(_ r: ShellRoute) {
        if let i = path.lastIndex(where: { if case .pair = $0 { true } else { false } }) {
            path = Array(path[...i])
        } else {
            pushOnce(r)
        }
    }

    /// History searched for a device's name, over its page, once (vettid-android's `launchSingleTop` for `DeviceHistoryRoute`).
    public func openDeviceHistory(_ query: String) { pushOnce(.deviceHistory(query: query)) }

    /// A vote over the Votes list (or the screen on top), once.
    public func openVote(_ connectionID: String, _ proposalID: String) {
        pushOnce(.vote(connectionID: connectionID, proposalID: proposalID))
    }

    /// A service connection's votes over its page, once.
    public func openConnectionVotes(_ connectionID: String) { pushOnce(.connectionVotes(connectionID)) }

    /// An item of the Vault over the current screen, once (a History entry's "Open the item").
    public func openItem(_ itemID: String) { pushOnce(.item(itemID)) }

    /// A History entry over History, once.
    public func openHistoryEntry(_ seq: Int64) { pushOnce(.historyEntry(seq)) }

    /// A connection's History over its page, once.
    public func openConnectionHistory(_ connectionID: String) { pushOnce(.connectionHistory(connectionID)) }

    /// What a connection can see of the Vault, over its page, once.
    public func openSharing(_ connectionID: String) { pushOnce(.connectionSharing(connectionID)) }

    /// A share rule of a connection ([ruleID] nil: a new one) over the screen on top, once (a tag another rule already shares
    /// opens that rule over the editor).
    public func openRule(_ connectionID: String, _ ruleID: String?) { pushOnce(.ruleEdit(connectionID: connectionID, ruleID: ruleID)) }

    /// What a connection shares with the member, over its page, once; [ask] opens "Ask for something" at once.
    public func openShared(_ connectionID: String, ask: Bool = false) {
        pushOnce(.sharedWithYou(connectionID: connectionID, ask: ask))
    }

    private func pushOnce(_ r: ShellRoute) {
        if path.last != r { push(r) }
    }

    /// An invitation link the app was opened with (VAULT-MESSAGING §6.4, IOS-PLAN §6.8): the accept screen over the
    /// current one (also a VettID invitation confirmed in a message), where the member confirms before anything is sent.
    /// The drawer and the sheet close. Mirrors vettid-android `AppShell`'s `inviteLink`.
    public func openInvite(_ link: String) {
        showAccount = false
        drawerOpen = false
        let route = ShellRoute.connect(.accept(AcceptInput(link: link, opened: true)))
        if path.last == route { return }
        push(route)
    }

    /// "Check now" (the banner, Settings) or, with [holdOff], turning the hold off, which only a check may do
    /// (VAULT-MESSAGING §3.6.7). The sheet and the drawer close.
    public func ownerCheck(holdOff: Bool) {
        asked = holdOff ? .holdOff : .voluntary
        askedFailure = nil
        askedBackoff = nil
        showAccount = false
        drawerOpen = false
    }

    /// The asked check passed or was cancelled.
    public func ownerCheckDone() {
        asked = nil
        askedOut = false
        askedFailure = nil
        askedBackoff = nil
    }

    /// The asked check's check went out ([out]) or came back, or its message changed while none is out ([message]: what it
    /// says now, nil once the member typed again; [wait]: the seconds left of a backoff it was answered) (``OwnerCheckFlow``'s
    /// `onOut`).
    public func askedCheck(out: Bool, message: OwnerCheckMessage?, wait: Int64 = 0, now: ContinuousClock.Instant = .now) {
        askedOut = out
        // Only the check's own answers are carried: a wrong PIN or password, a check that may have counted. Not a backoff's
        // line (its wait is carried instead, below), nor a failure, which may be the member's Lock vault's rather than the
        // check's.
        askedFailure = out ? nil : message.flatMap(Self.carried)
        askedFailureAt = askedFailure == nil ? nil : now
        // A backoff's end, set when it is answered: told again while it runs, it keeps that moment.
        if out || wait <= 0 {
            askedBackoff = nil
        } else if askedBackoff == nil {
            askedBackoff = WaitDeadline(seconds: wait, now: now)
        }
    }

    static func carried(_ m: OwnerCheckMessage) -> OwnerCheckMessage? {
        switch m {
        case .badPin, .badPassword, .maybeCounted: m
        case .backoff, .failed: nil
        }
    }

    /// The asked check's failure for a gated check opening at [now]: only one answered within ``carriedFailureLife``.
    public func carriedFailure(now: ContinuousClock.Instant = .now) -> OwnerCheckMessage? {
        guard let at = askedFailureAt, now - at <= Self.carriedFailureLife else { return nil }
        return askedFailure
    }

    /// The deadline of the asked check's backoff, for a gated check opening at [now]; nil when none runs. The deadline
    /// itself, not the seconds left: a gated check that appears a moment later counts down to the same moment (it rounds
    /// only what it shows).
    public func carriedDeadline(now: ContinuousClock.Instant = .now) -> WaitDeadline? {
        guard let askedBackoff, askedBackoff.isRunning(now: now) else { return nil }
        return askedBackoff
    }

    /// The asked check's screen went: its check no longer holds a due one back. Its failure stays for the gated check that
    /// took its place.
    public func askedCheckGone() { askedOut = false }

    /// The gated check passed or no longer covers the shell: nothing of an earlier asked check stays for the next one.
    public func gatedCheckDone() {
        askedFailure = nil
        askedFailureAt = nil
        askedBackoff = nil
    }

    /// The check past the deadline took the shell's place: nothing the shell had open (the drawer, the sheet, an asked
    /// check) comes back with it.
    public func shown() {
        asked = nil
        askedOut = false
        showAccount = false
        drawerOpen = false
    }

    /// The vault was locked or left: the next open starts afresh, as vettid-android's new shell does.
    public func reset() {
        shown()
        askedFailure = nil
        askedBackoff = nil
        checkCovers = false
        // A banner action's failure is not kept across a lock and unlock.
        bannerGeneration += 1
        bannerError = nil
        bannerBusy = false
        path = []
        revealed = [:]
        revealedBase = [:]
        closedPushes = []
        destination = .start
    }

    /// "Lock vault" from the avatar sheet: the sheet closes, the phone is locked at once (the root shows the unlock
    /// screen). A lock that fails reads the phase again, as vettid-android's `RootViewModel.lockVault` does.
    public func lockVault() async {
        showAccount = false
        do {
            try await vault.lock()
        } catch {
            try? await account.refresh()
        }
    }

    /// A banner's action ("Turn on" the hold, "OK" on a notice) is on its way.
    public private(set) var bannerBusy = false
    /// Why the last banner action failed (chosen; not in the spec): said under the banners until the member reads it.
    public private(set) var bannerError: FailureKind?

    /// The hold-off indicator's "Turn on": a failure is said under the banners, and the indicator stays.
    public func turnHoldOn() async { await bannerAction { try await self.ownerChecks.turnHoldOn() } }

    public func dismissNotices() async { await bannerAction { try await self.ownerChecks.dismissNotices() } }

    public func clearBannerError() { bannerError = nil }

    /// Bumped by ``reset()``: an action that ends after it writes nothing (its failure is not shown after a lock and unlock).
    @ObservationIgnored private var bannerGeneration = 0

    private func bannerAction(_ body: () async throws -> Void) async {
        guard !bannerBusy else { return }
        bannerBusy = true
        bannerError = nil
        let generation = bannerGeneration
        var failure: FailureKind?
        do {
            try await body()
        } catch {
            failure = (error as? VaultFailure)?.kind ?? .other
        }
        guard generation == bannerGeneration else { return }
        bannerError = failure
        bannerBusy = false
    }
}
