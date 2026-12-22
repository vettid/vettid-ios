import Foundation
import Observation
import VettIDVault

/// Where this phone's Apple push registration stands (VAULT-MESSAGING §14.1; mirrors vettid-android `PushRegState`, without
/// the states of the notification modes, which this app does not have yet).
public enum PushRegState: Equatable, Sendable {
    /// Nothing sent: no permission, no token, or the vault not open yet.
    case idle
    case registering
    /// `push.register` answered `pending`: the gateway pushed a challenge code to the token, and the app returns it with
    /// `push.confirm` within ``PushRegistrar/challengeWindow``.
    case verifying
    /// The vault holds a registration in force.
    case active
    /// `gateway_error` (or no answer): tried again, 1 minute doubling to 1 hour, or after the vault's `retry_after`.
    case retrying
    /// `unavailable`: the vault's release has no push gateway URL. Waits for the next open.
    case unavailable
    /// `limit`: nothing is sent for 24 hours.
    case limited
    /// Another refusal (`bad_request`, `forbidden`, `credential_required`, an unknown code): waits for the next open.
    case refused
}

/// The retry schedule after `gateway_error` (vettid-android `PushRetryBackoff`): 1 minute doubling to 1 hour; the vault's
/// `retry_after` (1 s to 1 hour) when it gave one.
struct PushRetryBackoff {
    static let base: TimeInterval = 60
    static let max: TimeInterval = 3600
    private var attempt = 0

    mutating func next(retryAfter: Int64? = nil) -> TimeInterval {
        let own = attempt >= 6 ? Self.max : Swift.min(Self.base * Double(1 << attempt), Self.max)
        attempt += 1
        guard let retryAfter else { return own }
        return TimeInterval(Swift.min(Swift.max(retryAfter, 1), Int64(Self.max)))
    }

    mutating func reset() { attempt = 0 }
}

/// What the registrar needs of the vault on this phone: the three calls of VAULT-MESSAGING §14.1 over the app's session
/// (never to the push gateway), and whether the vault is open now.
public struct PushVaultOps: Sendable {
    public let isOpen: @MainActor @Sendable () -> Bool
    public let register: @MainActor @Sendable (_ token: String, _ appID: String, _ environment: String) async -> PushRegisterOutcome
    public let confirm: @MainActor @Sendable (_ code: String) async -> PushConfirmOutcome

    public init(
        isOpen: @escaping @MainActor @Sendable () -> Bool,
        register: @escaping @MainActor @Sendable (String, String, String) async -> PushRegisterOutcome,
        confirm: @escaping @MainActor @Sendable (String) async -> PushConfirmOutcome
    ) {
        self.isOpen = isOpen
        self.register = register
        self.confirm = confirm
    }
}

/// The Apple push registration of this phone with its vault (VAULT-MESSAGING §14.1; PUSH-GATEWAY §5.1, §11.2). The device
/// token goes to the member's own vault over the end-to-end session and nowhere else. Mirrors vettid-android `PushRegistrar`.
///
/// - **When**: `push.register{platform: "apns", token, app_id, environment}` at every vault open while notifications are allowed
///   and a token is known (the vault answers an unchanged token from its state, without the gateway), when the OS gives a token
///   different from the last registered, and when the vault asks (`push.token-needed`: for `token_gone` and `token_invalid`
///   the OS is asked for a fresh token first; for `blob_invalid` the same token is registered again).
/// - **Answers**: `gateway_error` is tried again after its `retry_after`, else 1 minute doubling to 1 hour; `limit` stops
///   every registration for 24 hours; `unavailable`, `credential_required`, `forbidden`, `bad_request` and the codes this app
///   does not know wait for the next open.
/// - **Two steps**: `push.register` may answer `pending`; the gateway then pushes a challenge code to the token
///   (``challenge(_:)``), and the app sends `push.confirm{code}` within 10 minutes of the answer. Only the newest code is
///   sent; a code that arrives when none is expected is dropped; one that arrives while the vault is not open is kept until
///   it opens, inside the window. No second `push.register` starts while one is pending.
///
/// All of it is in memory only (chosen; not in the spec: IOS-PLAN §6.9 allows only the theme and the previews in
/// UserDefaults, so nothing is kept for a restart; a new process registers again at its first open, which the vault answers
/// without the gateway while the token is unchanged). The token and the code are never logged.
@MainActor
@Observable
public final class PushRegistrar {
    /// A pending registration expects its code for 10 minutes (VAULT-MESSAGING §14.1).
    public static let challengeWindow: TimeInterval = 600
    /// After `limit`: no `push.register` for 24 hours (§14.1).
    public static let limitPause: TimeInterval = 24 * 3600

