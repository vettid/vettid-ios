import Foundation
import VettIDData
import VettIDVault

/// Posts and removes ``LocalNotification``s (``SystemNotificationPoster`` on the iPhone; a list in tests).
@MainActor
public protocol NotificationPoster: AnyObject {
    /// Posts [n]; [added] is told once whether the center took it and it still stands (not removed while it was added).
    func post(_ n: LocalNotification, added: @escaping @MainActor (Bool) -> Void)

    /// Removes the notifications [ids], delivered or pending.
    func remove(_ ids: [String])

    /// Removes every feed item notification still showing, whoever posted it (a process that ended with the vault open
    /// leaves them behind). Notifications that are not a feed item's are kept.
    func removeLeftovers()

    /// Removes the extension's delivered notifications of [itemIDs], found by the extension's mark and the item's key (their
    /// identifiers are the system's); the app's own notifications and other items' stay.
    func removeExtensionCopies(ofItems itemIDs: Set<String>)
}

extension NotificationPoster {
    func post(_ n: LocalNotification) { post(n, added: { _ in }) }
}

/// Turns the feed into notifications (ANDROID-PLAN §4 Notification modes 7 and 8; IOS-PLAN §6.7). One per item, updated in
/// place for a batch without alerting again, removed when the item is read, archived or deleted on any device; every item
/// notification is removed when the feed is forgotten (the vault locked, was held or wiped). Only arrivals notify (a live
/// event or a catch-up, never a full read), so nothing missed while the vault was locked, held or due is replayed, except
/// the asks still waiting when a passed check ends the held or due state in an open session, which arrive once
/// (``FeedManager/replayWaitingAsks(_:)``; ANDROID-PLAN 0.1.132 Notifications 7). Nothing about the
/// screen in front is notified: the Notifications list, or the screen the item opens. Nothing here is kept on disk.
///
/// iOS before Apple push (IOS-PLAN ID12): the feed is collected only while the app is in the foreground, so these show as
/// banners while the app is open on another screen; phase P brings the same content to the notification service
/// extension. Mirrors the feed part of vettid-android `FeedNotifier`; the vault's own state notices (locked, daily check
/// due, the clone alarm while held) are not posted on iOS yet.
@MainActor
public final class FeedNotifier {
    private let poster: any NotificationPoster
    private let previews: @MainActor () -> NotificationPreviews
    private let open: @MainActor () -> Bool
    private let active: @MainActor () -> Bool
    private let visible: @MainActor () -> NotifyVisible?
    private let allowed: @MainActor () -> Bool
    private let names: @MainActor () -> FeedNames
    private let messageText: @MainActor (_ connectionID: String, _ messageID: String) -> String?
    /// Reads the votes list afresh: true when the read went through, so that ``FeedNames/votesGaveUp`` is the vault's state
    /// after a `vote.result` item arrived.
    private let refreshVotes: @MainActor () async -> Bool
    private let voteListWait: Duration
    /// For tests only: told with the item's id when a `vote.result`'s list read has ended (after its posting, or none).
    var readEndedHook: (@MainActor (String) -> Void)?
    /// Whether the notification service extension already notified the item (its ledger of HMACs, IOS-PLAN §6.9; PUSH-GATEWAY §11.2
    /// step 5): such an item is not posted again by an arrival (a replay of a waiting ask is posted all the same). Asked off the
    /// main actor and bounded in time by the caller; none: every item posts.
    private let alreadyNotified: (@MainActor (_ itemID: String) async -> Bool)?
    /// The arrivals waiting for that answer, in arrival order, the newest per item: an item that arrives again while its answer is
    /// awaited takes the later place with its newer content; one read, archived or deleted meanwhile, or whose feed is forgotten, is
    /// dropped. An arrival is decided, in order, once every arrival before it is.
    private var asking: [Asked] = []

    private struct Asked {
        let token: Int
        let item: FeedItem
        var notified: Bool?
    }

