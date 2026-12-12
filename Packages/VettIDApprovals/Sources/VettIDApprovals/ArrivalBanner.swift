import Foundation
import Observation
import VettIDData

/// The in-app banner for a new time-critical request (IOS-PLAN §4.12 and §14; ANDROID-PLAN §4 "The approvals indicator"
/// 7): at most one at a time, shown while the shell says it may, put away after its duration and by **View**, which
/// opens the banner's own request as a notification's tap does (the same inbox, so the same guards). One banner per
/// request (IOS-PLAN 0.1.95 §4.12, ``BannerChoices``): the request the banner is for gets its notification's sound and
/// no system banner, so the banner announces its text politely. There is no queue: a request arriving while another's
/// banner shows gets its system banner, unless its notification will show none, and then its banner replaces the one
/// showing. A request whose arrival was used up with no banner of either kind delivered for it (the Approvals list or a
/// request screen open, or notifications off) stays due its in-app banner, shown once the member leaves, nothing shows
/// and the gates are open, while it is open and not expired, the soonest to expire first; an ask whose own request
/// screen the member opened counts as delivered (``opened(_:gates:)``) (IOS-PLAN 0.1.96 §4.12, pending). A batch's
/// later ask gets a banner of its own, judged by its own key, whose View opens that ask: the newest time-critical one
/// of the new asks taken with its connection's changes, since a change does not name its ask; its notification, when it
/// updates one still posted, shows none, so its banner replaces one showing, its own batch's or another request's.
@MainActor
@Observable
public final class ArrivalBanner {
    /// What the banner shows: the arrival and its text.
    public struct Shown: Equatable, Sendable {
        public let arrival: ApprovalArrival
        public let text: String
    }

    public private(set) var current: Shown?
    /// Whether View and the close button take taps: not for ``armDelay`` after a banner or a swap appears. The banner pushes
    /// each screen's top bar down, so its buttons stand where the top bar's buttons were a moment before, and a tap meant for
    /// those must not land on them.
    public private(set) var armed = false
    /// Counts the arrivals the feed has told of, so that the shell takes them up when one comes.
    public private(set) var revision = 0
    /// Which banner each request gets (IOS-PLAN 0.1.95 §4.12), read by the notification center's delegate.
    @ObservationIgnored public let choices: BannerChoices

    @ObservationIgnored private var arrivals = ApprovalArrivals()
    /// The ledger of owed asks (IOS-PLAN 0.1.96 §4.12, pending): the time-critical asks whose arrival was taken (used
    /// up) and that no banner of either kind was delivered for yet (the in-app banner shown, or a notification handed
    /// over with its banner) and whose own request screen was not opened, oldest first. Bounded by the open list: an
    /// ask goes as it leaves a list that stayed loaded, or is not in it when it comes back after a drop (a lock or a
    /// hold). It outlives the app lock, a hold and a cleared feed; a wipe clears it (``forget()``). Each
    /// ``update(entries:mayShow:onlyInactive:active:forgets:loaded:text:)`` offers the one due its in-app banner soonest to expire
    /// (``nextDue()``).
    @ObservationIgnored var due: [Shown] = []
    /// The asks whose notifier read (``alerted``) is under way, by the read's number, and those of them whose system choice was
    /// released meanwhile: the read's answer is stale for those.
    @ObservationIgnored private var asking: [String: Int] = [:]
    @ObservationIgnored private var askedStale: Set<String> = []
    /// The owed asks a passed check's replay is posting again, by the read's number (``replaying(kind:ref:itemID:)``).
    @ObservationIgnored private var replays: [String: Int] = [:]
    /// The posting each replay waits for (nil inside: not known, any handoff of its key settles it).
    @ObservationIgnored private var replayPostings: [String: Int?] = [:]
    @ObservationIgnored private var reads = 0
    /// The asks whose notification shows no banner, by the notifier's read: their banner replaces the one showing at the next
    /// update.
    @ObservationIgnored private var replacing: Set<String> = []
    /// The asks a passed check's replay named, not listed yet (``waitingAsk(kind:ref:itemID:)``): their items, by key.
    @ObservationIgnored private var named: [String: String] = [:]
    /// Listed after a passed check, not reconciled yet (``waitingList(_:)``): kept across a hold until reconciled or replaced.
    @ObservationIgnored private var listedAfterCheck: Set<String> = []
    /// Of those, the asks whose replay the release check holds (``heldReplays(_:)``): owed only once released or dropped.
    @ObservationIgnored private var held: Set<String> = []
    /// The batches the replay named, by their first ask's key (``credited(_:)``).
    @ObservationIgnored var batches: [String: ReplayedBatch] = [:]
    /// The asks whose own request screen the member opened (``opened(_:)``): delivered, as a banner would be.
    @ObservationIgnored private var seen: Set<String> = []
    /// The arrival order of the asks in the ledger, so that one put back keeps its place.
    @ObservationIgnored private var order: [String: Int] = [:]
    @ObservationIgnored private var arrivalCount = 0
    /// A passed daily check's replay is under way (``replayBarrier(_:)``): no owed banner shows until it settles.
    @ObservationIgnored private var barrier = false
    /// The feed said the replay has posted (``replayBarrier(_:)`` false): the barrier comes down once its postings settled.
    @ObservationIgnored private var barrierEnding = false
    /// Watches a presentation over the shell while asks are due, and asks for an update when it ends.
    @ObservationIgnored private var watching: Task<Void, Never>?
    /// Counts the resets and the feed's clears: a notifier read begun before one does nothing after it.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var arming: Task<Void, Never>?
    @ObservationIgnored private let now: @MainActor () -> Date
    @ObservationIgnored private let covered: @MainActor () -> Bool
    @ObservationIgnored private let presented: @MainActor () -> Bool
    @ObservationIgnored private let blocked: @MainActor () -> Bool
    @ObservationIgnored private let taps: NotificationOpenInbox
    @ObservationIgnored private let assistive: @MainActor () -> Bool
    @ObservationIgnored private let announce: @MainActor (String) -> Void
    @ObservationIgnored private let alerted: @MainActor (String) async -> Bool
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void

