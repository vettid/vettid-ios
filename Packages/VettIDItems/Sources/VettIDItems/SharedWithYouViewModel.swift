import Foundation
import Observation
import VettIDData

/// Asking a connection for "your <category>" (§10.12 `grant.request`, a category entry they answer). Mirrors vettid-android
/// `GrantAskForm`.
public struct GrantAskForm: Equatable, Sendable {
    public var category = "other"
    public var label = ""
    public var reason = ""
    public var busy = false

    public init(category: String = "other", label: String = "", reason: String = "", busy: Bool = false) {
        self.category = category
        self.label = label
        self.reason = reason
        self.busy = busy
    }
}

/// What a connection shares with the member. Fetched contents are the connection's data: never printed or reflected. Mirrors
/// vettid-android `SharedWithYouUiState`.
public struct SharedWithYouState: Equatable, Sendable, Failing, CustomStringConvertible, CustomReflectable {
    public let connectionID: String
    public var connectionName: String?
    public var received: [GrantView] = []
    /// Fetched contents by grant id, in memory while the screen is in front.
    public var opened: [String: SharedContent] = [:]
    /// The connection's vault refused a fetch, by grant id (`revoked`, `expired`, `exhausted`, `unavailable`, `rate_limited`).
    public var refused: [String: String] = [:]
    /// A `rate_limited` refusal's end (0.23.0 §10.12 `retry_after`), by grant id, on a monotonic clock: "Try again in …".
    public var retryAt: [String: WaitDeadline] = [:]
    /// The seconds left of each ``retryAt`` as of the last change of its "Try again in …": read from its deadline once a
    /// second and written only when the words change, so the screen is not drawn again every second. A wait that ended is
    /// removed.
    public var retrySeconds: [String: Int64] = [:]
    public var fetching: String?
    public var loading = true
    /// Why the last read of what the connection shares failed: the screen says so with "Try again", and not that the
    /// connection shares nothing.
    public var loadFailure: LoadFailure?
    public var error: FailureKind?
    /// The code an unmapped refusal names (shown with ``error``), or nil.
    public var errorCode: String?
    /// The limit a `limit` error named (VAULT-MESSAGING 0.21.0 §10.1).
    public var limit: VaultLimit?
    public var confirmGiveUp: GrantView?
    /// Requests this vault made of the connection (§10.12 `grant.list` `requested`).
    public var requested: [GrantAsk] = []
    /// The "ask for something" form, while open.
    public var ask: GrantAskForm?
    public var asked = false

    public init(connectionID: String, connectionName: String? = nil) {
        self.connectionID = connectionID
        self.connectionName = connectionName
    }

    public var description: String { "SharedWithYouState(\(connectionID), opened: \(opened.count))" }
    public var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// What a connection shares with the member (§10.12 received grants): read-only and labelled as theirs. A value is fetched on
/// purpose (each fetch can count one of the connection's uses), sealed to this phone for that fetch only, and kept only while
/// the screen is in front (``hide()``, and when the model goes). Mirrors vettid-android `SharedWithYouViewModel`.
@MainActor
@Observable
public final class SharedWithYouViewModel {
    public private(set) var state: SharedWithYouState

    @ObservationIgnored private let sharing: any SharingRepository
    @ObservationIgnored private let items: any ItemsRepository
    @ObservationIgnored private let follows = TaskBag()
    /// Counts the times the vault's items were cleared: an answer that started before one is not kept.
    @ObservationIgnored private var epoch = 0
    /// Counts the reads started: only the latest one's answer is applied, so that an older answer never replaces a newer
    /// one.
    @ObservationIgnored private var reads = 0
    @ObservationIgnored private let now: @Sendable () -> ContinuousClock.Instant
    /// One second of a refusal's countdown; tests step it.
    @ObservationIgnored private let tick: @Sendable () async throws -> Void
    /// Counts the waits of ``SharedWithYouState/retrySeconds`` down while any is left.
    @ObservationIgnored private var ticker: Task<Void, Never>?
    /// Counts the tickers started: a ticker that ends clears ``ticker`` only while it is still the current one.
    @ObservationIgnored private var tickers = 0
    @ObservationIgnored let work = Work()

    /// [ask]: opens the "ask for something" form at once (the connection's screen "Ask for something"). [now]: the clock for a
    /// refusal's `retry_after`; [tick]: one second of its countdown.
    public init(
        connectionID: String, ask: Bool = false, sharing: any SharingRepository, items: any ItemsRepository,
        connections: any ConnectionsRepository, now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
        tick: @escaping @Sendable () async throws -> Void = { try await Task.sleep(for: .seconds(1)) }
    ) {
        self.sharing = sharing
        self.items = items
        self.now = now
        self.tick = tick
        state = SharedWithYouState(connectionID: connectionID, connectionName: connectionName(connections, connectionID))
        load()
        if ask { openAsk(true) }
        // The vault locked, was held or is due, or this phone was wiped: nothing fetched is kept, nor a form being typed.
        let at = items.cleared
        follows.add(follow(self, read: { $0.items.cleared }, apply: { m, c in if c != at { m.dropValues() } }))
    }

    deinit {
        work.cancelAll()
        follows.cancelAll()
        ticker?.cancel()
    }

