import Foundation
import VettIDAltChan
import VettIDAttestation
import VettIDCrypto
import VettIDKeys
import VettIDRelay
import VettIDVault

/// Turns every failure of the layers below into a ``VaultFailure`` for the screens. Mirrors vettid-android `vaultGuard`
/// and `VaultManager`'s `memberFailure`, `opFailure` and `enrollFailure`.
public enum VaultFailures {
    /// The code of a failure of this phone's stored keys or files: what it stores for the vault could not be read (the
    /// root screen says ``FailureKind/localState``).
    static let codeKeystore = "keystore"

    /// The code of a change refused with nothing sent while an earlier credential operation is not settled
    /// (VAULT-MESSAGING §11.14.9 step 1).
    static let codeCredentialUnsettled = "credential_unsettled"

    // swiftlint:disable cyclomatic_complexity
    /// [e] as a ``VaultFailure``; a cancellation stays one.
    static func map(_ e: any Error) -> any Error {
        switch e {
        case let f as VaultFailure: f
        case is CancellationError: e
        case let m as MemberApiError:
            VaultFailure(memberFailure(m), code: m.code, retryAfterSeconds: Int64(m.retryAfterSeconds), cause: m)
        case let o as VaultOpError:
            VaultFailure(opFailure(o.code, type: o.type), code: o.code, retryAfterSeconds: retryAfter(o), cause: o, limit: limit(o))
        case let r as AltRefused: refused(r)
        case let t as TimeScaleRefused: VaultFailure(.timeScale, code: "time_scale", cause: t)
        case let a as AttestationError: VaultFailure(enclaveFailure(a), code: "enclave", cause: a)
        case let l as ReleaseLogFailure: releaseLog(l)
        case let r as AltResultFailure: VaultFailure(.other, code: "unreadable_result", cause: r)
        case let c as AltChannelFailure: VaultFailure(.noResponse, cause: c)
        case let s as VaultStateError: VaultFailure(noResponse(s) ? .noResponse : .other, cause: s)
        // The state this phone stored for the vault does not decode: the root screen says so, with the way out.
        case let u as StoredStateUnreadable: VaultFailure(.other, code: codeKeystore, cause: u)
        case let u as CredentialUnsettled: VaultFailure(.credentialUnsettled, code: codeCredentialUnsettled, cause: u)
        case let u as RequestUnanswered: VaultFailure(.noResponse, cause: u)
        case let n as NotATransferCode:
            VaultFailure(n.expired ? .inviteExpired : .inviteInvalid, code: VaultManager.codeNotTransfer, cause: n)
        case let p as PairingRejected: VaultFailure(.rejected, code: "rejected", cause: p)
        // The pairing's fin did not reach the vault: the code is spent, the member scans a new one.
        case let p as PairingNotCompleted: VaultFailure(.inviteUnavailable, code: "pairing_not_completed", cause: p)
        // The link's open token (a pairing or transfer code) is spent, revoked or expired (VAULT-MESSAGING §8.6).
        case let o as OpenTokenRefused:
            VaultFailure(o.relay.code == RelayError.tokenExpired ? .inviteExpired : .inviteUnavailable, code: o.relay.code, cause: o)
        case let r as RelayError: relay(r)
        // An outbox entry held for a relay quota (VAULT-MESSAGING §8.6): kept, and sent once the quota allows.
        case let q as QuotaWait: VaultFailure(.relayQuota, code: RelayError.quotaExceeded, cause: q)
        // An outbox entry held by the lock gate (nothing but the lock while one is pending), or by a stop: kept, and sent later.
        case let h as OutboxHeld: VaultFailure(.other, code: VaultManager.codeLockPending, cause: h)
        case let u as URLError: VaultFailure(u.code == .notConnectedToInternet ? .offline : .network, cause: u)
        case let k as KeysError: keys(k)
        case let a as AppAttestError: appAttest(a)
        case let m as MemberApiMalformed: VaultFailure(.other, code: "malformed", cause: m)
        case let c as CryptoError: VaultFailure(.other, code: "crypto", cause: c)
        default: VaultFailure(.other, cause: e)
        }
    }
    // swiftlint:enable cyclomatic_complexity

    /// The code of a failure that the phone's clock explains (a relay `timestamp_stale`, answers dropped for their time).
    static let codeClockSkew = "clock_skew"

