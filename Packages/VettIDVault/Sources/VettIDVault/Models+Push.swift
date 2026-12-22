import Foundation
import VettIDCrypto

// The push registration's models (VAULT-MESSAGING §14.1): the state the vault keeps for this app, and how it answered a
// `push.register`, a `push.confirm` and a `push.unregister`. Mirrors vettid-android `Push.kt`.

/// The registration's state at the vault (§14.1): `pending` waits for `push.confirm`, `active` is in force.
public enum PushRegistrationState: String, Decodable, Equatable, Sendable {
    case active
    case pending
}

/// The vault's push state for this app, as `push.register` and `push.confirm` answer it and `device.list` shows it on the
/// app's own entry while a registration is in force (never a pending one). The vault keeps no token, so none is here.
/// Read strictly: `platform`, `app_id`, `state` and `registered_at` are required, and a `state` that is neither `active` nor
/// `pending` makes the answer unreadable.
public struct PushState: Decodable, Equatable, Sendable {
    public let platform: String
    /// `production` or `sandbox` for an `apns` registration.
    public let environment: String?
    public let appId: String
    public let state: PushRegistrationState
    public let registeredAt: String
    public let lastWakeAt: String?
    /// `sent`, `rate_limited` or `gateway_error`; nil before the first wake.
    public let lastResult: String?

    public var active: Bool { state == .active }
    public var pending: Bool { state == .pending }

    public init(
        platform: String, environment: String?, appId: String, state: PushRegistrationState, registeredAt: String,
        lastWakeAt: String? = nil, lastResult: String? = nil
    ) {
        self.platform = platform
        self.environment = environment
        self.appId = appId
        self.state = state
        self.registeredAt = registeredAt
        self.lastWakeAt = lastWakeAt
        self.lastResult = lastResult
    }
}

/// How the vault answered `push.register` (§14.1).
public enum PushRegisterOutcome: Equatable, Sendable {
    case registered(PushState)
    /// `unavailable`: the release has no push gateway URL.
    case unavailable
    /// `gateway_error`, with the body's `retry_after` in seconds (1 to 3600) when it has one.
    case gatewayError(retryAfter: Int64?)
    /// `limit` (`push_registrations`): 20 registrations that reached the gateway in 24 hours.
    case limit
    /// Any other refusal (`bad_request`, `forbidden`, `credential_required`, a code this app does not know).
    case refused(String)
    /// No answer (no network, a timeout, the vault not open on this phone), or an answer that is not a push state.
    case noAnswer
}

/// How the vault answered `push.confirm` (§14.1).
public enum PushConfirmOutcome: Equatable, Sendable {
    case confirmed(PushState)
    /// `gateway_error` with message `challenge_expired` or `challenge_invalid`: the vault dropped its pending registration.
    case challengeFailed
    /// Another `gateway_error`: the vault normally keeps its pending registration, so the same code may be sent again within the window.
    case gatewayError(retryAfter: Int64?)
    /// `bad_request` with message `no_pending_registration`.
    case noPending
    case unavailable
    case refused(String)
    case noAnswer
}

/// Why the vault asks for a token (`push.token-needed`, §14.1, §14.2).
public enum PushTokenReason: String, Equatable, Sendable {
    case tokenGone = "token_gone"
    case tokenInvalid = "token_invalid"
    /// The token is fine; only the gateway's blob for it is no longer valid.
    case blobInvalid = "blob_invalid"

    /// The reason of a `push.token-needed`'s body; `token_gone` when it has none or one this app does not know (the token is
    /// then replaced, the safe choice).
    static func of(_ o: JsonObject) -> PushTokenReason {
        VaultJSON.string(o, "reason").flatMap(PushTokenReason.init(rawValue:)) ?? .tokenGone
    }
}