    private func dropValues() {
        epoch += 1
        state.opened = [:]
        state.refused = [:]
        state.retryAt = [:]
        state.retrySeconds = [:]
        ticker?.cancel()
        ticker = nil
        state.ask = nil
        state.asked = false
        state.confirmGiveUp = nil
        state.fetching = nil
    }

    public func load() {
        reads += 1
        let read = reads
        state.loading = true
        state.loadFailure = nil
        let id = state.connectionID
        let at = epoch
        work.launch { [weak self, sharing] in
            do {
                let g = try await sharing.grants()
                guard let self, read == reads else { return }
                state.loading = false
                // An answer read before the vault was cleared is not shown.
                guard epoch == at else { return }
                state.loadFailure = nil
                state.received = grantOrder(g.received.filter { $0.connectionID == id })
                state.requested = g.requested.filter { $0.connectionID == id }
            } catch {
                guard let self, read == reads else { return }
                state.loading = false
                guard epoch == at else { return }
                state.loadFailure = LoadFailure(error)
            }
        }
    }

    public func fetch(_ grantID: String) {
        if state.fetching != nil { return }
        state.fetching = grantID
        state.error = nil
        let at = epoch
        work.launch { [weak self, sharing] in
            do {
                let o = try await sharing.fetchShared(grantID)
                guard let self, epoch == at else { return }
                switch o {
                case .shared(let content):
                    state.opened[grantID] = content
                    state.refused[grantID] = nil
                    state.retryAt[grantID] = nil
                    state.retrySeconds[grantID] = nil
                case .refused(let why, let retryAfter):
                    state.refused[grantID] = why
                    let deadline = retryAfter.map { WaitDeadline(seconds: $0, now: now()) }
                    state.retryAt[grantID] = deadline
                    state.retrySeconds[grantID] = deadline.map { $0.remaining(now: now()) }.flatMap { $0 > 0 ? $0 : nil }
                    countDown()
                }
                state.fetching = nil
            } catch {
                guard let self, epoch == at else { return }
                state.fetching = nil
                state.fail(error)
            }
        }
    }

    /// Counts the refusals' waits down to their deadlines (``WaitDeadline``), one tick at a time for every grant, while any
    /// is left; a wait that ended leaves the refusal without its "Try again in …" (chosen; not in the spec). A ticker that
    /// ends in any way (a tick that fails included) lets the next wait start another.
    private func countDown() {
        guard ticker == nil, !state.retrySeconds.isEmpty else { return }
        let tick = tick
        tickers += 1
        let mine = tickers
        ticker = Task { @MainActor [weak self] in
            while !(self?.state.retrySeconds.isEmpty ?? true) {
                do {
                    try await tick()
                } catch {
                    break
                }
                // Cleared while this tick was returning (a lock): a newer countdown runs its own ticks.
                guard let self, !Task.isCancelled else { break }
                stepWaits()
            }
            guard let self, tickers == mine else { return }
            ticker = nil
        }
    }

    /// One tick: each grant's seconds from its own deadline, never more than shown; written only when the words change.
    private func stepWaits() {
        let at = now()
        for (id, shown) in state.retrySeconds {
            let left = min(state.retryAt[id]?.remaining(now: at) ?? 0, shown)
            if left == 0 {
                state.retrySeconds[id] = nil
                state.retryAt[id] = nil
            } else if RetryIn.of(left) != RetryIn.of(shown) {
                state.retrySeconds[id] = left
            }
        }
    }

    public func openAsk(_ show: Bool) {
        state.ask = show ? GrantAskForm() : nil
        state.asked = false
    }

    public func setAsk(_ f: GrantAskForm) { state.ask = f }

    public func sendAsk() {
        guard let form = state.ask, !form.busy else { return }
        let id = state.connectionID
        state.ask?.busy = true
        state.error = nil
        let at = epoch
        work.launch { [weak self, sharing] in
            do {
                _ = try await sharing.requestGrant(connectionID: id, category: form.category, label: form.label, reason: form.reason)
                guard let self, epoch == at else { return }
                state.ask = nil
                state.asked = true
                load()
            } catch {
                // After a clear the typed form stays dropped.
                guard let self, epoch == at else { return }
                state.ask = form
                state.fail(error)
            }
        }
    }

    /// Drops the fetched values (the screen stopped, or went away).
    public func hide() { state.opened = [:] }

    public func askGiveUp(_ g: GrantView?) { state.confirmGiveUp = g }

    public func giveUp() {
        guard let g = state.confirmGiveUp else { return }
        state.confirmGiveUp = nil
        let at = epoch
        work.launch { [weak self, sharing] in
            do {
                try await sharing.revokeGrant(g.grantID)
                guard let self, epoch == at else { return }
                state.opened[g.grantID] = nil
                load()
            } catch {
                guard let self, epoch == at else { return }
                state.fail(error)
            }
        }
    }

    public func dismissError() { state.error = nil }

    /// TEST ONLY: waits until the screen's work is done.
    func settle() async { await work.settle() }

    /// TEST ONLY: a countdown's ticker is running (or has not yet ended).
    var ticking: Bool { ticker != nil }
}
