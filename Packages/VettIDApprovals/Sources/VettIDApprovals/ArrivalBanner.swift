import Foundation
import Observation
import VettIDData

/// The in-app banner for a new time-critical request (IOS-PLAN §4.12 and §14; ANDROID-PLAN §4 "The approvals indicator" 7):
/// at most one at a time, shown while the shell says it may, announced politely, put away after ``duration`` and by **View**,
/// which opens the request as a notification's tap does (the same inbox, so the same guards).
@MainActor
@Observable
public final class ArrivalBanner {
    /// What the banner shows: the arrival and its text.
    public struct Shown: Equatable, Sendable {
        public let arrival: ApprovalArrival
        public let text: String
    }

    /// How long a banner shows: 10 s (IOS-PLAN §4.12); with VoiceOver or Switch Control running 20 s (chosen; not in the spec).
    public static let shortDuration: Duration = .seconds(10)
    public static let assistiveDuration: Duration = .seconds(20)

    public private(set) var current: Shown?
    /// Counts the arrivals the feed has told of, so that the shell takes them up when one comes.
    public private(set) var revision = 0

    @ObservationIgnored private var arrivals = ApprovalArrivals()
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private let taps: NotificationOpenInbox
    @ObservationIgnored private let assistive: @MainActor () -> Bool
    @ObservationIgnored private let announce: @MainActor (String) -> Void
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void

    /// [taps]: where View goes (the notification's inbox). [assistive]: VoiceOver or Switch Control is running. [announce]:
    /// speaks a text politely. [sleep]: how time passes (a test's own).
    public init(
        taps: NotificationOpenInbox,
        assistive: @escaping @MainActor () -> Bool = { false },
        announce: @escaping @MainActor (String) -> Void = { _ in },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.taps = taps
        self.assistive = assistive
        self.announce = announce
        self.sleep = sleep
    }

    /// The feed's new item (``FeedManager/onArrival``); a replayed waiting ask is never passed here.
    public func arrived(kind: String, ref: String?, itemID: String) {
        arrivals.arrived(kind: kind, ref: ref, itemID: itemID)
        if arrivals.isWaiting { revision += 1 }
    }

    /// Takes up the arrivals whose entries are in [entries]. [mayShow]: the member is on another screen and nothing holds the
    /// banner back (``ArrivalGates``); when it is false whatever shows goes and the arrivals are used up, so that they do not
    /// show later. [text]: the line for an arrival. The newest of several shows.
    public func update(entries: [PendingApproval], mayShow: Bool, text: (ApprovalArrival) -> String) {
        let fresh = arrivals.take(entries)
        guard mayShow else { return dismiss() }
        if let c = current, !entries.contains(where: { $0.key == c.arrival.key }) { dismiss() }
        if let last = fresh.last { show(Shown(arrival: last, text: text(last))) }
    }

    private func show(_ s: Shown) {
        timer?.cancel()
        current = s
        announce(s.text)
        let length = assistive() ? Self.assistiveDuration : Self.shortDuration
        let sleep = sleep
        timer = Task { [weak self] in
            do { try await sleep(length) } catch { return }
            guard !Task.isCancelled else { return }
            self?.dismiss(ifKey: s.arrival.key)
        }
    }

    /// **View**: the request opens as a notification tap opens it; the banner goes.
    public func view() {
        guard let c = current else { return }
        taps.offer(c.arrival.itemID)
        dismiss()
    }

    /// The close button, the time, or a gate.
    public func dismiss() {
        timer?.cancel()
        timer = nil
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