    /// A relay's refusal (RELAY-PROTOCOL §7.1) by what it says: a stale signature that three fresh ones did not cure is the
    /// phone's clock (§4.1), `rate_limited` is the rate limit's text, and the quota and the size have their own. A server
    /// fault (5xx) and a code the app does not know are the network's.
    static func relay(_ r: RelayError) -> VaultFailure {
        switch r.code {
        case RelayError.timestampStale: return VaultFailure(.clockOff, code: codeClockSkew, cause: r)
        case RelayError.rateLimited:
            return VaultFailure(.rateLimited, code: r.code, retryAfterSeconds: Int64(r.retryAfterSeconds), cause: r)
        case RelayError.quotaExceeded: return VaultFailure(.relayQuota, code: r.code, cause: r)
        case RelayError.payloadTooLarge: return VaultFailure(.payloadTooLarge, code: r.code, cause: r)
        // A response over the size read (not the relay's 413): a network or server failure.
        case RelayError.responseTooLarge: return VaultFailure(.network, code: r.code, cause: r)
        // §8.6: a standing token that expired is refreshed, or the connection made again, by the app itself; to the member it is
        // a passing failure (chosen; not in the spec). An open token's is the link's (``OpenTokenRefused``). `token_invalid` is not cured by trying again: a refusal.
        case RelayError.tokenExpired: return VaultFailure(.network, code: r.code, cause: r)
        default:
            // 4xx the relay meant (a revoked or expired token, an unknown mailbox, a bad signature): not a passing state of
            // the network, and trying again unchanged will not help.
            guard r.status >= 400, r.status < 500, !r.code.hasPrefix("http_") else { return VaultFailure(.network, cause: r) }
            return VaultFailure(.relayRefused, code: r.code, cause: r)
        }
    }

    /// The code of a manifest refused by the release log check (VAULT-MESSAGING §11.10.1).
    static let codeReleaseLog = "release_log"

    /// A manifest refused by the release log check (§11.10.1): one of its two messages; nothing was sent.
    static func releaseLog(_ l: ReleaseLogFailure) -> VaultFailure {
        VaultFailure(l.message == .updateApp ? .releaseLogUpdateApp : .releaseLogFailed, code: codeReleaseLog, cause: l)
    }

    /// A refusal of the app's own rules before anything was sent (§11.10.6, §13.2).
    private static func refused(_ r: AltRefused) -> VaultFailure {
        switch r {
        case .rollbackRelease: VaultFailure(.rollback, code: "rollback_release", cause: r)
        case .notYetRouted: VaultFailure(.vaultUnavailable, code: VaultManager.codeReleaseNotRouted, cause: r)
        case .manifestOlder: VaultFailure(.manifest, code: "manifest_older", cause: r)
        case .notPaired: VaultFailure(.other, code: "not_paired", cause: r)
        }
    }

    /// The keys (IOS-PLAN §6.3): a locked iPhone is temporary and never a loss; no secure hardware refuses before
    /// anything is made or sent; anything else is this phone's stored state.
    private static func keys(_ k: KeysError) -> VaultFailure {
        switch k {
        case .unavailable: VaultFailure(.phoneLocked, code: "phone_locked", cause: k)
        case .noSecureHardware: VaultFailure(.hardwareKeys, code: "secure_hardware", cause: k)
        case .missing, .invalid, .corrupt, .unknownFormat: VaultFailure(.other, code: codeKeystore, cause: k)
        }
    }

    /// App Attest (IOS-PLAN §6.2): Apple unreachable after the retries; the attested key gone at an assertion is "this
    /// phone no longer holds the keys" (``FailureKind/deviceSecret``); any other refusal is tried again.
    private static func appAttest(_ a: AppAttestError) -> VaultFailure {
        switch a {
        case .appleUnreachable: VaultFailure(.appleUnreachable, code: "app_attest_unreachable", cause: a)
        case .keyGone: VaultFailure(.deviceSecret, code: VaultFailure.codeAppAttestKeyGone, cause: a)
        // Temporary: the next enrollment request first forgets the keys no kept request names (``Attester/prune``).
        case .pendingFull: VaultFailure(.retry, code: "app_attest_pending_full", cause: a)
        case .failed: VaultFailure(.other, code: "app_attest", cause: a)
        }
    }

    /// The device client's waits that ran out (an answer, `vault.enrolled`, `device.paired`).
    static func noResponse(_ s: VaultStateError) -> Bool {
        s.message.contains("no response") || s.message.hasPrefix("no ") && s.message.contains(" within ")
    }

