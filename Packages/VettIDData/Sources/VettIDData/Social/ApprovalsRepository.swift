import Foundation
import Observation
import VettIDCrypto
import VettIDVault

/// The vault calls behind ``ApprovalsManager`` (VAULT-MESSAGING §10.4, §10.12, §10.13, §6.8), one per type, as
/// ``VaultApi`` has them; a test passes its own.
public protocol ApprovalOps: Sendable {
    /// [documentSha256]: the hash of the document this device fetched and showed (0.89.0 §10.4 "Approval documents").
    func authenticateApprove(_ requestID: String, documentSha256: String?) async throws
    /// `connection.authenticate.document` (0.89.0): the challenge's document, standard base64; nil when the answer has no
    /// `document` string.
    func authenticateDocument(_ requestID: String) async throws -> String?
    func authenticateDeny(_ requestID: String) async throws
    func grantList() async throws -> JsonObject
    func grantDecide(_ requestID: String, approve: Bool, choice: GrantChoice) async throws -> JsonObject
    func criticalUseList() async throws -> JsonObject
    func criticalUseGet(_ requestID: String) async throws -> JsonObject
    func criticalUseApprove(_ requestID: String, password: String, payloadSha256: [UInt8]) async throws -> String?
    func criticalUseDeny(_ requestID: String) async throws
    func shareDecide(_ ruleID: String, include: [String], decline: [String]) async throws -> JsonObject
    func shareDecide(_ ruleID: String, items: [String], approve: Bool) async throws -> JsonObject
    func sessionDeny(_ requestID: String) async throws
    /// `device.session.approve{request_id, seconds}` (§6.8): the answer's `expires_at` (RFC 3339), or nil when it has none.
    func sessionApprove(_ requestID: String, seconds: Int?) async throws -> String?
    /// Ends a desktop's or an agent's access session (`device.session.end`, §6.8).
    func sessionEnd(deviceID: String) async throws
    /// `device.list` (§10.3): the member's devices, with each access session's end.
    func deviceList() async throws -> [DeviceEntry]
    func approvalDecide(_ approvalID: String, approve: Bool) async throws -> String?
    /// One page of `share.pending.list` (0.21.0, §10.12) from [after].
    func sharePendingPage(after: String?, limit: Int?) async throws -> JsonObject
    /// One page of `share.rule.list` from [after]: the rules' tags and the subject's other rules.
    func shareRulePage(after: String?) async throws -> JsonObject
    /// One page of `pending.list` (VAULT-MESSAGING 0.70.0 §10.4.2) from [after], with the vault's time.
    func pendingListPage(after: String?, limit: Int?) async throws -> PendingListPage
}

extension VaultApi: ApprovalOps {
    public func sharePendingPage(after: String?, limit: Int?) async throws -> JsonObject {
        try await sharePendingList(after: after, limit: limit)
    }

    public func shareRulePage(after: String?) async throws -> JsonObject { try await shareRuleList(after: after) }
}

/// Everything that waits for the member's decision (ANDROID-PLAN §4 Approvals), as ``Repositories.swift`` describes the
/// repositories: the connection requests of either side (they move here from the Connections list, IOS-PLAN §8 I2.3,
/// as in vettid-android), member authentication, grant requests, share decisions, critical-item uses, and desktop and
/// agent requests. Every failure is a ``VaultFailure``; a request the vault no longer knows (`not_found`) leaves the list.
/// Deciding an ask marks its feed item read. Mirrors vettid-android `ApprovalsRepository`.
@MainActor
public protocol ApprovalsRepository: ConnectionRequestsRepository {
    /// Everything waiting, newest first; expired requests are left out. The connection requests are ``requests``.
    var approvals: [PendingApproval] { get }

    /// Counts the times every approval was dropped from memory (a lock, a hold, a wipe; IOS-PLAN §6.9), so that an
    /// approval gone from ``approvals`` is not taken to be decided when it was only dropped.
    var forgetCount: Int { get }

    /// Whether the open list is known: read since the approvals were last dropped (a lock, a hold, a wipe), with the asks
    /// that arrive only as events answered. Until then an ask missing from ``approvals`` is not known to have ended.
    var listLoaded: Bool { get }