    /// [taps]: where View goes (the notification's inbox). [assistive]: VoiceOver or Switch Control is running. [announce]:
    /// speaks a text politely. [alerted]: whether the item's latest arrival got a notification that shows a banner (the
    /// notifier's `takeAlerted`), asked for a request arriving while another's banner shows. [covered]: the app lock covers the
    /// app now, read live (the environment's value can lag the lock by an update). [presented]: a sheet, a full-screen cover or
    /// an alert is presented over the shell now, read live, so that the banner, at the top of the shell, would be under it
    /// (IOS-PLAN §4.12, "the banner unable to show in the front window"). [blocked]: the vault locked, held or due, or the app
    /// lock covering the app, read live, for every banner as it shows. [sleep]: how time passes (a test's own). [choices]: the
    /// choices, with their own wait (by default over [now]).
    public init(
        taps: NotificationOpenInbox,
        assistive: @escaping @MainActor () -> Bool = { false },
        announce: @escaping @MainActor (String) -> Void = { _ in },
        alerted: @escaping @MainActor (String) async -> Bool = { _ in false },
        covered: @escaping @MainActor () -> Bool = { false },
        presented: @escaping @MainActor () -> Bool = { false },
        blocked: @escaping @MainActor () -> Bool = { false },
        now: @escaping @MainActor () -> Date = { Date() },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        choices: BannerChoices? = nil
    ) {
        self.choices = choices ?? BannerChoices(now: now)
        self.taps = taps
        self.assistive = assistive
        self.announce = announce
        self.alerted = alerted
        self.covered = covered
        self.presented = presented
        self.blocked = blocked
        self.now = now
        self.sleep = sleep
        self.choices.onRelease = { [weak self] in self?.released($0) }
        self.choices.onSettled = { [weak self] keys, posting in self?.settled(keys, posting: posting) }
        self.choices.owed.isOwed = { [weak self] key in self?.due.contains { $0.arrival.key == key } ?? false }
    }

    /// The feed's new item (``FeedManager/onArrival``); a replayed waiting ask is never passed here.
    public func arrived(kind: String, ref: String?, itemID: String) {
        fillItem(FeedAsks.approvalKey(kind, ref: ref), itemID)
        arrivals.arrived(kind: kind, ref: ref, itemID: itemID, at: now())
        if arrivals.isWaiting { revision += 1 }
    }

    /// The feed's items changed (``FeedManager/onItems``): a later ask in a connection's batch (VAULT-MESSAGING §10.4.1) is an
    /// arrival of its own even when the item was read, and a full read or a replay is none.
    public func itemsChanged(_ items: [ArrivalFeedItem]) {
        for change in arrivals.itemsChanged(items, at: now()) { choices.laterSeen(change) }
        if arrivals.isWaiting { revision += 1 }
    }

