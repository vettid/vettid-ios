import Foundation
import SwiftUI
import UIKit
import UserNotifications
import VettIDApprovals
import VettIDData
import VettIDNotify
import VettIDOnboarding
import VettIDShell
import VettIDUI
import VettIDVault

/// The feed's notifications on this iPhone (IOS-PLAN §6.7; ANDROID-PLAN §4 Notification modes 7 and 8): the notifier over
/// the vault manager's feed, the notification center's delegate, and whether the member allowed notifications. Before
/// Apple push (IOS-PLAN ID12) the feed is collected only while the app is in the foreground, so these show as banners
/// while the app is open on another screen. The permission is asked once, when the open app is first shown (never on
/// the onboarding screens); the iPhone's Settings keep the answer, and turn notifications off. Nothing here is stored.
@MainActor
final class AppNotifications: NSObject, UNUserNotificationCenterDelegate {
    let previews = NotificationPreviewsSetting()
    let visibility = NotifyVisibility()
    /// A tap waiting for the open app's shell.
    let taps = NotificationOpenInbox()
    /// The banner for a new time-critical request while the app is open (IOS-PLAN §4.12): shown for 10 s, 20 s with VoiceOver or
    /// Switch Control running (View uncovered for all of it only for a single request with no other notification arriving
    /// during its banner); View goes through ``taps``, as a notification's tap does.
    private(set) lazy var arrivals = ArrivalBanner(
        taps: taps,
        assistive: { UIAccessibility.isVoiceOverRunning || UIAccessibility.isSwitchControlRunning },
        announce: { Announcer.announce($0, .polite) },
        alerted: { [weak self] in await self?.notifier?.takeAlerted($0) ?? false },
        covered: { [weak self] in self?.appCovered() ?? false },
        presented: { [weak self] in self?.presentedOver() ?? true },
        blocked: { [weak self] in self?.requestBlocked() ?? true }
    )
    /// Whether a sheet, a full-screen cover or an alert is presented over the shell now, read live: the in-app banner, at the
    /// top of the shell, would be under it (IOS-PLAN §4.12, "the banner unable to show in the front window").
    var presentedOver: @MainActor () -> Bool = { AppNotifications.presentedOverShell() }
    /// Whether the app lock covers the app now, read live (the shell's environment value can lag the lock by an update).
    var appCovered: @MainActor () -> Bool = { false }
    /// Whether the app lock is up now: locked or pending. Unlike ``appCovered`` it is not true merely because the app went to
    /// the background and the check of its return has not run: a tap then has nothing to wait for. Unwired it reads true, so a
    /// request settles rather than opens live (as ``appCovered`` does when it is not there).
    var lockUp: @MainActor () -> Bool = { true }
    /// Whether the open app's shell is shown now, read live with the inputs of the daily check's gate
    /// (``OwnerCheckGateView``, which compares the deadline with the clock only on its tick): the vault open, no check
    /// after a cancelled recovery, and the check not past its deadline (VAULT-MESSAGING §3.6.5).
    var shellOpen: @MainActor () -> Bool = { false }
    /// Whether "Finish the move" is holding the screen: the vault locks and unlocks under the shell that stays mounted, so a tap
    /// in that time waits for the vault without any cover or unmounted shell to tell it so (VAULT-MESSAGING §11.14.10). Unwired it
    /// reads true, so a request settles rather than opens live (as ``lockUp`` does).
    var finishingMove: @MainActor () -> Bool = { true }
    /// Whether a request's notification is held back now: the vault locked, held or due, or the app lock covering the app (the
    /// notifier's own rule for posting, IOS-PLAN §6.7 "When", read again when the notification is presented). Unwired it reads
    /// true.
    var requestBlocked: @MainActor () -> Bool = { true }
    /// The posting of this process's notification [id] while it is still posted (the notifier's, read when a request's
    /// notification is answered); a notification replaced in place has another. Unwired: none, nothing is posted.
    var posting: @MainActor (String) -> Int? = { _ in nil }
    /// The feed's notifier: set by ``start(vault:)`` (and by tests).
    var notifier: FeedNotifier?
    /// The vault stopped being open (a lock, a hold, a wipe; ``FeedClearReason``): the push snapshot's open part is erased first and
    /// the notifications that carry names are removed after (IOS-PLAN §6.9, 0.1.98; ``removeNamed()``). Unset where there is no
    /// snapshot: the notifications go at once.
    var eraseThenRemove: (@MainActor (FeedClearReason) -> Void)?
    /// Whether the notification service extension already notified an item (its ledger, IOS-PLAN §6.9): such an item is not posted
    /// again. Unset where there is no snapshot: nothing is notified by an extension, and every item posts.
    var alreadyNotified: @MainActor (String) async -> Bool = { _ in false }
    /// A choice of what notifications show, before it takes effect: the push snapshot is written with it first when it is narrower
    /// (IOS-PLAN §6.9), then [apply] runs. Unset where there is no snapshot.
    var settingChanging: (@MainActor (NotificationPreviews, @escaping @MainActor () -> Void) -> Void)?
    /// The member allowed notifications for VettID (read at launch, on each return to the foreground and after the ask).
    private(set) var allowed = false
    /// Told whenever the iPhone's answer is read (at launch, on each return to the foreground, after the ask): Apple push asks for
    /// its token once notifications are allowed (``PushRegistrar/setAllowed(_:)``).
    var allowedChanged: @MainActor (Bool) -> Void = { _ in }
    /// Whether a notification's banner shows now (allowed, the alert setting on and the banner style not None), from the same
    /// reads; nil while a read is under way or before the first: unknown, so a banner handed over then is not counted as
    /// delivered (IOS-PLAN 0.1.96 §4.12).
    private(set) var bannersAllowed: Bool?
    private var settingsRead: Task<Void, Never>?
    private var background: (any NSObjectProtocol)?