    /// Whether the approval [key], missing from ``approvals``, may only have been dropped from memory rather than decided
    /// or expired (IOS-PLAN §6.9): an ask that only events bring (``PendingApproval/eventOnly(key:)``) and that has not
    /// arrived since the approvals were last dropped. A request a vault list names is read again, so missing means ended.
    func mayHaveBeenDropped(_ key: String) -> Bool

    /// Whether the ask [key] was withdrawn by its challenger (VAULT-MESSAGING 0.80.0 §10.4): `sync.event
    /// {connection.authenticate.decided, withdrawn: true}` named it since the vault was last opened. Observed.
    func wasWithdrawn(_ key: String) -> Bool

    /// Why the last read of the asks that arrive only as events (`pending.list`, VAULT-MESSAGING 0.70.0 §10.4.2) failed;
    /// ``FailureKind/ownerCheckRequired`` when the vault is held; nil when it was answered, or the vault does not know it.
    /// The screen says so, with Retry unless held; the quiet reads themselves stay quiet.
    var openAsksError: FailureKind? { get }

    /// Re-reads what the vault lists (the connection requests, the grant and critical-item requests) and drops expired
    /// and decided requests kept from events.
    func refreshApprovals() async throws

    /// Fetches a critical-item request's payload (`critical-secret-use.get`) when the app has only its hash; it is shown,
    /// and the approval offered, only if it matches the hash (``CriticalUse/payloadVerified``).
    func loadCriticalUse(_ requestID: String) async throws

    /// Opens the credential's unlock window with [password] and signs the challenge (§10.4) in the purpose form. Refused
    /// (``FailureKind/other``, nothing sent) for a challenge held with a document (0.89.0 "Approval documents"): that one
    /// is approved only over its document, from the screen that showed it.
    func approveAuthentication(_ requestID: String, password: String) async throws

    /// Fetches the document of [request], a challenge that carries one, and checks it against what the vault said of it
    /// (0.89.0 §10.4 "Approval documents"): a ``ApprovalDocument/Failure`` means it cannot be shown, and the request can
    /// only be denied. A vault failure (`not_found`: the ask ended) is thrown.
    func authenticationDocument(_ request: AuthenticationRequest) async throws -> Result<ApprovalDocument, ApprovalDocument.Failure>

    /// Opens the credential's unlock window with [password] and signs the challenge in the document form over [document],
    /// the document the screen showed whole. When the vault answers `document_not_fetched`, the document is fetched again:
    /// the same bytes are approved again once; anything else comes back as ``DocumentApproval/changed(_:)``, nothing
    /// approved and the request still open.
    func approveAuthentication(_ request: AuthenticationRequest, password: String, document: ApprovalDocument) async throws
        -> DocumentApproval

    func denyAuthentication(_ requestID: String) async throws

    /// Approves the grantable entries (``GrantRequest/grantable``) or denies the whole request (a decline, §10.4.1).
    func decideGrant(_ requestID: String, approve: Bool) async throws

    /// Decides a grant request entry by entry (§10.12 `grant.decide`): the indexes granted, category entries answered
    /// with the member's item, and the uses and lifetime the member chose.
    func decideGrant(_ requestID: String, decision: GrantDecision) async throws

    /// One use of a critical item, consented with the credential password (§10.13), only for a payload the member saw
    /// that matches its hash. Returns the status the connection receives (`ok`, `unsuitable`, `unavailable`); a wrong
    /// password (`bad_password`) leaves the request waiting.
    func approveCriticalUse(_ requestID: String, password: String) async throws -> String?

    func denyCriticalUse(_ requestID: String) async throws

    /// Includes [include] and declines [decline], items of one share rule's question (§10.12).
    func decideShare(_ ruleID: String, include: [String], decline: [String]) async throws