    /// The feed was cleared (a lock, a hold): its batch changes go with their counts, in the choices too, and what was in
    /// flight. The ledger stays, checked against the open list when it comes back.
    public func feedCleared() {
        arrivals.forgetFeed()
        choices.feedCleared()
        endInFlight()
        takeDown(gate: true)
    }

    /// Takes up the arrivals whose entries are in [entries]. [mayShow]: the member is on another screen and nothing holds the
    /// banner back (``ArrivalGates``); when it is false whatever shows goes (back to the ledger if it could not be seen yet) and
    /// the arrivals are used up with the system banner, each staying due its in-app banner in the ledger until a banner of
    /// either kind is delivered for it. [forgets]: the approvals' drop count (``ApprovalsRepository/forgetCount``), which tells an entry answered or
    /// expired from one dropped with the list. [text]: the line for an arrival. The newest of several shows; each arrival taken
    /// gets its choice (``BannerChoices``), and one whose notification's wait already ended gets no banner. With nothing
    /// showing and the gates open, the ask owed its in-app banner soonest to expire shows (``nextDue()``; chosen; not
    /// in the spec). A sheet, a cover or
    /// an alert presented over the shell, read live here and again as a banner shows, counts as a gate that says no.
    /// [onlyInactive]: the one gate that says no is the scene not being active. Then an arrival whose key has no choice is not
    /// used up: it stays waiting, and shows when the scene is active again, within the time an arrival waits (chosen; not in
    /// the spec: its notification's wait, ended with the scene inactive, was removed and recorded no choice).
    /// [active]: the scene is active; when it is not, the presentation over the shell is not watched.
    /// [loaded]: the open list is known (``ApprovalsRepository/listLoaded``); an owed ask is pruned only against a known list.
    public func update(
        entries: [PendingApproval], mayShow: Bool, onlyInactive: Bool = false, active: Bool = true, forgets: Int = 0,
        loaded: Bool = true, text: (ApprovalArrival) -> String
    ) {
        let open = mayShow && !covered() && !presented()
        let hold = !open && onlyInactive && !covered() && !presented()
        let choices = choices
        let taken = arrivals.takeAll(entries, now: now(), holding: { hold && choices.choices[$0] == nil })
        choices.listed(entries, forgets: forgets)
        laterAsksTaken(taken)
        choices.gatesOpen = open
        for k in taken.quiet { choices.choose(k, .system) }
        record(taken.others + taken.arrivals + namedListed(entries, loaded: loaded), entries: entries, loaded: loaded, text: text)
        if active, !covered(), presented(), !due.isEmpty { watchPresentation() } else { stopWatching() }
        let replace = replacing
        replacing = []
        guard open else {
            for f in taken.arrivals { choices.choose(f.key, .system, listOnly: true) }
            return takeDown(gate: true)
        }
        if let c = current, !entries.contains(where: { $0.key == c.arrival.key }) { dismiss() }
        let fresh = taken.arrivals.filter { choices.choices[$0.key] != .system && !delivered($0.key) }
        if let last = fresh.last {
            for f in fresh.dropLast() { choices.choose(f.key, .system) }
            arrive(Shown(arrival: last, text: text(last)))
        }
        offer(replacing: replace)
    }

    /// With the gates open: an ask whose notification shows no banner replaces the one showing; else, with nothing showing,
    /// the ask due its in-app banner soonest to expire shows.
    private func offer(replacing replace: Set<String>) {
        // Its own notification may be the one waiting for this choice: only the list is read.
        let replacing = due.last { s in
            let key = s.arrival.key
            return replace.contains(key) && choices.choices[key] == nil && choices.isOpen(key)
        }
        if let s = replacing {
            show(s)
        } else if current == nil, let s = nextDue() {
            show(s, reclaim: true)
        }
    }