    /// The previews choice goes through the push snapshot first when it narrows what a notification may show (IOS-PLAN §6.9).
    private func wirePreviewChoice(_ notifier: FeedNotifier) {
        previews.onSet = { [weak notifier, weak self] chosen in
            let apply: @MainActor () -> Void = { notifier?.previewsChanged(chosen) }
            if let changing = self?.settingChanging { changing(chosen, apply) } else { apply() }
        }
    }

    /// Hooks the notifier to [vault]'s feed and sets this as the notification center's delegate.
    func start(vault: VaultManager) {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.setNotificationCategories(SystemNotificationPoster.categories)
        let previews = previews
        let visibility = visibility
        let notifier = FeedNotifier(
            poster: SystemNotificationPoster(center: center),
            previews: { previews.previews },
            // The vault open as the shell shows it (unlocked, no check due or past its deadline, no check after a cancelled
            // recovery), and the app lock not covering the app: no name shows over the app lock.
            open: { [weak self, weak vault] in Self.mayPost(covered: self?.appCovered() ?? true, shellOpen: Self.shellOpen(vault)) },
            active: { UIApplication.shared.applicationState == .active },
            visible: { UIApplication.shared.applicationState == .active ? visibility.visible : nil },
            allowed: { [weak self] in self?.allowed ?? false },
            names: { [weak vault] in
                guard let vault else { return FeedNames() }
                return FeedNames(
                    connections: vault.connections.connections, items: vault.items.names ?? [:],
                    approvals: vault.approvals.approvals, votes: vault.votes.votes,
                    devices: vault.history.knownDevices?.names ?? [:]
                )
            },
            messageText: { [weak vault] connectionID, messageID in
                guard let m = vault?.messages.messages(connectionID).first(where: { $0.messageID == messageID && !$0.outgoing }) else {
                    return nil
                }
                return NotificationContent.messageText(m.text, photo: m.attachment != nil)
            },
            // A `vote.result` is the give-up item only by its vote's state in the list: read afresh, within 3 s.
            refreshVotes: { [weak vault] in await vault?.votes.readQuietly() ?? false },
            voteListWait: FeedNotifier.defaultVoteListWait,
            // Whether the iPhone lets a notification show a banner now: read when the in-app banner asks.
            canAlert: {
                let s = await center.notificationSettings()
                return Self.alerts(s.alertSetting, style: s.alertStyle)
            },
            alreadyNotified: { [weak self] in await self?.alreadyNotified($0) ?? false }
        )
        self.notifier = notifier
        posting = { [weak notifier] in notifier?.posting($0) }
        wirePreviewChoice(notifier)
        wireArrivals(vault.feed, notifier)
        notifier.start()
        refreshAllowed()
        shellOpen = { [weak vault] in Self.shellOpen(vault) }
        requestBlocked = { [weak self, weak vault] in
            !Self.mayPost(covered: self?.appCovered() ?? true, shellOpen: Self.shellOpen(vault))
        }
        finishingMove = { [weak vault] in vault?.finishingMove ?? true }
        // Leaving the foreground (owner decision of 2026-11-02): every item notification goes before the app is suspended.
        background = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.enteredBackground() }
        }
    }

    /// The feed's arrivals, changes and clears, to the notifier and to the in-app banner (a replayed waiting ask,
    /// ``FeedManager/onWaitingAsk``, is posted by the notifier and named to the in-app banner, ``replay(_:_:)``).
    private func wireArrivals(_ feed: FeedManager, _ notifier: FeedNotifier) {
        feed.onArrival = { [weak notifier, weak self] in
            self?.arrivals.arrived(kind: $0.kind, ref: $0.ref, itemID: $0.itemID)
            notifier?.arrived($0)
        }
        feed.onItems = { [weak notifier, weak self] items in
            notifier?.itemsChanged(items)
            self?.arrivals.itemsChanged(items.map {
                ArrivalFeedItem(itemID: $0.itemID, kind: $0.kind, connectionID: $0.connectionID, count: $0.count, ref: $0.ref)
            })
        }
        feed.onCleared = { [weak notifier, weak self] reason in
            // The open part first, then the notifications (IOS-PLAN §6.9).
            if let erase = self?.eraseThenRemove { erase(reason) } else { notifier?.cleared() }
            self?.feedCleared(reason)
        }
        feed.onWaitingAsk = { [weak notifier, weak self] in self?.replay($0, notifier) }
        feed.onReplayBarrier = { [weak self] in self?.arrivals.replayBarrier($0) }
        feed.onWaitingList = { [weak self] in self?.arrivals.waitingList($0) }
        feed.onHeldReplays = { [weak self] in self?.arrivals.heldReplays($0) }
        arrivals.choices.owed.bannersShow = { [weak self] in self?.bannersAllowed }
        arrivals.choices.owed.settingsRead = { [weak self] in await self?.settingsRead?.value }
    }

    /// A passed check's replay of [item]: the notifier posts it, and an owed ask of it waits for that posting only. A replay
    /// skipped (the Notifications list or the ask's screen in front) leaves the earlier posting, whose handoff is over: nothing
    /// waits for it. The in-app banner is told of the ask first, posted or not: one that came while the check held the feed
    /// back never arrived there, and with no banner from the replay (notifications off) it is owed its in-app banner
    /// (IOS-PLAN 0.1.96 §4.12).
    func replay(_ item: FeedItem, _ notifier: FeedNotifier?) {
        arrivals.waitingAsk(kind: item.kind, ref: item.ref, itemID: item.itemID)
        guard let posting = notifier?.replayed(item) else { return }
        arrivals.replaying(kind: item.kind, ref: item.ref, itemID: item.itemID, posting: posting)
    }

    /// The notifications that carry names or message text are removed (the push snapshot's open part is already erased).
    /// Only delivered notifications go: the app schedules no pending ones (IOS-PLAN §6.9), and the extension's are delivered ones.
    func removeNamed() { notifier?.cleared() }

    /// The feed was cleared: what is owed its in-app banner stays through a hold, and goes with a vault lock or a wipe.
    func feedCleared(_ reason: FeedClearReason) {
        arrivals.feedCleared()
        if reason != .hold { arrivals.forget() }
    }

    /// The app left the foreground: no item notification outlives the open session.
    /// Within a short background task, so that the removals reach the notification center before the app is suspended.
    func enteredBackground() {
        let app = UIApplication.shared
        let task = BackgroundTask()
        task.id = app.beginBackgroundTask(withName: "notifications-clear") {
            MainActor.assumeIsolated { task.end(app) }
        }
        notifier?.backgrounded()
        arrivals.reset()
        Task { @MainActor in
            try? await Task.sleep(for: Self.clearTime)
            task.end(app)
        }
    }

    /// How long the background clear keeps the app awake (chosen; not in the spec).
    static let clearTime: Duration = .seconds(2)

    /// ``presented(over:)`` for the app's windows now.
    static func presentedOverShell() -> Bool {
        presented(over: UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows))
    }

    /// Whether a view controller is presented over the app's own content in [windows]: the windows at the normal level (the
    /// app lock's and the privacy shield's own windows stand above them, and are read elsewhere).
    static func presented(over windows: [UIWindow]) -> Bool {
        windows.contains { $0.windowLevel == .normal && $0.rootViewController?.presentedViewController != nil }
    }

    /// Whether a feed item's notification may post: the shell is open and the app lock does not cover the app (IOS-PLAN
    /// §6.7).
    static func mayPost(covered: Bool, shellOpen: Bool) -> Bool { shellOpen && !covered }

    /// ``shellOpen(unlocked:checkAfterCancel:check:now:)`` for [vault] now; false without one.
    static func shellOpen(_ vault: VaultManager?) -> Bool {
        guard let vault else { return false }
        let checks = vault.ownerChecks
        return shellOpen(
            unlocked: vault.phase == .unlocked, checkAfterCancel: checks.checkAfterCancel, check: checks.ownerCheck, now: Date(),
            releaseRequired: vault.releaseUpdate.required
        )
    }

    /// The shell is shown: the vault open, no check after a cancelled recovery, the check not past its deadline at [now], and
    /// no update required first (owner decision 2026-11-17: then only the update is shown).
    static func shellOpen(
        unlocked: Bool, checkAfterCancel: Bool, check: OwnerCheckView?, now: Date, releaseRequired: Bool
    ) -> Bool {
        unlocked && !checkAfterCancel && !OwnerCheckGate.of(check, now: now).gated && !releaseRequired
    }

    /// Reads whether the member allows notifications (they may have changed it in the iPhone's Settings).
    func refreshAllowed() {
        settingsRead = Task { @MainActor [weak self] in
            self?.bannersAllowed = nil
            let s = await UNUserNotificationCenter.current().notificationSettings()
            self?.allowed = Self.allows(s.authorizationStatus)
            self?.allowedChanged(Self.allows(s.authorizationStatus))
            self?.bannersAllowed = Self.allows(s.authorizationStatus) && Self.alerts(s.alertSetting, style: s.alertStyle)
        }
    }

    /// Whether a notification may show a banner: the alert setting is on and the style is not "None" (with Banners off, iOS
    /// sets the style to none while the alert setting stays on for the Lock Screen or Notification Center).
    nonisolated static func alerts(_ setting: UNNotificationSetting, style: UNAlertStyle) -> Bool {
        setting == .enabled && style != .none
    }

    nonisolated static func allows(_ status: UNAuthorizationStatus) -> Bool {
        switch status {
        case .authorized, .provisional, .ephemeral: true
        default: false
        }
    }

    /// The permission, asked once: the iPhone asks only while the member has not answered.
    func askOnce() {
        Task { @MainActor [weak self] in
            let center = UNUserNotificationCenter.current()
            if await center.notificationSettings().authorizationStatus == .notDetermined {
                _ = try? await center.requestAuthorization(options: [.alert, .sound])
            }
            self?.refreshAllowed()
        }
    }

    /// The app lock covers the app: every item notification goes, as when the app leaves the foreground. The in-app banner's
    /// asks still due stay due for after it.
    func covered() {
        notifier?.cleared()
        arrivals.reset()
    }

    /// A wipe: "Show in notifications" back to its default, no tap waiting, and no ask due its in-app banner.
    func reset() {
        previews.reset()
        taps.consume()
        arrivals.forget()
    }

    /// In the foreground: a banner (the notifier posts nothing about the screen in front); Vault activity and an update in
    /// place go to the list only. A request's notification gets one banner (IOS-PLAN 0.1.96 §4.12): its sound and the list only
    /// when the in-app banner is for it, and none at all, removed, when the vault or the app lock holds it back; a batch's later
    /// ask is answered by the in-app banner its change got (the sound and the list only), and with none by the usual options.
    /// An update in place is always list only: a time-critical ask it brought that got no banner is owed its in-app banner.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        let content = notification.request.content
        // The gateway's wake (PUSH-GATEWAY §11.2): with the app in front its collector already shows what is new, so the wake's
        // fallback text is not shown.
        if PushPayload.suppressedInFront(content.userInfo) { return [] }
        let level = content.interruptionLevel
        // The notification service extension's notification (PUSH-GATEWAY §11.2): hidden only for an item the app posted itself or
        // whose screen is in front; any other, and every notice that names no item, shows with the usual options, since the app's own
        // notifier skips what the extension notified.
        if PushPayload.isExtensions(content.userInfo) {
            let info = content.userInfo
            let id = info[PushPayload.itemKey] as? String
            let kind = info[PushPayload.kindKey] as? String
            let ref = info[PushPayload.refKey] as? String
            let connection = info[PushPayload.connectionKey] as? String
            let hidden = await notifier?.hides(itemID: id, kind: kind, ref: ref, connectionID: connection) ?? false
            if hidden { return [] }
            // A request's notification from the extension is answered as the app's own is (IOS-PLAN §4.12: one banner per request);
            // any other shows with the usual options.
            guard let id, let request = SystemNotificationPoster.request(info),
                  FeedAsks.approvalKey(request.kind, ref: request.ref) != nil else {
                return SystemNotificationPoster.presentation(level)
            }
            return await present(request, id: id, level: level, posting: nil, extern: notification.request.identifier)
        }
        guard let request = SystemNotificationPoster.request(content.userInfo) else {
            return SystemNotificationPoster.presentation(level)
        }
        return await present(
            request, id: notification.request.identifier, level: level, posting: SystemNotificationPoster.posting(content.userInfo)
        )
    }

    /// The presentation of the request [mark]'s notification [id], after its wait for the entry if it has one.
    /// [posting]: the posting the notification carries; one that is not the notifier's current posting of [id] (replaced in
    /// place since, or from before) is answered with none, and nothing is removed for it.
    /// [extern]: the identifier of the extension's notification, which the notifier did not post (it has no posting, and is removed
    /// by that identifier when the answer is none).
    func present(
        _ mark: RequestMark, id: String, level: UNNotificationInterruptionLevel, posting current: Int?, extern: String? = nil
    ) async -> UNNotificationPresentationOptions {
        // The 3 s of an owed request run from the notifier's own posting (IOS-PLAN 0.1.96 §4.12), not the delivery date.
        let postedAt = current.flatMap { notifier?.postedAt(id, posting: $0) }
        let note = BannerChoices.Note(
            kind: mark.kind, ref: mark.ref, connectionID: mark.connectionID, replay: mark.replay, update: level == .passive,
            itemID: id, laterAsk: mark.laterAsk, postedAt: postedAt, posting: current, fromExtension: extern != nil
        )
        let answer = await arrivals.choices.answer(
            note, blocked: requestBlocked, active: { UIApplication.shared.applicationState == .active },
            posted: { [weak self] in
                extern != nil ? self?.notifier?.leftUnread(id) != true : (current != nil && self?.posting(id) == current)
            }
        )
        if answer == .remove, let current { notifier?.remove(id, posting: current) }
        if answer == .remove, let extern { UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [extern]) }
        return Self.options(answer, level: level)
    }

    /// The options for a request's notification answered [answer].
    nonisolated static func options(
        _ answer: BannerChoices.Answer, level: UNNotificationInterruptionLevel
    ) -> UNNotificationPresentationOptions {
        switch answer {
        case .inApp: [.list, .sound]
        case .usual: SystemNotificationPoster.presentation(level)
        case .remove: []
        }
    }

    /// A tap: the item, for the open app's shell (after the app lock, the unlock and the daily check).
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier,
              let id = SystemNotificationPoster.itemID(response.notification.request.content.userInfo) else { return }
        await MainActor.run { taps.offer(id) }
    }
}