    /// Declines a desktop's or agent's request (§6.8), by its ``PendingApproval/key``.
    func declineDeviceRequest(_ key: String) async throws
    /// Approves the request [shown] an agent holds for approval (`approval.decide{approve: true}`, §6.8): only if the request
    /// listed now is that one, byte for byte (its time of arrival aside), the approvals were not dropped since [generation] (the
    /// ``forgetCount`` when the screen showed it), and [stillShown] says the screen still shows what it showed; judged again just
    /// before the send. Only what the app shows in full (AA5, AA8), and a run with a `cwd` only when the item's settings, read
    /// once the session is open, allow it. Nothing is sent otherwise: ``FailureKind/requestChanged`` for a request, or an item
    /// list, that changed since it was shown; ``FailureKind/notSupported`` for what this version does not approve (an op it
    /// cannot show, a run whose `cwd` the settings do not allow); ``FailureKind/notFound`` for one that is gone. The vault's
    /// `result` is the answer; a request referred again (`referred`) leaves, the new one comes as a new approval.
    ///
    /// [target]: for a desktop's held block or removal, its connection as the screen named it (ANDROID-PLAN 0.1.145, 0.1.146):
    /// approved only while the connection list names it the same way, judged here as well as by [stillShown].
    func approveDeviceRequest(
        _ shown: DeviceRequest, generation: Int, target: DesktopTargets.Shown?, stillShown: @escaping @MainActor () -> Bool
    ) async throws -> DeviceDecision
    /// Approves an access-session request (`device.session.approve{request_id, seconds}`, VAULT-MESSAGING §6.8) for [seconds]
    /// (60 to 86,400): only the request [shown], as the list holds it now (byte for byte, its time of arrival aside), the
    /// approvals not dropped since [generation] (the ``forgetCount`` when the screen showed it), and [stillShown] says the
    /// screen still shows what it showed. Nothing is sent otherwise: ``FailureKind/requestChanged`` for a request that changed,
    /// ``FailureKind/notSupported`` for anything but a session request or a length out of range, ``FailureKind/notFound`` for one
    /// that is gone. The answer's `expires_at` is ``DeviceDecision/expiresAt``.
    func approveSessionRequest(
        _ shown: DeviceRequest, seconds: Int, generation: Int, stillShown: @escaping @MainActor () -> Bool
    ) async throws -> DeviceDecision
    /// AA8 "Fail closed": whether a run of [itemID] with a `cwd` and no `member_folder` may be approved for [agentID], from the
    /// item's settings read now: only when they carry `run` without `folders`. nil: the read failed (a retry may answer).
    func runCwdRule(agentID: String, itemID: String) async -> Bool?
    /// AA8 "Approving and the pin": whether the item's settings, read now, record [program] at that path with that fingerprint.
    /// False for a read that fails.
    func programRecorded(agentID: String, itemID: String, program: String, sha256: String) async -> Bool
    /// When each desktop's or agent's access session ends, by device, as the vault last said (VAULT-MESSAGING 0.78.0 §6.8
    /// step 3: a renewal request is one from a device whose session has not expired).
    var deviceSessions: [String: Date] { get }
    /// A `device.list` read was answered since the vault was last forgotten.
    var deviceSessionsKnown: Bool { get }
    /// Counts the answered `device.list` reads.
    var deviceSessionReads: Int { get }
    /// Bumped at every change of ``deviceSessions``.
    var deviceSessionsVersion: Int { get }
    /// Whether the vault is held (§3.6.3): nothing is ended while it is.
    var vaultHeld: Bool { get }
    /// Reads `device.list` for the sessions' ends; a failure changes nothing.
    func readDeviceSessions() async throws
    /// A screen asks for the sessions to be read again on `device.session` events and the lists' reads while it holds the
    /// answer (let go when it goes; a lock ends it).
    func askDeviceSessions() -> DeviceSessionsAsk
    /// "Deny and end access now": `device.session.end{device_id}` alone; the device's asks leave with it.
    func endDeviceAccess(_ deviceID: String) async throws
}

extension ApprovalsRepository {
    /// ``approveDeviceRequest(_:generation:target:stillShown:)`` for a request that names no connection.
    public func approveDeviceRequest(
        _ shown: DeviceRequest, generation: Int, stillShown: @escaping @MainActor () -> Bool
    ) async throws -> DeviceDecision {
        try await approveDeviceRequest(shown, generation: generation, target: nil, stillShown: stillShown)
    }
}