    /// The newest arrival taken, with the gates open: it shows, or, with another request's banner showing, it gets its system
    /// banner unless its notification will show none.
    private func arrive(_ s: Shown) {
        guard current != nil else { return show(s) }
        // Another request's banner shows, and there is no queue: this one gets its system banner, unless its notification will
        // show none (notifications not allowed, the banner style None, none posted); then its banner replaces the one showing.
        // "Shows none" is the notifier's answer: not posted, or posted with the iPhone's banners off (chosen; not in the spec).
        // An entry kept before its feed item, while another request's banner shows, may be asked about before its notification's
        // add has begun: the notifier then answers that none shows, and its banner replaces the one showing rather than its
        // getting a system banner. Accepted: it still gets one banner, the in-app one, and its notification then the sound and
        // the list only; the banner it replaced was shown.
        let key = s.arrival.key
        let ask = alerted
        let sleep = sleep
        let generation = generation
        reads += 1
        let read = reads
        asking[key] = read
        // The read has a limit (``readLimit``): past it, it is no longer in flight, and its answer, when it comes, is not read.
        Task { [weak self] in
            do { try await sleep(Self.readLimit) } catch { return }
            guard let self, asking[key] == read else { return }
            asking[key] = nil
            askedStale.remove(key)
            revision += 1
        }
        Task { [weak self] in
            let banners = await ask(s.arrival.itemID)
            // A read begun before a reset or a clear (the shell mounted again), or past its limit, does nothing.
            guard let self, generation == self.generation, asking[key] == read else { return }
            asking[key] = nil
            // Its ask may be due now that the read is over; the next update reads the list and the gates as they are then.
            defer { revision += 1 }
            // A stale answer makes no choice: the ask's system choice was released during the read, or a choice was made.
            guard askedStale.remove(key) == nil, choices.choices[key] == nil else { return }
            if banners {
                choices.choose(key, .system, listOnly: choices.gatesOpen != true)
            } else {
                replacing.insert(key)
            }
        }
    }

    /// Reads the presentation over the shell again every ``presentationPoll`` until it ends, then asks for an update: the end
    /// of a sheet the shell does not see (any presented controller) lets an ask due its banner show. It stops, with nothing
    /// left running, as soon as nothing is due, the sheet closes, the app lock covers the app, an update finds the scene not
    /// active, or a reset.
    private func watchPresentation() {
        guard watching == nil else { return }
        let sleep = sleep
        watching = Task { [weak self] in
            while true {
                do { try await sleep(Self.presentationPoll) } catch { return }
                guard let self, !Task.isCancelled else { return }
                if due.isEmpty || covered() { return stopWatching() }
                if !presented() {
                    stopWatching()
                    revision += 1
                    return
                }
            }
        }
    }

    private func stopWatching() {
        watching?.cancel()
        watching = nil
    }

    /// Whether the presentation over the shell is watched (tests).
    var watchingPresentation: Bool { watching != nil }

    /// A notification's answer was handed over: an ask of it that is due is no longer in flight (a replay's included), and the
    /// next update may offer it.
    /// [posting]: the handoff's own posting; a replay waiting for another (the item posted again since) is not settled by it.
    private func settled(_ keys: [String], posting: Int?) {
        for k in keys where replayPostings[k].map({ $0 == nil || $0 == posting }) ?? true {
            replays[k] = nil
            replayPostings[k] = nil
        }
        if due.contains(where: { keys.contains($0.arrival.key) }) { revision += 1 }
        lowerBarrierIfSettled()
    }

    /// A passed check's replay names a waiting ask (``FeedManager/onWaitingAsk``), posted or not: one held back by the check never
    /// arrived here, and is owed its in-app banner once listed unless the replay delivers one (IOS-PLAN 0.1.96 §4.12).
    /// [connectionID], [batch]: its item's connection and batch span (``FeedManager/batchSpan(of:)``), for the batch's credit.
    public func waitingAsk(kind: String, ref: String?, itemID: String, connectionID: String? = nil, batch: Range<Date>? = nil) {
        guard let key = FeedAsks.approvalKey(kind, ref: ref) else { return }
        named[key] = itemID
        if let batch, let connectionID { batches[key] = ReplayedBatch(connectionID: connectionID, span: batch) }
        fillItem(key, itemID)
        revision += 1
    }

    /// The asks `pending.list` listed after a passed check (``FeedManager/onWaitingList``), replayed or not, read status aside:
    /// once the replay settles, each that never arrived here and that no banner was delivered or shown for this check is owed
    /// its in-app banner by its own key (IOS-PLAN 0.1.96 §4.12). One with no replayed item has none: View opens it by key.
    public func waitingList(_ keys: [String]) {
        listedAfterCheck = Set(keys)
        revision += 1
    }