    private var askedCount = 0
    /// The ``hides(itemID:kind:ref:connectionID:wait:)`` calls waiting for the ledger's answer on an item, by number.
    private var decisionWaiters: [Int: (id: String, continuation: CheckedContinuation<Void, Never>)] = [:]
    private var decisionCount = 0
    /// The unread items and the ids of the other items of the last ``itemsChanged(_:)``, to tell what left since.
    private var lastActive: [String: FeedItem] = [:]
    private var lastInactive = Set<String>()
    /// The item notifications this process posted that may still show.
    private(set) var posted = Set<String>()
    /// Each posted notification's posting, numbered in order: a notification replaced in place gets a new one.
    private var postings: [String: Int] = [:]
    /// When each current posting was made (IOS-PLAN 0.1.96 §4.12: an owed request's presentation is waited for 3 s after it).
    private var postedAt: [String: Date] = [:]
    private var postingCount = 0
    /// The items whose latest arrival got an alerting (not passive) notification, until the in-app banner asks
    /// (``takeAlerted(_:)``) or the item's next arrival: an update of a batch's notification does not alert, and nothing is
    /// posted while notifications are not allowed or the Notifications list is in front.
    private(set) var alerted = Set<String>()
    /// The items whose alerting notification is being added to the center, and the banner's asks waiting for the answer.
    private var adding: [String: Int] = [:]
    private var adds = 0
    /// The items whose `vote.result` passive (list only) notification is being added, by the add's number: until the center answers
    /// it is not known to stand, so the extension's notification is not hidden past the bound for it.
    private var addingPassive: [String: Int] = [:]
    /// The items posted passively of which no add is known to stand yet: a rejected update in place of such an item leaves nothing of
    /// this process showing (the add it updated may have been rejected too, its answer overtaken).
    private var passiveUnconfirmed = Set<String>()
    /// The items dropped from ``posted`` that way while an overtaken add of theirs was still unanswered: if that add stands after all,
    /// the item is posted again.
    private var passiveDropped = Set<String>()
    /// The ``hides(itemID:kind:ref:connectionID:wait:)`` calls under way, by item, and the items among them read, archived or deleted,
    /// or whose feed was forgotten, meanwhile: the extension's notification of such an item is hidden (it would otherwise be listed
    /// after the removal of its copies has passed it by).
    private var hiding: [Int: String] = [:]
    private var goneWhileHiding = Set<Int>()
    private var hideCount = 0
    /// How many times each item with a read under way was removed (or the feed forgotten) since it began; a read ending after one posts nothing.
    private var removals: [String: Int] = [:]
    /// How many votes list reads (and the posts after them) are under way for a `vote.result`, by item: the item's notification is
    /// not posted yet, but will be.
    private var reading: [String: Int] = [:]
    private var waiters: [String: [CheckedContinuation<Bool, Never>]] = [:]
    /// Whether the iPhone's settings let a notification alert now (banners on), read when asked.
    private let canAlert: @MainActor () async -> Bool
    /// The choice the notifications showing were built with (read at start, then each choice told).
    private var shownWith: NotificationPreviews

    /// [open]: the vault is open on this phone and not held or due (§3.6.3). [active]: the app is in the foreground and
    /// active; nothing is posted otherwise (owner decision of 2026-11-02). [visible]: the screen in front; nil when the
    /// app is not active. [allowed]: the member allowed notifications for VettID (the iPhone's Settings decide, and turn
    /// them off). [names] and [messageText]: from the app's in-memory caches.
    public init(
        poster: any NotificationPoster,
        previews: @escaping @MainActor () -> NotificationPreviews,
        open: @escaping @MainActor () -> Bool,
        active: @escaping @MainActor () -> Bool = { true },
        visible: @escaping @MainActor () -> NotifyVisible?,
        allowed: @escaping @MainActor () -> Bool,
        names: @escaping @MainActor () -> FeedNames,
        messageText: @escaping @MainActor (_ connectionID: String, _ messageID: String) -> String?,
        refreshVotes: @escaping @MainActor () async -> Bool,
        voteListWait: Duration,
        canAlert: @escaping @MainActor () async -> Bool = { true },
        alreadyNotified: (@MainActor (_ itemID: String) async -> Bool)? = nil
    ) {
        self.alreadyNotified = alreadyNotified
        self.canAlert = canAlert
        self.refreshVotes = refreshVotes
        self.voteListWait = voteListWait
        self.poster = poster
        self.previews = previews
        self.open = open
        self.active = active
        self.visible = visible
        self.allowed = allowed
        self.names = names
        self.messageText = messageText
        shownWith = previews()
    }