    nonisolated private static let epoch = ContinuousClock.now

    /// Seconds on a clock that keeps counting while the phone sleeps (not `systemUptime`, which stops): the challenge window's end
    /// is 10 minutes of real time.
    nonisolated public static let continuousSeconds: @Sendable () -> TimeInterval = {
        let d = ContinuousClock.now - epoch
        return TimeInterval(d.components.seconds) + TimeInterval(d.components.attoseconds) / 1e18
    }

    /// A sleep on the same clock (a cancelled one throws).
    nonisolated public static let continuousSleep: @Sendable (TimeInterval) async throws -> Void = { seconds in
        try await Task.sleep(for: .seconds(max(seconds, 0)), clock: .continuous)
    }

    public private(set) var state: PushRegState = .idle {
        didSet { refreshStatus() }
    }

    /// What a screen can read of the registration, in memory only and never with the token or a code (nothing is logged).
    public private(set) var status: PushRegistrationStatus = .notAllowed
    @ObservationIgnored private var retryAt: Date?
    @ObservationIgnored private var refusedCode: String?

    private let vault: PushVaultOps
    private let appID: String
    private let environment: String
    private let requestToken: @MainActor () -> Void
    private let dropToken: @MainActor () -> Void
    private let now: () -> Date
    private let monotonic: () -> TimeInterval
    private let sleep: @Sendable (TimeInterval) async throws -> Void

    private var allowed = false
    private var token: String?
    /// The token the vault holds an active registration for, as far as this process knows.
    private var registeredToken: String?
    private var limitedUntil: Date?
    private var backoff = PushRetryBackoff()
    /// Counts wipes: an answer that comes back after one changes nothing.
    private var generation = 0

    // The pending registration: the token it is for, until when (monotonic) a code is expected, the code being confirmed.
    private var pendingToken: String?
    private var verifyUntil: TimeInterval = 0
    private var code: String?
    private var newestCode: String?
    private var confirmBackoff = PushRetryBackoff()
    private var retry: Task<Void, Never>?
    private var confirmRetry: Task<Void, Never>?
    private var verifyEnd: Task<Void, Never>?

    /// Everything runs one job at a time, in the order it was asked for (Android's mutex).
    private var tail: Task<Void, Never>?

    /// A result a job hands back to ``challenge(_:)``.
    @MainActor private final class Taken { var value = false }

    public init(
        vault: PushVaultOps, appID: String, environment: String, requestToken: @escaping @MainActor () -> Void,
        dropToken: @escaping @MainActor () -> Void = {},
        now: @escaping () -> Date = Date.init, monotonic: @escaping () -> TimeInterval = PushRegistrar.continuousSeconds,
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = PushRegistrar.continuousSleep
    ) {
        self.vault = vault
        self.appID = appID
        self.environment = environment
        self.requestToken = requestToken
        self.dropToken = dropToken
        self.now = now
        self.monotonic = monotonic
        self.sleep = sleep
    }

