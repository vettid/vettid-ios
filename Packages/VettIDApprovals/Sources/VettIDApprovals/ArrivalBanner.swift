import Foundation
import Observation
import VettIDData

/// The in-app banner for a new time-critical request (IOS-PLAN §4.12 and §14; ANDROID-PLAN §4 "The approvals indicator" 7):
/// at most one at a time, shown while the shell says it may, put away after its duration and by **View**, which opens the
/// banner's own request as a notification's tap does (the same inbox, so the same guards). One banner per request (IOS-PLAN
/// 0.1.95 §4.12, ``BannerChoices``): the request the banner is for gets its notification's sound and no system banner, so the
/// banner announces its text politely. There is no queue: a request arriving while another's banner shows gets its system
/// banner, unless its notification will show none, and then its banner replaces the one showing. A batch's later ask gets a
/// banner of its own, judged by its own key, whose View opens that ask: the newest time-critical one of the new asks taken
/// with its connection's changes, since a change does not name its ask; its notification, when it updates one still posted,
/// shows none, so its banner replaces one showing, its own batch's or another request's.
@MainActor
@Observable
public final class ArrivalBanner {
    /// What the banner shows: the arrival and its text.
    public struct Shown: Equatable, Sendable {
        public let arrival: ApprovalArrival
        public let text: String
    }

    /// How long a banner shows: 10 s (IOS-PLAN §4.12); with VoiceOver or Switch Control running 20 s (chosen; not in the spec).
    /// View is uncovered for all of it only for a single request with no other notification arriving during its banner
    /// (IOS-PLAN 0.1.95 §4.12): another request's system banner may cover it.
    public nonisolated static let shortDuration: Duration = .seconds(10)
    public nonisolated static let assistiveDuration: Duration = .seconds(20)
    /// How long after it appears (or is swapped) the banner takes no tap (chosen; not in the spec: 1 s, as the request screens').
    public nonisolated static let armDelay: Duration = .seconds(1)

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
    /// An arrival whose request got a system choice from the banner with no banner delivered for it yet (its fallback):
    /// should that choice be released (its notification's presentation abandoned), the arrival is offered its in-app banner
    /// at the next ``update(entries:mayShow:onlyInactive:forgets:text:)`` (chosen; not in the spec).
    private struct Fallback {
        let shown: Shown
        var released = false
        var key: String { shown.arrival.key }
    }

