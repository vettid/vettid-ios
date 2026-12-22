import Foundation
import VettIDCrypto

// Apple push registration (VAULT-MESSAGING §14.1; PUSH-GATEWAY §5.1, §11.2): the three ops the app sends over its end-to-end
// session (it never talks to the push gateway) and the vault's request for a fresh token. Mirrors vettid-android `PushApi.kt`
// and `Push.kt`. The outcomes never throw: a failed call changes nothing already registered (§14.1). No token or code is ever
// logged or kept here.
extension VaultApi {
    public static let typePushRegister = "push.register"
    public static let typePushConfirm = "push.confirm"
    public static let typePushUnregister = "push.unregister"
    /// The vault's durable request for a token (§14.1), received as an event.
    public static let typePushTokenNeeded = "push.token-needed"
    /// The longest `retry_after` the app obeys (the vault sends at most 3600).
    public static let pushRetryAfterMax: Int64 = 3600

    /// `push.register{platform: "apns", token, app_id, environment}`: [token] is the device token in lowercase hex,
    /// [environment] `production` or `sandbox`.
    public func pushRegister(token: String, appID: String, environment: String) async -> PushRegisterOutcome {
        let body = JsonBuilder()
            .string("platform", "apns").string("token", token).string("app_id", appID).string("environment", environment)
        do {
            return .registered(try Self.pushState(try await device.op(Self.typePushRegister, body: body.bytes())))
        } catch {
            return Self.registerOutcome(error)
        }
    }

    /// `push.confirm{code}` with the challenge code the gateway pushed to the token (1 to 64 base64url characters: another is
    /// not sent).
    public func pushConfirm(code: String) async -> PushConfirmOutcome {
        guard PushChallengeCode.valid(code) else { return .refused("bad_request") }
        do {
            let body = JsonBuilder().string("code", code).bytes()
            return .confirmed(try Self.pushState(try await device.op(Self.typePushConfirm, body: body)))
        } catch {
            return Self.confirmOutcome(error)
        }
    }

    /// `push.unregister{}` (the body is exactly `{}`): true when the vault answered, also when it held no registration.
    public func pushUnregister() async -> Bool {
        (try? await device.op(Self.typePushUnregister, body: VaultJSON.empty)) != nil
    }

    /// `push` on this app's own `device.list` entry (§10.3); nil without a registration in force.
    public func pushStateOfThisApp() async throws -> PushState? {
        let id = device.deviceID
        return try await deviceList().first { $0.id == id }?.push
    }

    /// The `push` member of a `{push: <state>}` answer; a reply without a readable one is a ``VaultStateError``.
    static func pushState(_ body: [UInt8]) throws -> PushState {
        struct Reply: Decodable { let push: PushState }
        do { return try VaultJSON.decode(Reply.self, body).push } catch { throw VaultStateError(message: "push state") }
    }

    static func registerOutcome(_ error: Error) -> PushRegisterOutcome {
        guard let e = error as? VaultOpError else { return .noAnswer }
        switch e.code {
        case "unavailable": return .unavailable
        case "gateway_error": return .gatewayError(retryAfter: retryAfter(e))
        case "limit": return .limit
        case "": return .noAnswer
        default: return .refused(e.code)
        }
    }

    static func confirmOutcome(_ error: Error) -> PushConfirmOutcome {
        guard let e = error as? VaultOpError else { return .noAnswer }
        switch e.code {
        case "gateway_error":
            if e.detail == "challenge_expired" || e.detail == "challenge_invalid" { return .challengeFailed }
            return .gatewayError(retryAfter: retryAfter(e))
        case "bad_request": return e.detail == "no_pending_registration" ? .noPending : .refused("bad_request")
        case "unavailable": return .unavailable
        case "": return .noAnswer
        default: return .refused(e.code)
        }
    }

    /// The error body's `retry_after`, 1 to ``pushRetryAfterMax`` seconds; nil without a positive one.
    static func retryAfter(_ e: VaultOpError) -> Int64? {
        guard let body = e.body, let n = VaultJSON.int(VaultJSON.object(body), "retry_after"), n > 0 else { return nil }
        return min(n, pushRetryAfterMax)
    }

    /// The reason of a `push.token-needed` event.
    public static func pushTokenNeededReason(_ m: VaultMessage) -> PushTokenReason { PushTokenReason.of(m.object) }
}

/// A push challenge code (PUSH-GATEWAY §5.1, VAULT-MESSAGING §14.1): 1 to 64 characters of the base64url alphabet.
public enum PushChallengeCode {
    public static func valid(_ code: String) -> Bool {
        guard (1...64).contains(code.utf8.count) else { return false }
        return code.utf8.allSatisfy {
            ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A) || $0 == 0x2D || $0 == 0x5F
        }
    }
}