    /// The replayed asks the release check holds (``FeedManager/onHeldReplays``): each waits until released and named, or dropped.
    public func heldReplays(_ keys: Set<String>) {
        guard keys != held else { return }
        held = keys
        revision += 1
    }

    /// A passed daily check's replay posts [kind] [ref]'s notification again (``FeedManager/onWaitingAsk``): an owed ask of
    /// it waits for that replay (IOS-PLAN 0.1.96 §4.12). The wait ends when the notification is handed over (with a banner,
    /// delivered), when the notifier's read says it shows none (not posted, or notifications off: then the owed banner shows),
    /// or after ``readLimit``, so that a failing read never holds it; a reset or a cleared feed ends it too.
    /// Every replay posting is waited for, owed here or not, and holds the barrier until it settles: one made outside the
    /// check's own barrier (a retried read's replay, after a failed one lowered it) raises it again for its postings.
    /// [posting]: the notifier's posting of it, whose handoff alone settles the wait.
    public func replaying(kind: String, ref: String?, itemID: String, posting: Int? = nil) {
        guard let key = FeedAsks.approvalKey(kind, ref: ref) else { return }
        replayPostings[key] = .some(posting)
        if !barrier {
            barrier = true
            barrierEnding = true
        }
        let ask = alerted
        let sleep = sleep
        let generation = generation
        reads += 1
        let read = reads
        replays[key] = read
        Task { [weak self] in
            do { try await sleep(Self.readLimit) } catch { return }
            self?.endReplay(key, read, generation)
        }
        Task { [weak self] in
            let banners = await ask(itemID)
            if !banners { self?.endReplay(key, read, generation) }
        }
    }

    /// A passed daily check's replay (IOS-PLAN 0.1.96 §4.12): [up] from the check's pass (``FeedManager/onReplayBarrier``),
    /// before the approvals are read again, so that no owed banner shows ahead of the replay's postings. [up] false: the
    /// replay has posted its asks, or will post none (its read failed, it was closed, it is not supported, the feed was
    /// cleared); the barrier comes down once every replay posting has settled (handed over, removed, or past ``readLimit``,
    /// ``replaying(kind:ref:itemID:)``). Only the feed lowers it: a reset (the app lock, the background) does not. The open
    /// list is read again, at the update this asks for, before any owed banner. A new check opens a new window: the in-app
    /// banners shown in the last one no longer answer its replays (``BannerChoices/shownSinceCheck``).
    public func replayBarrier(_ up: Bool) {
        if up {
            barrier = true
            barrierEnding = false
            choices.shownSinceCheck = []
            return
        }
        guard barrier else { return }
        barrierEnding = true
        lowerBarrierIfSettled()
    }

    private func lowerBarrierIfSettled() {
        guard barrierEnding, replays.isEmpty else { return }
        barrier = false
        barrierEnding = false
        revision += 1
    }

    private func endReplay(_ key: String, _ read: Int, _ generation: Int) {
        guard generation == self.generation, replays[key] == read else { return }
        replays[key] = nil
        replayPostings[key] = nil
        revision += 1
        lowerBarrierIfSettled()
    }

    /// Nothing in flight from before: the notifier reads under way are not read, and a replacement waiting goes.
    private func endInFlight() {
        asking = [:]
        askedStale = []
        replays = [:]
        replayPostings = [:]
        // The barrier stays: the feed's replay window outlives the app lock and the background, and only the feed lowers it.
        lowerBarrierIfSettled()
        replacing = []
        generation += 1
    }

    /// Adds the time-critical arrivals taken to the ledger, in arrival order, and takes out the asks delivered, and those not
    /// in [entries] when the list is known ([loaded]): a list unavailable (dropped with a lock or a hold, not read back yet) is
    /// not read as all answered, however many updates pass meanwhile.
    private func record(
        _ taken: [ApprovalArrival], entries: [PendingApproval], loaded: Bool, text: (ApprovalArrival) -> String
    ) {
        for f in taken {
            due.removeAll { $0.arrival.key == f.key }
            arrivalCount += 1
            order[f.key] = arrivalCount
            due.append(Shown(arrival: f, text: text(f)))
        }
        due.removeAll { delivered($0.arrival.key) || credited($0.arrival.entry) }
        if loaded {
            let keys = Set(entries.map(\.key))
            batches = batches.filter { keys.contains($0.key) }
            due.removeAll { !keys.contains($0.arrival.key) }
            seen.formIntersection(keys)
            choices.shownSinceCheck.formIntersection(keys)
        }
        order = order.filter { k, _ in due.contains { $0.arrival.key == k } || current?.arrival.key == k }
    }