/// The open app's part (IOS-PLAN §4.12, the tap rule): the screen in front for the notifier, the tap's item opened once the
/// shell is really in front, and the permission asked the first time. The shell exists only while the vault is open and
/// no check past the deadline covers it; it stays mounted under the app lock's cover, under an asked daily check and
/// under one past the deadline, so nothing here acts then (``ShellModel/inFront(appLocked:)``): a tap waits for the unlock or the check. Waits up
/// to 10 seconds for the tapped item after a start, as vettid-android does; the item is marked read.
struct ShellNotificationsHook: ViewModifier {
    let notifications: AppNotifications
    let model: ShellModel
    let feed: FeedManager
    /// The daily check: a tap that waited on a check due by the clock is decided again when the check changes (passed
    /// here or on another device) without the shell having left.
    let checks: OwnerCheckManager
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.vettIDLocked) private var appLocked

    static let itemWait: Duration = .seconds(10)

    private var inFront: Bool { model.inFront(appLocked: appLocked) }

    func body(content: Content) -> some View {
        content
            .modifier(ShellMounted(taps: notifications.taps))
            .onAppear(perform: update)
            .onDisappear {
                notifications.visibility.set(nil)
                // The vault locked or a check took the shell's place: the tap's item is waited for again after it.
                notifications.taps.rearm()
            }
            .onChange(of: model.notifyVisible) { _, _ in show() }
            .onChange(of: appLocked) { _, locked in
                // The app lock's cover went up: no item notification naming anyone stays to be seen over it.
                if locked { notifications.covered() }
                // A tap still waiting (for its item, or left over a prompt's end) waited for the lock too: marked at the event, not
                // at a later decision that may never run under the cover.
                Self.coverCameUp(locked, taps: notifications.taps)
                update()
            }
            // "Finish the move" locks and unlocks the vault under this shell: a tap still waiting waited for it.
            .onChange(of: notifications.finishingMove()) { _, finishing in
                Self.moveHoldChanged(finishing, taps: notifications.taps, update: update)
            }
            .onChange(of: model.asked) { _, asked in
                Self.coverCameUp(asked != nil, taps: notifications.taps)
                update()
            }
            .onChange(of: model.checkCovers) { _, covers in
                // The daily check covers the shell, which stays mounted: what ``onDisappear`` did when the check took its
                // place is done here (no screen in front, the tap's item waited for again after the check), and undone
                // when the check is passed.
                if covers {
                    show()
                    notifications.taps.rearm()
                } else {
                    update()
                }
            }
            .onChange(of: scenePhase) { _, now in
                show()
                guard now == .active else { return }
                notifications.refreshAllowed()
                openTapped()
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in openTapped() }
            .onChange(of: notifications.taps.itemID) { _, _ in openTapped() }
            .onChange(of: notifications.taps.waitOver) { _, _ in openTapped() }
            .onChange(of: checks.ownerCheck) { _, _ in openTapped() }
    }

    private func update() {
        show()
        guard inFront else { return }
        notifications.askOnce()
        openTapped()
    }

    private func show() {
        notifications.visibility.set(scenePhase == .active && inFront ? model.notifyVisible : nil)
    }

    /// The tapped item opens only while the shell is in front, decided again after any wait: a wait for the item never
    /// acts by itself, it only asks the shell to decide again (``NotificationOpenInbox/waitOver``). The decision runs on
    /// the next main-actor turn, with the app lock's state and the app's state read then: a return to the foreground
    /// locks the app lock in the same update that reports it, so the values seen in that update can be stale.
    private func openTapped() {
        guard notifications.taps.itemID != nil else { return }
        let notifications = notifications
        let model = model
        let feed = feed
        Task { @MainActor in
            Self.decide(notifications: notifications, model: model, feed: feed)
        }
    }

    private static func decide(notifications: AppNotifications, model: ShellModel, feed: FeedManager) {
        let taps = notifications.taps
        guard let id = taps.itemID else { return }
        let item = feed.items.first { $0.itemID == id }
        // A tap met in the hold of "Finish the move" waits for it: marked, so that the request it opens settles.
        Self.coverCameUp(notifications.finishingMove(), taps: taps)
        let d = decision(
            stale: taps.isStale, active: UIApplication.shared.applicationState == .active,
            inFront: model.inFront(appLocked: notifications.appCovered()) && notifications.shellOpen(),
            found: item != nil || taps.keyOnly,
            waitOver: taps.waitOver
        )
        let opening = apply(
            d, taps: taps, item: item, coverUp: !model.inFront(appLocked: notifications.lockUp()),
            wait: { if let token = taps.startWaiting() { wait(for: id, token: token, feed: feed, taps: taps) } }
        )
        if let opening {
            if opening.item != nil { feed.markReadQuietly(id) }
            model.openNotified(opening.item, settling: opening.settling, approvalKey: opening.approvalKey)
        }
    }

    /// The app lock went up, or the asked daily check started ([up]): a tap waiting marks that it waited for a cover.
    static func coverCameUp(_ up: Bool, taps: NotificationOpenInbox) {
        if up { taps.noteCoverWait() }
    }

    /// "Finish the move" began or ended ([finishing]): a tap waiting is marked as it begins, and the shell decides again as it
    /// ends, as for the app lock and the asked check.
    static func moveHoldChanged(_ finishing: Bool, taps: NotificationOpenInbox, update: () -> Void) {
        coverCameUp(finishing, taps: taps)
        if !finishing { update() }
    }

    /// What a decided tap opens: the item's screen (or the Notifications screen for nil), settling or live.
    struct Opening: Equatable {
        let item: FeedItem?
        let settling: Bool
        var approvalKey: String?
    }

    /// What [d] does to the waiting tap. [coverUp]: a cover is up now: the app lock locked or pending, the asked daily check,
    /// or the check covering the shell; never merely a return to the foreground whose check has not run. A tap held back
    /// while one is up is marked, and the request it opens settles; a tap with nothing to wait for opens live. A tap offered
    /// with no shell mounted (a cold start, the unlock screen, the release gate) was marked when it came.
    @discardableResult
    static func apply(
        _ d: TapDecision, taps: NotificationOpenInbox, item: FeedItem?, coverUp: Bool, wait: () -> Void
    ) -> Opening? {
        switch d {
        case .drop:
            taps.consume()
        case .later:
            if coverUp { taps.noteCoverWait() }
        case .wait:
            wait()
        case .open:
            let settling = taps.coverWaited
            let key = taps.approvalKey
            taps.consume()
            return Opening(item: item, settling: settling, approvalKey: key)
        }
        return nil
    }

    /// What a tap waiting does now.
    enum TapDecision: Equatable {
        /// Older than ``NotificationOpenInbox/maxWait``: dropped.
        case drop
        /// The app is not active or the shell not in front (the app lock, an asked check): it waits for them.
        case later
        /// Its item is not in the feed yet: waited for.
        case wait
        /// Its item's screen, or the Notifications screen when the item did not come.
        case open
    }

    /// The tap's decision from what holds now: a stale tap goes; otherwise it waits for the app and the shell to be in
    /// front, then for its item until the wait is over.
    static func decision(stale: Bool, active: Bool, inFront: Bool, found: Bool, waitOver: Bool) -> TapDecision {
        if stale { return .drop }
        guard active, inFront else { return .later }
        return found || waitOver ? .open : .wait
    }

    /// Waits up to ``itemWait`` for [id] to reach the feed (after a start, as vettid-android does), then ends the wait.
    private static func wait(for id: String, token: Int, feed: FeedManager, taps: NotificationOpenInbox) {
        Task { @MainActor in
            let clock = ContinuousClock()
            let end = clock.now.advanced(by: itemWait)
            while !feed.items.contains(where: { $0.itemID == id }), clock.now < end, taps.isWaiting(token) {
                try? await Task.sleep(for: .milliseconds(250))
            }
            taps.waitEnded(token)
        }
    }
}

/// The release gate replaces the shell and keeps its path: what the notifications said is taken away, and every request screen
/// the path keeps comes back settling (``ShellModel/markApprovalsCovered()``).
struct GateCoversShell: ViewModifier {
    let notifications: AppNotifications?
    /// What the gate does to the shell's path (``ShellModel/markApprovalsCovered()``).
    let markPath: () -> Void

    func body(content: Content) -> some View {
        content.onAppear {
            notifications?.covered()
            markPath()
        }
    }
}

/// The shell is mounted while this is on screen: a tap offered while none is (a cold start, the unlock screen, the release
/// gate) waited for it.
struct ShellMounted: ViewModifier {
    let taps: NotificationOpenInbox

    func body(content: Content) -> some View {
        content
            .onAppear { taps.shellMounted += 1 }
            .onDisappear { taps.shellMounted -= 1 }
    }
}