    /// The fallbacks, oldest first, at most ``fallbackLimit``.
    @ObservationIgnored private var fallbacks: [Fallback] = []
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
        self.choices.closedNow = { covered() || presented() }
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
    }

    /// The feed's new item (``FeedManager/onArrival``); a replayed waiting ask is never passed here.
    public func arrived(kind: String, ref: String?, itemID: String) {
        arrivals.arrived(kind: kind, ref: ref, itemID: itemID, at: now())
        if arrivals.isWaiting { revision += 1 }
    }

    /// The feed's items changed (``FeedManager/onItems``): a later ask in a connection's batch (VAULT-MESSAGING §10.4.1) is an
    /// arrival of its own even when the item was read, and a full read or a replay is none.
    public func itemsChanged(_ items: [ArrivalFeedItem]) {
        for change in arrivals.itemsChanged(items, at: now()) { choices.laterSeen(change) }
        if arrivals.isWaiting { revision += 1 }
    }

    /// The feed was cleared: its batch changes go with their counts, in the choices too.
    public func feedCleared() {
        arrivals.forgetFeed()
        fallbacks = []
        choices.feedCleared()
        dismiss()
    }

    /// Takes up the arrivals whose entries are in [entries]. [mayShow]: the member is on another screen and nothing holds the
    /// banner back (``ArrivalGates``); when it is false whatever shows goes and the arrivals are used up, so that they do not
    /// show later. [forgets]: the approvals' drop count (``ApprovalsRepository/forgetCount``), which tells an entry answered or
    /// expired from one dropped with the list. [text]: the line for an arrival. The newest of several shows; each arrival taken
    /// gets its choice (``BannerChoices``), and one whose notification's wait already ended gets no banner. An arrival whose
    /// system choice from the banner was released since is offered its in-app banner here, once (``reoffer(open:hold:)``;
    /// chosen; not in the spec). A sheet, a cover or
    /// an alert presented over the shell, read live here and again as a banner shows, counts as a gate that says no.
    /// [onlyInactive]: the one gate that says no is the scene not being active. Then an arrival whose key has no choice is not
    /// used up: it stays waiting, and shows when the scene is active again, within the time an arrival waits (chosen; not in
    /// the spec: its notification's wait, ended with the scene inactive, was removed and recorded no choice).
    public func update(
        entries: [PendingApproval], mayShow: Bool, onlyInactive: Bool = false, forgets: Int = 0,
        text: (ApprovalArrival) -> String
    ) {
        let open = mayShow && !covered() && !presented()
        let hold = !open && onlyInactive && !covered() && !presented()
        let choices = choices
        let taken = arrivals.takeAll(entries, now: now(), holding: { hold && choices.choices[$0] == nil })
        choices.listed(entries, forgets: forgets)
        laterAsksTaken(taken)
        choices.gatesOpen = open
        for k in taken.quiet { choices.choose(k, .system) }
        let offered = reoffer(open: open, hold: hold)
        guard open else {
            for f in taken.arrivals { system(Shown(arrival: f, text: text(f)), listOnly: true) }
            return dismiss()
        }
        refresh(entries, offered: offered)
        let fresh = taken.arrivals.filter { choices.choices[$0.key] != .system }
        for f in taken.arrivals where choices.choices[f.key] == .system { keep(Shown(arrival: f, text: text(f))) }
        guard let last = fresh.last else { return }
        for f in fresh.dropLast() { system(Shown(arrival: f, text: text(f))) }
        let s = Shown(arrival: last, text: text(last))
        guard current != nil else { return show(s) }
        // Another request's banner shows, and there is no queue: this one gets its system banner, unless its notification will
        // show none (notifications not allowed, the banner style None, none posted); then its banner replaces the one showing.
        // "Shows none" is the notifier's answer: not posted, or posted with the iPhone's banners off (chosen; not in the spec).
        // An entry kept before its feed item, while another request's banner shows, may be asked about before its notification's
        // add has begun: the notifier then answers that none shows, and its banner replaces the one showing rather than its
        // getting a system banner. Accepted: it still gets one banner, the in-app one, and its notification then the sound and
        // the list only; the banner it replaced was shown.
        let ask = alerted
        Task { [weak self] in
            let banners = await ask(last.itemID)
            // The world may have changed during the ask: the entry answered or dropped, its `exp` passed, or the vault locked,
            // held or due, or a sheet presented. Only a request still open, with the gates still open, takes the banner, and
            // ``show(_:)`` reads the clock and the gates again.
            guard let self, choices.isOpen(last.key) else { return }
            if !banners, choices.gatesOpen == true {
                show(s)
            } else {
                system(s, listOnly: choices.gatesOpen != true)
            }
        }
    }

    /// The gates open: the banner showing goes if its request left the list, and a released fallback offered shows.
    private func refresh(_ entries: [PendingApproval], offered: Shown?) {
        if let c = current, !entries.contains(where: { $0.key == c.arrival.key }) { dismiss() }
        if let offered { show(offered) }
    }

    /// [s]'s request gets the system banner, and [s] is kept as its fallback.
    private func system(_ s: Shown, listOnly: Bool = false) {
        choices.choose(s.arrival.key, .system, listOnly: listOnly)
        keep(s)
    }

    /// Keeps [s] as its request's fallback while the request's choice is an undelivered system one. At ``fallbackLimit``
    /// the oldest goes, and its request's system choice is kept for good rather than dropped silently: its notification,
    /// presented again, gets the usual options (its system banner), and otherwise the request stays in the list only; no
    /// later take gives it the in-app banner.
    private func keep(_ s: Shown) {
        let key = s.arrival.key
        fallbacks.removeAll { $0.key == key }
        guard choices.choices[key] == .system, !choices.isDelivered(key) else { return }
        fallbacks.removeAll { choices.isDelivered($0.key) }
        fallbacks.append(Fallback(shown: s))
        while fallbacks.count > Self.fallbackLimit { keepForGood(fallbacks.removeFirst().key) }
    }

    /// [key]'s system choice is made and kept for good (a released one has none).
    private func keepForGood(_ key: String) {
        choices.choose(key, .system)
        choices.keepForGood(key)
    }

    /// The most fallbacks kept (chosen; not in the spec).
    static let fallbackLimit = 64

    /// [key]'s system choice was released (its notification's presentation abandoned before any banner showed): its fallback
    /// waits for the next update, which the shell makes as ``revision`` changes.
    private func released(_ key: String) {
        guard let i = fallbacks.firstIndex(where: { $0.key == key }) else { return }
        fallbacks[i].released = true
        revision += 1
    }

    /// The fallbacks against this update's open list and gates. One whose request left the list or had its banner delivered
    /// goes; a released one whose request got a choice since is a fallback again if that is an undelivered system choice, and
    /// otherwise goes. A released one is offered once: with the gates open, the newest is returned to show (replacing the
    /// banner showing, even a newer request's), and the others keep their system choice for good; with only the scene not
    /// active it waits for the update that opens the gates; with another gate closed (the Approvals list or a request in
    /// front, a sheet, the app lock) it goes, its request listed only (all chosen; not in the spec).
    private func reoffer(open: Bool, hold: Bool) -> Shown? {
        fallbacks = fallbacks.compactMap { f in
            guard choices.isOpen(f.key), !choices.isDelivered(f.key) else { return nil }
            guard let c = choices.choices[f.key] else { return f.released ? f : nil }
            return c == .system ? Fallback(shown: f.shown) : nil
        }
        let released = fallbacks.filter(\.released)
        guard !released.isEmpty, !hold else { return nil }
        fallbacks.removeAll(where: \.released)
        guard open, let newest = released.last else {
            for f in released { choices.choose(f.key, .system, listOnly: true) }
            return nil
        }
        for f in released.dropLast() { keepForGood(f.key) }
        return newest.shown
    }

    /// The fallbacks' keys, oldest first (tests).
    var fallbackKeys: [String] { fallbacks.map(\.key) }

    /// A batch's changes taken, each with the ask whose banner answers for its notification, or none.
    private func laterAsksTaken(_ taken: ApprovalArrivals.Taken) {
        for link in taken.links { choices.laterTaken(link.change, banner: link.key) }
    }

    /// Shows [s] if it may show now, read live: nothing covers the shell (the app lock, a sheet, a cover or an alert; the
    /// banner showing is then under it, and goes), the vault is not locked, held or due, and its request has not expired by
    /// the clock. Otherwise it gets the system banner.
    private func show(_ s: Shown) {
        guard !covered(), !presented() else {
            system(s, listOnly: true)
            return dismiss()
        }
        guard !blocked() else { return system(s) }
        // An expired request never gives a batch's update in place the system banner.
        guard s.arrival.entry.exp.map({ $0 > now() }) ?? true else { return system(s, listOnly: true) }
        // A wait past its deadline, its timer not run yet, ends first: its system choice keeps this arrival as its fallback.
        guard choices.choose(s.arrival.key, .inApp) == .inApp else { return keep(s) }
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
    /// would mark read. The banner goes.
    public func view() {
        guard armed, let c = current else { return }
        taps.offer(c.arrival.itemID, approvalKey: c.arrival.key)
        dismiss()
    }

    /// The close button: ignored until the banner is armed.
    public func close() {
        if armed { dismiss() }
    }

    /// The time, or a gate.
    public func dismiss() {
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

    /// Nothing waiting and nothing showing (the app lock, a lock, the background).
    public func reset() {
        arrivals.reset()
        fallbacks = []
        choices.gatesOpen = nil
        dismiss()
    }
}

/// Where the banner may show (ANDROID-PLAN §4 "The approvals indicator" 7 and 8), pure: the screen is another than Approvals or a
/// request, nothing covers or replaces it (a full-screen flow, a call, a sheet, the app lock, the daily check) and the vault is
/// not held or due.
public struct ArrivalGates: Equatable, Sendable {
    public var active = true
    public var inFront = true
    public var held = false
    public var locked = false
    public var onApprovals = false
    public var requestOrFlow = false
    public var call = false
    public var sheet = false

    public init() {}

    public var mayShow: Bool { active && inFront && !held && !locked && !onApprovals && !requestOrFlow && !call && !sheet }

    /// Whether the scene not being active is the only gate that says no.
    public var onlyInactive: Bool {
        var g = self
        g.active = true
        return !active && g.mayShow
    }
}