    /// Sets ``status`` from what is known now (called at every transition).
    private func refreshStatus() {
        let next: PushRegistrationStatus = !allowed ? .notAllowed : token == nil ? .noToken : statusOfState()
        if status != next { status = next }
    }

    private func statusOfState() -> PushRegistrationStatus {
        switch state {
        case .idle: .waiting
        case .registering: .registering
        case .verifying: .pending
        case .active: .active
        case .retrying: .retrying(at: retryAt ?? now())
        case .unavailable: .unavailable
        case .limited: .limited(until: limitedUntil ?? now())
        case .refused: .refused(code: refusedCode ?? "")
        }
    }

    // MARK: - What the app tells it

    /// Notifications are allowed (or not) for this app (the iPhone's answer, read at launch, on each return to the foreground
    /// and after the ask). Allowed, the OS is asked for the token, and a known one is registered.
    public func setAllowed(_ allowed: Bool) {
        let was = self.allowed
        self.allowed = allowed
        refreshStatus()
        guard allowed else { return }
        if token == nil {
            requestToken()
        } else if !was {
            enqueue { await self.register(force: false) }
        }
    }

    /// The OS gave a token (lowercase hex): registered when it is not the one already registered or pending.
    public func tokenReceived(_ hex: String) {
        token = hex
        refreshStatus()
        enqueue {
            // A token that rotated while a registration was pending: its code would confirm a token that no longer wakes this
            // phone. The vault replaces a pending registration of another token with a new challenge.
            if let pending = self.pendingToken, pending != hex { self.endVerify() }
            await self.register(force: false)
        }
    }

    /// The vault opened on this phone (an unlock, the end of onboarding, a start while open).
    public func vaultOpened() {
        enqueue {
            guard self.allowed else { return }
            guard self.token != nil else {
                self.requestToken()
                return
            }
            if self.verifying(), self.code != nil {
                // A challenge that arrived while the vault was locked.
                self.confirmBackoff.reset()
                await self.confirm()
            } else {
                await self.register(force: true)
            }
        }
    }

    /// `push.token-needed{reason}` from the vault: it holds no registration any more.
    public func tokenNeeded(_ reason: PushTokenReason) {
        enqueue {
            self.registeredToken = nil
            // An expired or invalid blob leaves the pending registration alone (§14.2): its code still completes it.
            if reason == .blobInvalid, self.verifying() { return }
            self.endVerify()
            if reason == .blobInvalid {
                await self.register(force: true)
            } else {
                // A dead token is replaced: the OS is asked for another, and its arrival registers it.
                self.token = nil
                self.refreshStatus()
                if self.allowed { self.requestToken() }
            }
        }
    }

    /// A registration's challenge arrived (``PushPayload``): not a wake, so nothing is collected or shown. The newest code
    /// wins; it is confirmed once the answer `pending` is known and the vault is open. Returns when the confirmation was tried
    /// (or the code dropped), for the OS's background time. False when the code was dropped (not a code, none expected, or an
    /// older one superseded by a newer).
    @discardableResult
    public func challenge(_ code: String) async -> Bool {
        guard PushChallengeCode.valid(code) else { return false }
        newestCode = code
        let taken = Taken()
        await enqueue { taken.value = await self.takeChallenge() }.value
        return taken.value
    }

    /// A wipe: nothing is kept, the token included (the permission is the OS's, and stays). ``dropToken`` tells the OS.
    public func reset() {
        generation += 1
        retry?.cancel()
        retry = nil
        endVerify()
        registeredToken = nil
        limitedUntil = nil
        backoff.reset()
        confirmBackoff.reset()
        // The token is dropped here and given back to the OS (``dropToken``), so that the next open asks for one again. No
        // `push.unregister` is sent (PUSH-GATEWAY §11.1 item 4: the vault is gone, and so is its registration).
        token = nil
        retryAt = nil
        refusedCode = nil
        dropToken()
        state = .idle
        refreshStatus()
    }