    /// The named asks listed now that never arrived here, as arrivals, and once the barrier is down with a known list, those
    /// listed after the check (``waitingList(_:)``), with no item when the replay named none; a known list without one ends
    /// it once the barrier is down.
    private func namedListed(_ entries: [PendingApproval], loaded: Bool) -> [ApprovalArrival] {
        let reconcile = loaded && !barrier && !listedAfterCheck.isEmpty
        guard !named.isEmpty || reconcile else { return [] }
        let listed: [ApprovalArrival] = entries.compactMap { e in
            let unnamed = reconcile && listedAfterCheck.contains(e.key) && !held.contains(e.key) && !arrivals.waits(e.key)
            let itemID = named.removeValue(forKey: e.key) ?? (unnamed ? "" : nil)
            guard let itemID, let kind = ApprovalArrivals.kind(of: e), arrivals.take(e.key),
                  !delivered(e.key), !credited(e), !choices.shownSinceCheck.contains(e.key), current?.arrival.key != e.key,
                  !due.contains(where: { $0.arrival.key == e.key }) else { return nil }
            return ApprovalArrival(key: e.key, itemID: itemID, kind: kind, entry: e)
        }
        if loaded, !barrier {
            named = [:]
            listedAfterCheck.formIntersection(held)
        }
        return listed
    }

    /// Whether [key] was delivered: a banner of either kind, or its own request screen opened.
    private func delivered(_ key: String) -> Bool { seen.contains(key) || choices.isDelivered(key) }

    /// The request screen of [key] is in front (from the list, a banner or a tap) where the member sees it ([gates]: the
    /// scene active, and no app lock, daily check, call, sheet or other presentation over it; the app lock and any
    /// presentation over the shell also read live): its ask counts as delivered
    /// and is owed no in-app banner (IOS-PLAN 0.1.96 §4.12). The shell tells it as the screen appears and at each update
    /// while the screen is in front, so a screen that appeared under a cover counts once the cover lifts with it still in
    /// front; one covered for its whole appearance leaves the ask owed. Only that ask's own key: a batch's screen shows one ask.
    public func opened(_ key: String, gates: ArrivalGates) {
        guard gates.active, gates.inFront, !gates.locked, !gates.call, !gates.sheet, !covered(), !presented() else { return }
        seen.insert(key)
        due.removeAll { $0.arrival.key == key }
    }

    /// The ask due its in-app banner soonest to expire: in the ledger (open, listed, its arrival used up, no banner
    /// delivered), with no system presentation in flight (a notification of it waiting in `willPresent`, a notifier read or a
    /// passed check's replay under way), and not expired. The others follow, one each time the banner showing goes.
    private func nextDue() -> Shown? {
        // The soonest to expire first (IOS-PLAN 0.1.96 §4.12); with no `exp`, after those with one; ties by the vault's
        // arrival time, oldest first, then by the ledger's order.
        due.filter(offerable).enumerated().min { a, b in
            let (x, y) = (a.element.arrival.entry.exp ?? .distantFuture, b.element.arrival.entry.exp ?? .distantFuture)
            let (r, s) = (a.element.arrival.entry.receivedAt, b.element.arrival.entry.receivedAt)
            return x != y ? x < y : r != s ? r < s : a.offset < b.offset
        }?.element
    }

    /// Listed now, not in flight, and not expired.
    private func offerable(_ s: Shown) -> Bool {
        let key = s.arrival.key
        return !barrier && choices.isOpen(key) && !choices.waiting(key) && asking[key] == nil && replays[key] == nil
            && (s.arrival.entry.exp.map { $0 > now() } ?? true)
    }

    /// [key]'s system choice was released (its notification's presentation abandoned before any banner showed): a notifier read
    /// under way for it is stale, and the ask is due again at the next update, which the shell makes as ``revision`` changes.
    private func released(_ key: String) {
        if asking[key] != nil { askedStale.insert(key) }
        revision += 1
    }

    /// The ledger's keys, oldest first (tests).
    var dueKeys: [String] { due.map(\.arrival.key) }

    /// A batch's changes taken, each with the ask whose banner answers for its notification, or none.
    private func laterAsksTaken(_ taken: ApprovalArrivals.Taken) {
        for link in taken.links { choices.laterTaken(link.change, banner: link.key) }
    }