    /// At launch the vault is not open yet: every item notification still showing outlived the open vault of an earlier
    /// process, and goes (ANDROID-PLAN §4 Notification modes 8).
    public func start() {
        if !open() { poster.removeLeftovers() }
    }

    /// How long a `vote.result` waits for the votes list read before it is titled generically (VAULT-MESSAGING 0.83.6
    /// §10.19.6 step 4: the item carries no check state, the list does).
    public nonisolated static let defaultVoteListWait: Duration = .seconds(3)

    /// A waiting ask replayed after a passed owner check (``FeedManager/onWaitingAsk``; ANDROID-PLAN 0.1.132
    /// Notifications 7): any notification still posted under its `item_id` goes first, then it is posted as a new arrival
    /// (a fresh alert, not an update), with the skips of every arrival (the screen in front, the Notifications list).
    /// Returns the posting it made, nil when it made none now (skipped; or a `vote.result`, posted after its list read): an
    /// owed ask waits only for a posting of this replay, never for one already handed over.
    @discardableResult
    public func replayed(_ item: FeedItem) -> Int? {
        // Skipped (the Notifications list or its screen in front): the one posted stays as it is.
        guard NotificationMapping.category(item) != nil, notifiable(item) else { return nil }
        dropAsking(item.itemID)
        if posted.remove(item.itemID) != nil { poster.remove([item.itemID]) }
        return arrive(item, replay: true)
    }

    /// A new or changed unread item (``FeedManager/onArrival``). A `vote.result` is the give-up item only by its vote's state
    /// in the list, and that list may be older than the item (a re-check's verdict, or the vault giving up on its own
    /// clock): the list is read again first, at most ``defaultVoteListWait``; if that does not go through, the generic
    /// "Vote results are out".
    public func arrived(_ item: FeedItem) { arrive(item, replay: false) }

    /// [replay]: a waiting ask replayed after a passed check, marked so in its notification (IOS-PLAN §6.7, 0.1.76).
    /// Returns the posting made now (nil: none, or a `vote.result`'s, made after its list read).
    @discardableResult
    private func arrive(_ item: FeedItem, replay: Bool) -> Int? {
        // This arrival replaces the last one's mark.
        alerted.remove(item.itemID)
        guard NotificationMapping.category(item) != nil, notifiable(item) else { return nil }
        // An item the extension notified is not posted again (a replay is posted on purpose). The answer is waited for off the main
        // actor, so nothing is returned now.
        if !replay, let alreadyNotified {
            let id = item.itemID
            askedCount += 1
            let token = askedCount
            asking.removeAll { $0.item.itemID == id }
            asking.append(Asked(token: token, item: item, notified: nil))
            // The earlier arrival of this item may have been all the ones answered behind it were waiting for.
            decideAnswered()
            Task { [weak self] in
                let notified = await alreadyNotified(id)
                self?.answered(token, notified: notified)
            }
            return nil
        }
        return go(item, replay: replay)
    }

    /// The ledger's answer for the arrival [token]; the arrivals answered at the front are decided, in order.
    private func answered(_ token: Int, notified: Bool) {
        guard let at = asking.firstIndex(where: { $0.token == token }) else { return }
        asking[at].notified = notified
        decideAnswered()
    }

    /// Decides the arrivals answered at the front of the queue, in order. Also run after an arrival is removed from the queue: the
    /// ones answered behind it were only waiting for it.
    private func decideAnswered() {
        while let first = asking.first, let skip = first.notified {
            asking.removeFirst()
            let id = first.item.itemID
            if !skip { _ = go(first.item, replay: false) }
            // A `vote.result` is posted after its list read: its waiters are told then.
            if skip || first.item.kind != "vote.result" || previews() == .nothing { resolveDecision(id) }
            // Decided: a banner's ask waiting for this item is answered by what was posted, or none.
            if adding[id] == nil, first.item.kind != "vote.result" || skip { resolveWaiters(id, false) }
        }
    }