    /// Waits for every job asked for so far (tests).
    func drain() async {
        while let t = tail {
            await t.value
            if tail == t { break }
        }
    }

    // MARK: - Jobs

    /// [job] runs after the ones asked for before it, unless a wipe came between (a job's generation is the one it was asked in).
    @discardableResult
    private func enqueue(_ job: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let previous = tail
        let asked = generation
        let task = Task { @MainActor in
            await previous?.value
            guard asked == self.generation else { return }
            await job()
        }
        tail = task
        return task
    }

    private func takeChallenge() async -> Bool {
        // An older code that waited for its turn: the newest was taken, or will be, by its own job.
        guard let c = newestCode else { return false }
        newestCode = nil
        guard verifying() else { return false } // none expected: dropped
        code = c
        // Kept in memory until the vault opens (inside the window): ``vaultOpened()`` confirms it.
        guard vault.isOpen() else { return true }
        confirmBackoff.reset()
        await confirm()
        return true
    }

    /// `push.confirm` with the code received.
    private func confirm() async {
        confirmRetry?.cancel()
        confirmRetry = nil
        guard let c = code, allowed, verifying() else { return }
        // A locked vault is sent nothing (its refusal would end a good pending registration): the code is kept, inside its
        // window, for the next open (``vaultOpened()``).
        guard vault.isOpen() else { return }
        let forToken = pendingToken
        let was = generation
        let outcome = await vault.confirm(c)
        guard was == generation else { return }
        switch outcome {
        case .confirmed(let s):
            endVerify()
            if s.active {
                backoff.reset()
                registeredToken = forToken
                limitedUntil = nil
                state = .active
            } else {
                registerAgain()
            }
        case .challengeFailed, .noPending:
            registerAgain()
        // The vault keeps its pending registration: the same code again, inside the window.
        case .gatewayError(let retryAfter):
            confirmAgain(retryAfter: retryAfter)
        case .noAnswer:
            confirmAgain(retryAfter: nil)
        case .unavailable:
            endVerify()
            registeredToken = nil
            state = .unavailable
        case .refused(let code):
            endVerify()
            refusedCode = code
            state = .refused
        }
    }

    private func confirmAgain(retryAfter: Int64?) {
        let wait = confirmBackoff.next(retryAfter: retryAfter)
        // Too late for this code: the window's end registers again.
        guard monotonic() + wait < verifyUntil else { return }
        let sleep = sleep
        let armed = generation
        confirmRetry = Task { @MainActor [weak self, sleep] in
            try? await sleep(wait)
            guard !Task.isCancelled, let self, armed == self.generation else { return }
            // This job: confirm() must not cancel it.
            self.confirmRetry = nil
            self.enqueue { await self.confirm() }
        }
    }

    /// The pending registration failed: `push.register` again, with the registration's backoff.
    private func registerAgain() {
        endVerify()
        state = .retrying
        retryIn(backoff.next())
    }

    /// `push.register` answered `pending`: a code is expected for ``challengeWindow``.
    private func startVerify(token: String) {
        // A code that arrived while `push.register` was out is this registration's (the gateway pushes it before it
        // answers): kept.
        endVerify(keepNewest: true)
        pendingToken = token
        // The earlier registration stays in force at the vault until the confirmation, but a retry after a failed one must send,
        // so it is not taken for registered meanwhile.
        registeredToken = nil
        let until = monotonic() + Self.challengeWindow
        verifyUntil = until
        state = .verifying
        let sleep = sleep
        verifyEnd = Task { @MainActor [weak self, sleep] in
            try? await sleep(Self.challengeWindow)
            guard !Task.isCancelled, let self else { return }
            self.verifyEnd = nil
            // Only this window's end: a job queued behind a register that started a new window ends nothing.
            self.enqueue { if self.state == .verifying, self.verifyUntil == until { self.registerAgain() } }
        }
    }

    private func verifying() -> Bool { state == .verifying && monotonic() < verifyUntil }