    /// Shows [s] if it may show now, read live: nothing covers the shell (the app lock, a sheet, a cover or an alert; the
    /// banner showing is then under it, and goes), the vault is not locked, held or due, and its request has not expired by
    /// the clock. Otherwise it gets the system banner, and stays due in the ledger. [reclaim]: an ask due its in-app banner,
    /// whose undelivered system choice gives way to it.
    private func show(_ s: Shown, reclaim: Bool = false) {
        let key = s.arrival.key
        guard !covered(), !presented() else {
            choices.choose(key, .system, listOnly: true)
            return takeDown(gate: true)
        }
        guard !blocked() else {
            choices.choose(key, .system)
            return
        }
        // An expired request never gives a batch's update in place the system banner.
        guard s.arrival.entry.exp.map({ $0 > now() }) ?? true else {
            choices.choose(key, .system, listOnly: true)
            return
        }
        if reclaim { choices.reclaim(key) }
        // A wait past its deadline, its timer not run yet, ends first: then the system choice holds, and the ask stays due.
        guard choices.choose(key, .inApp) == .inApp else { return }
        choices.shownSinceCheck.insert(key)
        due.removeAll { $0.arrival.key == key }
        timer?.cancel()
        arming?.cancel()
        current = s
        armed = false
        let length = assistive() ? Self.assistiveDuration : Self.shortDuration
        let sleep = sleep
        arming = Task { [weak self] in
            do { try await sleep(Self.armDelay) } catch { return }
            guard !Task.isCancelled, self?.current == s else { return }
            self?.armed = true
        }
        timer = Task { [weak self] in
            do { try await sleep(length) } catch { return }
            guard !Task.isCancelled else { return }
            self?.dismiss(ifKey: s.arrival.key)
        }
        // Its notification shows no banner for VoiceOver to read.
        announce(s.text)
    }

    /// **View**: the banner's own request opens as a notification tap opens it (the same guards and settling), by its key: the
    /// feed item names a batch's first ask, which may be another request or one already answered. The item is the one a tap
    /// would mark read. The banner goes, asking for no update: the request's screen is coming, and an ask due its banner shows
    /// only once the member is back.
    public func view() {
        guard armed, let c = current else { return }
        // An owed ask with no item (``waitingList(_:)``) opens by its key alone.
        taps.offer(c.arrival.itemID, approvalKey: c.arrival.key)
        takeDown(gate: false)
    }

    /// The close button: ignored until the banner is armed.
    public func close() {
        if armed { dismiss() }
    }

    /// The time. When a banner goes with asks due, the shell's next update offers the next one.
    public func dismiss() {
        let asks = current != nil && !due.isEmpty
        takeDown(gate: false)
        if asks { revision += 1 }
    }

    /// The banner goes. [gate]: a gate took it down; before it could be seen (not armed yet), it goes back to the ledger, its
    /// in-app choice undone (chosen; not in the spec).
    private func takeDown(gate: Bool) {
        if gate, let c = current, !armed {
            // The 1 s guard is no proof the banner was not seen: a second in-app banner can follow, a known duplicate.
            choices.reclaimInApp(c.arrival.key)
            due.removeAll { $0.arrival.key == c.arrival.key }
            // Back in its arrival place, so that the ties keep their order.
            let place = order[c.arrival.key] ?? Int.max
            due.insert(c, at: due.firstIndex { (order[$0.arrival.key] ?? Int.max) > place } ?? due.endIndex)
        }
        timer?.cancel()
        timer = nil
        arming?.cancel()
        arming = nil
        armed = false
        current = nil
    }

    private func dismiss(ifKey key: String) {
        if current?.arrival.key == key { dismiss() }
    }

    /// Nothing waiting, in flight or showing (the app lock, the background, the shell going): the ledger stays.
    public func reset() {
        arrivals.reset()
        // An answer waiting on the settings across the cover is not delivered (``BannerChoices/answer(_:blocked:active:posted:)``).
        choices.epoch += 1
        endInFlight()
        stopWatching()
        choices.gatesOpen = nil
        takeDown(gate: true)
    }

    /// A wipe: the ledger goes too.
    public func forget() {
        reset()
        due = []
        named = [:]
        listedAfterCheck = []
        batches = [:]
        seen = []
        order = [:]
        choices.forgetDelivered()
        choices.shownSinceCheck = []
    }
}