    /// Wakes the hide asks waiting on [id]'s decision.
    private func resolveDecision(_ id: String) {
        for (n, w) in decisionWaiters where w.id == id {
            decisionWaiters[n] = nil
            w.continuation.resume()
        }
    }

    private func resolveWaiters(_ id: String, _ answer: Bool) {
        for w in waiters.removeValue(forKey: id) ?? [] { w.resume(returning: answer) }
    }

    /// An arrival still waiting for the ledger is replaced by a replay, which is posted at once.
    private func dropAsking(_ id: String) {
        guard asking.contains(where: { $0.item.itemID == id }) else { return }
        asking.removeAll { $0.item.itemID == id }
        resolveWaiters(id, false)
        resolveDecision(id)
        decideAnswered()
    }

    private func go(_ item: FeedItem, replay: Bool) -> Int? {
        guard item.kind == "vote.result", previews() != .nothing else { return deliver(item, votesFresh: true, replay: replay) }
        let refresh = refreshVotes
        let wait = voteListWait
        reading[item.itemID, default: 0] += 1
        let removedBefore = removals[item.itemID, default: 0]
        Task { [weak self] in
            let fresh = await Self.within(wait, refresh)
            // The item may have been read, archived or deleted, or the feed forgotten, while the list was read: no notification
            // is posted for it then.
            if let self, self.removals[item.itemID, default: 0] == removedBefore {
                self.deliver(item, votesFresh: fresh, replay: replay)
            }
            self?.readEnded(item.itemID)
        }
        return nil
    }

    /// A `vote.result`'s list read ended and its notification was posted, or dropped.
    private func readEnded(_ id: String) {
        if let n = reading[id], n > 1 { reading[id] = n - 1 } else { reading[id] = nil; removals[id] = nil }
        resolveDecision(id)
        readEndedHook?(id)
    }

    /// How long ``hides(itemID:kind:ref:connectionID:wait:)`` waits for the extension's ledger on an item (the notification center's
    /// `willPresent` must answer within a moment).
    public nonisolated static let defaultHideWait: Duration = .seconds(2)

    /// Whether the notification service extension's notification [userInfo] is hidden while the app is in front: only when this
    /// process has posted that item itself, or the item's screen (or the Notifications list) is in front, where the bell and the screen
    /// show it. Any other shows with the usual options (the app's own notifier skips an item the extension notified, so it would show
    /// nowhere), and so does one that names no item (a lock or check notice, the alarm in its public form). An arrival of the item
    /// still waiting for the ledger is not counted here: see ``hides(itemID:kind:ref:connectionID:wait:)``.
    public func hides(_ userInfo: [AnyHashable: Any]) -> Bool {
        hidesNow(
            itemID: userInfo[PushPayload.itemKey] as? String, kind: userInfo[PushPayload.kindKey] as? String,
            ref: userInfo[PushPayload.refKey] as? String, connectionID: userInfo[PushPayload.connectionKey] as? String
        )
    }