    /// The opened `vault.enroll.result`'s refusal (§11.3).
    static func enrollFailure(_ code: String?) -> FailureKind {
        switch code {
        case "vault_exists": .vaultExists
        case "attestation": .attestation
        case "manifest", "release_key": .manifest
        // IOS-PLAN §4.4 (2): the enclave's code names itself.
        case let code?: .vaultCode(shownCode(code))
        default: .other
        }
    }

    // swiftlint:disable:next cyclomatic_complexity
    static func memberFailure(_ e: MemberApiError) -> FailureKind {
        switch e.code {
        case MemberApiError.unauthorized: .unauthorized
        case MemberApiError.clockSkew: .clock
        case MemberApiError.invalidCode: .setupCodeInvalid
        case MemberApiError.termsRequired: .termsRequired
        case MemberApiError.rateLimited: .rateLimited
        case MemberApiError.vaultUnavailable: e.servicePaused ? .servicePaused : .vaultUnavailable
        case MemberApiError.releaseStarting: .vaultUnavailable
        case MemberApiError.releaseUnavailable: .releaseEnded
        case MemberApiError.notFound: .notFound
        case MemberApiError.manifestUnavailable: .manifestUnavailable
        default: .other
        }
    }

    /// The vault's error [code] to a request of [type] (the type matters only for `forbidden`, IOS-PLAN §4.4 (3)). This is
    /// the request-level mapping: `forbidden` while an unresolved change is being decided ("Another phone became the
    /// holder", IOS-PLAN §6.3, 0.1.13) is handled where the change is decided, by a change of its own.
    static func opFailure(_ code: String, type: String = "") -> FailureKind {
        switch code {
        // §3.5.9, §10.1 (0.51.2, 0.52.0): with or without `{"reason": "no_holder"}`.
        case codeCredentialRequired: .credentialRequired
        case codeForbidden: holderOnly(type) ? .notHolder : .vaultCode(codeForbidden)
        case codeTransferIncomplete where moveGatedTypes.contains(type): .moveNotFinished
        default: mappedOpFailure(code) ?? .vaultCode(shownCode(code))
        }
    }

    // swiftlint:disable:next cyclomatic_complexity
    private static func mappedOpFailure(_ code: String) -> FailureKind? {
        switch code {
        case "bad_pin": .badPin
        case "bad_password": .badPassword
        case "backoff": .backoff
        case "credential_frozen": .credentialFrozen
        case "rotation_required": .rotationRequired
        case "not_found": .notFound
        case "unsupported_type", "ttl_not_allowed": .notSupported
        case "connection_unavailable": .connectionUnavailable
        case "claim_unavailable", "accept_failed": .inviteUnavailable
        case "blocked": .blocked
        case "credential_locked": .credentialLocked
        case "conflict": .conflict
        case "limit": .limit
        case "in_use": .inUse
        case "stale_credential", "utk_invalid": .noResponse
        case "owner_check_required": .ownerCheckRequired
        // Release R (§11.14).
        case "busy": .busy
        case "retry": .retry
        case "counter_unavailable": .counterUnavailable
        case "stored_mismatch": .storedMismatch
        case "weak_password": .weakPassword
        case "device_secret": .deviceSecret
        case codeTransferIncomplete: .transferIncomplete
        case "response_too_large": .responseTooLarge
        default: nil
        }
    }

    static let codeCredentialRequired = "credential_required"
    static let codeForbidden = "forbidden"
    /// What ``FailureKind/vaultCode(_:)`` shows for a code that is not `[a-z0-9_]{1,40}`.
    public static let unknownCode = "unknown"

    /// The holder-only types of VAULT-MESSAGING §3.5.9 the app sends: ANDROID-PLAN 0.1.57's list, with `credential.unlock`
    /// (0.52.0), `.rotate`, `.password.change` and every `device.transfer.*` that §3.5.9 also names.
    static let holderOnlyTypes: Set<String> = [
        "vault.owner-check", "pin.change", "vault.secret.renew", "account.name.set", "vault.delete", "credential.get",
        "credential.ack", "credential.reset", "credential.unlock", "credential.rotate", "credential.password.change",
    ]

