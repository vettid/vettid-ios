import Foundation
import Observation
import VettIDData

/// The in-app banner for a new time-critical request (IOS-PLAN §4.12 and §14; ANDROID-PLAN §4 "The approvals indicator" 7):
/// at most one at a time, shown while the shell says it may, put away after its duration and by **View**, which opens the
/// banner's own request as a notification's tap does (the same inbox, so the same guards). The request's system notification is
/// presented as before, with its banner and sound, and VoiceOver hears it; the banner announces its text politely only when no
/// alerting notification was presented for the arrival (a later ask of a batch updates the notification without alerting, and
/// there is none when notifications are not allowed or the Notifications screen is in front), so that it is heard once
/// (chosen; not in the spec).
@MainActor
@Observable
public final class ArrivalBanner {
    /// What the banner shows: the arrival and its text.
    public struct Shown: Equatable, Sendable {
        public let arrival: ApprovalArrival
        public let text: String
    }

    /// How long a banner shows: 10 s (IOS-PLAN §4.12); with VoiceOver or Switch Control running 20 s (chosen; not in the spec).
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

    @ObservationIgnored private var arrivals = ApprovalArrivals()
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var arming: Task<Void, Never>?
    @ObservationIgnored private let now: @MainActor () -> Date
    @ObservationIgnored private let covered: @MainActor () -> Bool
    @ObservationIgnored private let taps: NotificationOpenInbox
    @ObservationIgnored private let assistive: @MainActor () -> Bool
    @ObservationIgnored private let announce: @MainActor (String) -> Void
    @ObservationIgnored private let alerted: @MainActor (String) async -> Bool
    @ObservationIgnored private var speaking: Task<Void, Never>?
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void

    /// [taps]: where View goes (the notification's inbox). [assistive]: VoiceOver or Switch Control is running. [announce]:
    /// speaks a text politely. [alerted]: whether an alerting system notification was presented for the item's latest arrival,
    /// asked once per arrival taken (the notifier's `takeAlerted`). [covered]: the app lock covers the app now, read live (the
    /// environment's value can lag the lock by an update). [sleep]: how time passes (a test's own).
    public init(
        taps: NotificationOpenInbox,
        assistive: @escaping @MainActor () -> Bool = { false },
        announce: @escaping @MainActor (String) -> Void = { _ in },
        alerted: @escaping @MainActor (String) async -> Bool = { _ in false },
        covered: @escaping @MainActor () -> Bool = { false },
        now: @escaping @MainActor () -> Date = { Date() },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.taps = taps
        self.assistive = assistive
        self.announce = announce
        self.alerted = alerted
        self.covered = covered
        self.now = now
        self.sleep = sleep
    }

    /// The feed's new item (``FeedManager/onArrival``); a replayed waiting ask is never passed here.
    public func arrived(kind: String, ref: String?, itemID: String) {
        arrivals.arrived(kind: kind, ref: ref, itemID: itemID, at: now())
        if arrivals.isWaiting { revision += 1 }
    }

    /// The feed's items changed (``FeedManager/onItems``): a later ask in a connection's batch (VAULT-MESSAGING §10.4.1) is an
    /// arrival of its own even when the item was read, and a full read or a replay is none.
    public func itemsChanged(_ items: [ArrivalFeedItem]) {
        arrivals.itemsChanged(items, at: now())
        if arrivals.isWaiting { revision += 1 }
    }

    /// The feed was cleared.
    public func feedCleared() {
        arrivals.forgetFeed()
        dismiss()
    }

    /// Takes up the arrivals whose entries are in [entries]. [mayShow]: the member is on another screen and nothing holds the
    /// banner back (``ArrivalGates``); when it is false whatever shows goes and the arrivals are used up, so that they do not
    /// show later. [text]: the line for an arrival. The newest of several shows.
    public func update(entries: [PendingApproval], mayShow: Bool, text: (ApprovalArrival) -> String) {
        let fresh = arrivals.take(entries, now: now())
        // Asked for every item taken, shown or not, so that a mark of an arrival that is used up does not outlive it; arrivals of
        // one item (a batch's asks in one update) share the one answer. A missing answer reads as "not alerted": it speaks.
        var asked: [String: Task<Bool, Never>] = [:]
        for f in fresh where asked[f.itemID] == nil {
            let id = f.itemID
            let ask = alerted
            asked[id] = Task { await ask(id) }
        }
        guard mayShow, !covered() else { return dismiss() }
        if let c = current, !entries.contains(where: { $0.key == c.arrival.key }) { dismiss() }
        if let last = fresh.last, let answer = asked[last.itemID] {
            let s = Shown(arrival: last, text: text(last))
            show(s)
            speaking = Task { [weak self] in
                guard await answer.value == false, !Task.isCancelled, self?.current == s else { return }
                self?.announce(s.text)
            }
        }
    }

    private func show(_ s: Shown) {
        guard !covered() else { return dismiss() }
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
        speaking?.cancel()
        speaking = nil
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
}