    /// ``hides(_:)`` for the marks already read out of the `userInfo` (they cross to the main actor; the `userInfo` itself does not).
    /// An arrival of the item still waiting for the extension's ledger is waited for, at most [wait]: the app posts it only when the
    /// ledger says the extension did not notify it, and only then is the extension's notification hidden (else the item would show
    /// nowhere); the add of the app's own notification is waited for too, within the same bound, and a failed add shows the
    /// extension's. At the bound, what is known then decides: an item whose ledger answer is not in is not counted as posted (the
    /// extension's notification shows unless the screen in front already shows the item); an item whose alerting add is still
    /// unanswered is not counted as posted either, so the extension's notification shows: a late-rejected alerting add then cannot
    /// leave no banner at all (chosen; not in the spec). An update in place and a passive post other than a `vote.result`'s
    /// count as posted at once; a `vote.result`'s passive add is waited for like an alerting one.
    public func hides(
        itemID: String?, kind: String?, ref: String?, connectionID: String?, wait: Duration = FeedNotifier.defaultHideWait
    ) async -> Bool {
        if let id = itemID {
            hideCount += 1
            let call = hideCount
            hiding[call] = id
            defer {
                hiding[call] = nil
                goneWhileHiding.remove(call)
            }
            // The ledger's answer, then the add of the notification the app posts: both within the one bound.
            let deadline = ContinuousClock.now.advanced(by: wait)
            while !goneWhileHiding.contains(call), awaitingOutcome(id) {
                let left = deadline - ContinuousClock.now
                guard left > .zero else { break }
                await decided(id, within: left)
            }
            // Read, archived or deleted on any device, or the feed forgotten, during the wait: nothing names the item any more.
            if goneWhileHiding.contains(call) { return true }
        }
        // At the bound an add still unanswered is not known to stand: only the screen in front hides then.
        let unanswered = itemID.map { adding[$0] != nil || addingPassive[$0] != nil } ?? false
        return hidesNow(itemID: itemID, kind: kind, ref: ref, connectionID: connectionID, countingPosted: !unanswered)
    }

    /// Whether [id]'s arrival waits for the ledger's answer, or its `vote.result` for its list read, or its notification is being
    /// added to the center (posted only once it stands).
    private func awaitingOutcome(_ id: String) -> Bool {
        if adding[id] != nil || addingPassive[id] != nil { return true }
        return !posted.contains(id) && (reading[id] != nil || asking.contains { $0.item.itemID == id })
    }