    /// (VAULT-MESSAGING 0.83.11 §11.14.10) The requests the vault answers `transfer_incomplete` before the new phone's first
    /// unlock from storage: ``FailureKind/moveNotFinished``. Every other type keeps ``FailureKind/transferIncomplete``. Mirrors
    /// vettid-android `VaultCodes.MOVE_GATED`.
    static let moveGatedTypes: Set<String> = [
        "connection.authenticate.approve", "leash.grant.issue", "device.pair.approve", "share.rule.set",
    ]

    static let codeTransferIncomplete = "transfer_incomplete"

    static func holderOnly(_ type: String) -> Bool { holderOnlyTypes.contains(type) || type.hasPrefix("device.transfer.") }

    /// The code as ``FailureKind/vaultCode(_:)`` shows it (IOS-PLAN §4.4 (2)): [code] when it matches `[a-z0-9_]{1,40}`,
    /// else ``unknownCode``. Nothing else of the error (its `message`, its body) is ever shown.
    public static func shownCode(_ code: String) -> String {
        let allowed = { (b: UInt8) in
            (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(b) || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(b)
                || b == UInt8(ascii: "_")
        }
        return (1...40).contains(code.utf8.count) && code.utf8.allSatisfy(allowed) ? code : unknownCode
    }

    /// What a failed check of the vault's software means for the member (§11.2, §11.10.1). None of these is
    /// ``FailureKind/attestation``, which is the vault refusing this PHONE's attestation.
    static func enclaveFailure(_ e: AttestationError) -> FailureKind {
        if case .release(_, unknown: true) = e { return .releaseUnknown }
        return e.isManifest ? .manifest : .enclave
    }

    /// The longest wait taken from a vault's `retry_after`, as the relay and the member API cap theirs (one day). A larger
    /// value waits this long. (chosen; not in the spec)
    public static let maxRetryAfterSeconds: Int64 = 86_400

    /// A vault error's `retry_after` (§10.1, 0.17.0): 0 when absent or not a positive integer, at most
    /// ``maxRetryAfterSeconds``.
    static func retryAfter(_ e: VaultOpError) -> Int64 {
        guard let body = e.body, let n = VaultJSON.int(VaultJSON.object(body), "retry_after"), n > 0 else { return 0 }
        return min(n, maxRetryAfterSeconds)
    }

    /// A `limit` error's limit (§10.1, 0.21.0: `{limit, max, size?}`); nil for another error or a body without a name.
    static func limit(_ e: VaultOpError) -> VaultLimit? {
        guard e.code == "limit", let body = e.body else { return nil }
        let o = VaultJSON.object(body)
        guard let name = VaultJSON.string(o, "limit"), !name.isEmpty else { return nil }
        func n(_ k: String) -> Int64? { VaultJSON.int(o, k).flatMap { $0 >= 0 ? $0 : nil } }
        return VaultLimit(name, max: n("max"), size: n("size"))
    }
}

/// Which vaults this app serves (IOS-PLAN ID8; VAULT-MESSAGING §11.10.9): only those whose release lists `recovery_r`.
/// The iPhone app has none of the requests from before release R. Mirrors vettid-android `ReleasePath` without its
/// earlier path.
enum ReleasePath {
    static let codeReleaseTooOld = "release_too_old"

    /// Refuses, before anything is built or sent, an instance (or bundle) whose [capabilities] lack `recovery_r`.
    static func requireR(_ capabilities: [String]) throws {
        guard capabilities.contains(Capabilities.recoveryR) else { throw VaultFailure(.releaseTooOld, code: codeReleaseTooOld) }
    }

    /// (0.83.3) Whether the vault lists `vote_rows`: only then are `other_rows` and `rows_unavailable` sent (§10.19.6 step 3).
    static func voteRows(_ capabilities: [String]) -> Bool { capabilities.contains(Capabilities.voteRows) }

    /// Whether the vault lists `item_ways` (§11.10.9; ANDROID-PLAN decision 17): only then is anything of AA7 shown.
    static func itemWays(_ capabilities: [String]) -> Bool { capabilities.contains(Capabilities.itemWays) }

    /// Whether recovery is offered: always for a release before R, else only with `recovery_offered`.
    static func recoveryOffered(_ capabilities: [String]) -> Bool {
        !capabilities.contains(Capabilities.recoveryR) || capabilities.contains(Capabilities.recoveryOffered)
    }
}

public extension VaultFailure {
    /// (iPhone, IOS-PLAN §6.2) The attested App Attest key is gone: "this phone no longer holds the keys", which an
    /// earlier phone secret cannot help.
    static let codeAppAttestKeyGone = "app_attest_key_gone"
}