    /// Forgets the pending registration (the code too; a code received and not taken yet too, unless [keepNewest]).
    private func endVerify(keepNewest: Bool = false) {
        verifyEnd?.cancel()
        verifyEnd = nil
        confirmRetry?.cancel()
        confirmRetry = nil
        code = nil
        pendingToken = nil
        if !keepNewest { newestCode = nil }
        verifyUntil = 0
        if state == .verifying { state = .idle }
    }

    /// One `push.register` with the current token. [force]: even for the token already registered (every open).
    private func register(force: Bool) async {
        retry?.cancel()
        retry = nil
        guard allowed else { return }
        guard let token else {
            requestToken()
            return
        }
        // One registration at a time: a pending one is answered by its code or ends with its window.
        if verifying() { return }
        if !force, token == registeredToken { return }
        if let until = limitedUntil, now() < until {
            // `limit`: nothing is sent before the 24 hours are over.
            state = .limited
            retryIn(until.timeIntervalSince(now()), force: force)
            return
        }
        guard vault.isOpen() else { return }
        if state != .active || token != registeredToken { state = .registering }
        let was = generation
        let outcome = await vault.register(token, appID, environment)
        guard was == generation else { return }
        registered(outcome, token: token, force: force)
    }

    /// What `push.register` answered for [token].
    private func registered(_ outcome: PushRegisterOutcome, token: String, force: Bool) {
        switch outcome {
        case .registered(let s):
            if s.pending {
                // The previous registration, if any, stays in force at the vault until the confirmation.
                limitedUntil = nil
                startVerify(token: token)
            } else {
                backoff.reset()
                limitedUntil = nil
                registeredToken = s.active ? token : nil
                refusedCode = s.active ? nil : "unreadable_state"
                state = s.active ? .active : .refused
            }
        case .unavailable:
            registeredToken = nil
            state = .unavailable
        case .gatewayError(let retryAfter):
            registeredToken = nil
            state = .retrying
            retryIn(backoff.next(retryAfter: retryAfter))
        case .limit:
            registeredToken = nil
            limitedUntil = now().addingTimeInterval(Self.limitPause)
            state = .limited
            retryIn(Self.limitPause)
        case .refused(let code):
            registeredToken = nil
            refusedCode = code
            state = .refused
        case .noAnswer:
            // A failed request changes nothing at the vault (§14.1): what was registered still is.
            if registeredToken == nil { state = .retrying }
            // A forced call (an open's) that got no answer is forced again, though its token is the registered one.
            retryIn(backoff.next(), force: force)
        }
    }

    private func retryIn(_ seconds: TimeInterval, force: Bool = false) {
        retry?.cancel()
        let sleep = sleep
        let armed = generation
        retryAt = now().addingTimeInterval(seconds)
        refreshStatus()
        retry = Task { @MainActor [weak self, sleep] in
            try? await sleep(seconds)
            guard !Task.isCancelled, let self, armed == self.generation else { return }
            self.retry = nil
            self.retryAt = nil
            self.enqueue { await self.register(force: force) }
        }
    }
}

/// What a screen shows of this phone's push registration (in memory only; never the token or a code).
public enum PushRegistrationStatus: Equatable, Sendable {
    /// The iPhone does not allow notifications for the app.
    case notAllowed
    /// Allowed, and the OS has given no token.
    case noToken
    /// Allowed and a token known; nothing sent yet (the vault has not opened).
    case waiting
    case registering
    /// Registered; the challenge's confirmation is awaited.
    case pending
    case active
    /// A try failed (a gateway error or no answer); the next one is at [at].
    case retrying(at: Date)
    /// The vault refused with [code] (`bad_request`, `forbidden`, `credential_required`, …); the next open tries again.
    case refused(code: String)
    case unavailable
    /// The 24 hour pause after the limit, until [until].
    case limited(until: Date)
}