    /// Returns when [id]'s arrival is decided (posted, skipped or dropped), or after [wait].
    private func decided(_ id: String, within wait: Duration) async {
        decisionCount += 1
        let n = decisionCount
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            decisionWaiters[n] = (id, c)
            Task { [weak self] in
                try? await Task.sleep(for: wait)
                if let w = self?.decisionWaiters.removeValue(forKey: n) { w.continuation.resume() }
            }
        }
    }

    private func hidesNow(
        itemID: String?, kind: String?, ref: String?, connectionID: String?, countingPosted: Bool = true
    ) -> Bool {
        guard let id = itemID else { return false }
        if countingPosted, posted.contains(id) { return true }
        switch visible() {
        case nil: return false
        case .notifications: return true
        case .target(let t):
            guard let kind else { return false }
            let item = FeedItem(
                itemID: id, seq: 0, kind: kind, at: "", status: FeedManager.statusActive, connectionID: connectionID, ref: ref
            )
            return FeedKinds.target(item) == t
        }
    }

    /// Whether this process's notification [id] may still show: posted, and not removed since (its item read, archived or
    /// deleted, the feed cleared, or the app answered it with no presentation). Read when a request's notification ends its
    /// wait (IOS-PLAN 0.1.95 §4.12).
    public func isPosted(_ id: String) -> Bool { posted.contains(id) }

    /// The posting of this process's notification [id] while it may still show (``isPosted(_:)``): a notification replaced in
    /// place since has another.
    public func posting(_ id: String) -> Int? { posted.contains(id) ? postings[id] : nil }

    /// When [posting] of [id] was posted by this notifier, while it is the current one.
    public func postedAt(_ id: String, posting: Int) -> Date? { self.posting(id) == posting ? postedAt[id] : nil }

    /// Removes the notification [id] (the app answered it with no presentation, IOS-PLAN 0.1.95 §4.12).
    public func remove(_ id: String) {
        posted.remove(id)
        passiveUnconfirmed.remove(id)
        passiveDropped.remove(id)
        postings[id] = nil
        postedAt[id] = nil
        forget([id])
        poster.remove([id])
    }

    /// Removes the notification [id] only while it is still [posting]: an answer for a notification replaced in place since
    /// leaves the new one.
    public func remove(_ id: String, posting: Int) {
        guard self.posting(id) == posting else { return }
        remove(id)
    }

    /// Whether the latest arrival of [itemID] got an alerting notification (a banner and a sound while the app is open), and
    /// forgets it: asked by the in-app banner for a request arriving while another request's banner shows, which replaces that
    /// banner only when its own notification shows none (IOS-PLAN 0.1.95 §4.12; a batch's later ask updated in place shows
    /// none).
    /// "Alerting" means the center took the notification and the iPhone's settings let it show a banner now (read here), not
    /// that it was asked for; an add still under way is waited for.
    public func takeAlerted(_ itemID: String) async -> Bool {
        let posted: Bool
        if alerted.remove(itemID) != nil {
            posted = true
        } else if adding[itemID] != nil || asking.contains(where: { $0.item.itemID == itemID }) {
            // An add under way, or an arrival whose ledger answer is not in yet: not "none shows" while it is undecided.
            posted = await withCheckedContinuation { waiters[itemID, default: []].append($0) }
        } else {
            posted = false
        }
        guard posted else { return false }
        return await canAlert()
    }

    /// The center answered the add of [id]'s alerting notification.
    /// Only the current add of the item counts: an earlier one that ends after a re-arrival started another changes nothing.
    private func addEnded(_ id: String, kind: String, generation: Int, _ stands: Bool) {
        guard adding[id] == generation else { return }
        adding[id] = nil
        // The add failed: nothing of this process shows, so the extension's notification of the item must not be hidden.
        if !stands { posted.remove(id) }
        if stands { removeExtensionCopy(id, kind: kind) }
        passiveUnconfirmed.remove(id)
        defer { resolveDecision(id) }
        if let asking = waiters.removeValue(forKey: id), !asking.isEmpty {
            for w in asking { w.resume(returning: stands) }
        } else if stands {
            alerted.insert(id)
        }
    }

    /// The center answered the add of [id]'s passive notification (the current one only). A rejected add leaves nothing of this
    /// process showing; the extension's notification, held back while the add was unanswered, then shows if it is still waiting.
    /// A rejected update in place leaves the item posted while an earlier add of it is known to stand; when none is (two arrivals
    /// before the first add was answered, both rejected), nothing shows and the item is no longer counted as posted.
    private func passiveAddEnded(_ id: String, kind: String, generation: Int, update: Bool, _ stands: Bool) {
        // Any add of the item that stands, an overtaken one included, shows a notification of it.
        if stands, posted.contains(id) {
            passiveUnconfirmed.remove(id)
        } else if stands, passiveDropped.remove(id) != nil {
            posted.insert(id)
            removeExtensionCopy(id, kind: kind)
        }
        guard addingPassive[id] == generation else { return }
        addingPassive[id] = nil
        if stands {
            removeExtensionCopy(id, kind: kind)
        } else if !update || passiveUnconfirmed.contains(id) {
            posted.remove(id)
            if passiveUnconfirmed.remove(id) != nil, update { passiveDropped.insert(id) }
        }
        resolveDecision(id)
    }

    /// Once the center took this process's notification of a `vote.result`, the extension's notification of the item goes (the poster
    /// finds it by the extension's mark and the item's key: a wake's main content keeps the identifier the system assigned): one that
    /// showed past the hide bound must not stay next to the app's own. The summary stays. Only a `vote.result` (chosen; not in the spec).
    /// Narrow window: an add accepted before the center stored the extension's copy leaves it.
    private func removeExtensionCopy(_ id: String, kind: String) {
        guard kind == "vote.result" else { return }
        poster.removeExtensionCopies(ofItems: [id])
    }

    private func forget(_ ids: some Sequence<String>) {
        for id in ids {
            alerted.remove(id)
            adding[id] = nil
            addingPassive[id] = nil
            for w in waiters.removeValue(forKey: id) ?? [] { w.resume(returning: false) }
            resolveDecision(id)
        }
    }

    /// [work]'s answer, or false when it takes longer than [wait]. The first of the two wins and the caller does not wait
    /// for the other: a read queued behind earlier reads (or one that ignores cancellation) cannot hold the cap past [wait].
    private static func within(_ wait: Duration, _ work: @escaping @MainActor () async -> Bool) async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let race = Race(continuation)
            Task { @MainActor in race.finish(await work()) }
            Task { @MainActor in
                try? await Task.sleep(for: wait)
                race.finish(false)
            }
        }
    }

    /// A continuation resumed once, by whichever answer comes first.
    @MainActor
    private final class Race {
        private var continuation: CheckedContinuation<Bool, Never>?

        init(_ continuation: CheckedContinuation<Bool, Never>) { self.continuation = continuation }

        func finish(_ answer: Bool) {
            continuation?.resume(returning: answer)
            continuation = nil
        }
    }

    /// Returns the posting made (nil: none).
    @discardableResult
    private func deliver(_ item: FeedItem, votesFresh: Bool, replay: Bool) -> Int? {
        // Looked at again: the item may have been read, or its screen opened, while the list was read.
        guard let category = NotificationMapping.category(item), notifiable(item) else { return nil }
        let p = previews()
        let text: String? = if p == .namesAndText, item.kind == "message.received", let c = item.connectionID, let m = item.ref {
            messageText(c, m)
        } else {
            nil
        }
        // Nothing names anyone with "Nothing": the names are not read.
        var names = p == .nothing ? FeedNames() : names()
        if !votesFresh { names.votesGaveUp = [] }
        var n = NotificationContent.of(item, category: category, previews: p, names: names, messageText: text)
        if let ref = item.ref, FeedAsks.approvalKey(item.kind, ref: ref) != nil {
            // A batch's item whose count is 2 or more announces a later ask (VAULT-MESSAGING §10.4.1), judged by its own `ref`.
            let later = FeedAsks.askKinds.contains(item.kind) ? item.count.flatMap { $0 >= 2 ? $0 : nil } : nil
            n.request = RequestMark(kind: item.kind, ref: ref, connectionID: item.connectionID, replay: replay, laterAsk: later)
        }
        n.update = posted.contains(item.itemID)
        posted.insert(item.itemID)
        passiveDropped.remove(item.itemID)
        postingCount += 1
        postings[item.itemID] = postingCount
        postedAt[item.itemID] = Date()
        n.posting = postingCount
        if postings.count > posted.count * 2 + 64 {
            postings = postings.filter { posted.contains($0.key) }
            postedAt = postedAt.filter { posted.contains($0.key) }
        }
        // An update in place, or a passive notification, shows no banner (IOS-PLAN 0.1.95 §4.12): an earlier alerting add of the item
        // still under way no longer tells the in-app banner that its notification shows one, and its answer is not this posting's.
        let alerting = !n.update && category.level != .passive
        if alerting { alerted.remove(item.itemID) } else { forget([item.itemID]) }
        let posting = postingCount
        let id = item.itemID
        adds += 1
        let generation = adds
        guard alerting else {
            // Only a `vote.result`'s passive add is tracked: an update in place of a batch's later ask has its own willPresent waiting
            // up to 2 s, and its unanswered add would hold up the extension's copy (IOS-PLAN §4.12) (chosen; not in the spec).
            if item.kind == "vote.result" {
                if !n.update { passiveUnconfirmed.insert(id) }
                addingPassive[id] = generation
                poster.post(n) { [weak self] in self?.passiveAddEnded(id, kind: item.kind, generation: generation, update: n.update, $0) }
            } else {
                poster.post(n)
            }
            return posting
        }
        // An older passive add of the item no longer speaks for it: its answer must not touch this posting.
        addingPassive[id] = nil
        passiveUnconfirmed.remove(id)
        adding[id] = generation
        poster.post(n) { [weak self] ok in self?.addEnded(id, kind: item.kind, generation: generation, ok) }
        return posting
    }

    /// The feed's items now (``FeedManager/onItems``): those read, archived or deleted here or on another device go, the
    /// notification service extension's notification of each included (its item's, found by the extension's mark and the item's key
    /// since its identifier is the system's, its extras', and the summary of its category once no unread item of the category is left:
    /// a summary holds several items and says nothing of which, so it stays while any is unread). The extension's notification of
    /// such an item still waiting for ``hides(itemID:kind:ref:connectionID:wait:)`` is hidden.
    public func itemsChanged(_ items: [FeedItem]) {
        let activeItems = items.filter { $0.status == FeedManager.statusActive }
        let active = Set(activeItems.map(\.itemID))
        let goneNow = hiding.filter { !active.contains($0.value) }
        goneWhileHiding.formUnion(goneNow.keys)
        Set(goneNow.values).forEach(resolveDecision)
        forget(alerted.union(adding.keys).union(addingPassive.keys).union(waiters.keys).filter { !active.contains($0) })
        for id in reading.keys where !active.contains(id) { removals[id, default: 0] += 1 }
        let droppedAsks = asking.filter { !active.contains($0.item.itemID) }.map(\.item.itemID)
        asking.removeAll { !active.contains($0.item.itemID) }
        for id in droppedAsks {
            resolveWaiters(id, false)
            resolveDecision(id)
        }
        decideAnswered()
        // Items that left the unread state since the last call (gone from the list, or read, archived), and those already not unread at
        // the first one (read on another device before this process saw them): the extension may have notified any of them.
        let inactive = Set(items.filter { $0.status != FeedManager.statusActive }.map(\.itemID))
        var left = items.filter { inactive.contains($0.itemID) && !lastInactive.contains($0.itemID) }
        left += lastActive.values.filter { !active.contains($0.itemID) && !inactive.contains($0.itemID) }
        lastActive = Dictionary(activeItems.map { ($0.itemID, $0) }, uniquingKeysWith: { _, new in new })
        lastInactive = inactive
        let gone = posted.subtracting(active)
        posted.subtract(gone)
        passiveUnconfirmed.subtract(gone)
        passiveDropped = passiveDropped.filter(active.contains)
        var ids = gone.sorted()
        let stillActive = Set(activeItems.compactMap { NotificationMapping.category($0) })
        for item in left {
            ids.append(PushPayload.extensionItemIdentifier(item.itemID))
            if let category = NotificationMapping.category(item), !stillActive.contains(category) {
                ids.append(PushPayload.extensionSummaryIdentifier(category))
            }
        }
        var seen = Set<String>()
        ids = ids.filter { seen.insert($0).inserted }
        if !ids.isEmpty { poster.remove(ids) }
        let copies = gone.union(left.map(\.itemID))
        if !copies.isEmpty { poster.removeExtensionCopies(ofItems: copies) }
    }

    /// The feed was forgotten (``FeedManager/onCleared``: the vault locked, was held or wiped): no notification names
    /// anything any more.
    public func cleared() {
        let waiting = asking.map(\.item.itemID)
        asking = []
        for id in waiting {
            resolveWaiters(id, false)
            resolveDecision(id)
        }
        let all = posted.sorted()
        posted = []
        passiveUnconfirmed = []
        passiveDropped = []
        goneWhileHiding.formUnion(hiding.keys)
        Set(hiding.values).forEach(resolveDecision)
        forget(alerted.union(adding.keys).union(addingPassive.keys).union(waiters.keys))
        for id in reading.keys { removals[id, default: 0] += 1 }
        if !all.isEmpty { poster.remove(all) }
        poster.removeLeftovers()
    }

    /// The app left the foreground (owner decision of 2026-11-02): every item notification goes, as at a lock, so that
    /// nothing naming anyone outlives the open session; nothing is posted until it is active again.
    public func backgrounded() { cleared() }

    /// The member chose what notifications show. A narrower choice (names and text to names, anything to nothing) removes
    /// the item notifications already showing, which show more than it allows; the next ones follow the choice.
    public func previewsChanged(_ p: NotificationPreviews) {
        let before = shownWith
        shownWith = p
        if Self.rank(p) < Self.rank(before) { cleared() }
    }

    private static func rank(_ p: NotificationPreviews) -> Int {
        switch p {
        case .nothing: 0
        case .names: 1
        case .namesAndText: 2
        }
    }

    private func notifiable(_ item: FeedItem) -> Bool {
        allowed() && active() && open() && item.status == FeedManager.statusActive && !shownOnScreen(item)
    }

    /// The Notifications screen, or the screen the item opens, is in front: the bell and the screen show it.
    private func shownOnScreen(_ item: FeedItem) -> Bool {
        switch visible() {
        case nil: false
        case .notifications: true
        case .target(let t): t == FeedKinds.target(item)
        }
    }
}
