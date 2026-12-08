import Foundation
import VettIDCrypto

/// A field of the member's item as a grant request names it (VAULT-MESSAGING 0.21.0 §10.12 `labels`): its id, label and
/// kind, never its value.
public struct GrantFieldLabel: Equatable, Sendable, Codable {
    public var fieldID: String
    public var label: String
    public var kind: String

    public init(fieldID: String, label: String, kind: String) {
        self.fieldID = fieldID
        self.label = label
        self.kind = kind
    }
}

/// An entry of a grant request (§10.12): an item the asker names (`kind` `item`), or a category the member answers with
/// one of their items. [label] is the asker's own words. For an available `item` entry the member's vault adds the
/// item's current [name], [category] and the [labels] of the fields it would grant (0.21.0). Mirrors vettid-android
/// `GrantEntry`.
public struct GrantEntry: Equatable, Sendable {
    public var kind: String
    public var ref: String
    public var label: String?
    public var available: Bool
    public var name: String?
    public var category: String?
    public var labels: [GrantFieldLabel]?
}

/// The member's answer to a grant request (§10.12): [items] the entry indexes granted; [answers] the member's item for
/// a category entry (index → item id); [uses] (1–100) and [expiresInSeconds] (60–31,536,000) replace the request's when
/// set. Mirrors vettid-android `GrantDecision`.
public struct GrantDecision: Equatable, Sendable {
    public var items: [Int]
    public var answers: [Int: String]
    public var uses: Int?
    public var expiresInSeconds: Int?

    public init(items: [Int], answers: [Int: String] = [:], uses: Int? = nil, expiresInSeconds: Int? = nil) {
        self.items = items
        self.answers = answers
        self.uses = uses
        self.expiresInSeconds = expiresInSeconds
    }
}

/// An item waiting for a share decision (§10.12 `share.pending`). Since 0.23.0: [askRuleID] names the `ask` rule of the
/// same subject that holds it in an `auto` rule, and [shared] says another rule of the subject already shares it, which
/// a decline stops. [alsoIn] are the subject's other rules where it waits too (one answer for all, ``ShareQuestions``).
/// Mirrors vettid-android `ShareItem`.
public struct ShareItem: Equatable, Sendable {
    public var itemID: String
    public var name: String
    public var category: String
    public var sensitivity: String
    public var askRuleID: String?
    public var shared: Bool
    public var alsoIn: [String]

    public init(
        itemID: String, name: String, category: String, sensitivity: String, askRuleID: String? = nil, shared: Bool = false,
        alsoIn: [String] = []
    ) {
        self.itemID = itemID
        self.name = name
        self.category = category
        self.sensitivity = sensitivity
        self.askRuleID = askRuleID
        self.shared = shared
        self.alsoIn = alsoIn
    }
}

/// Why a connection challenges the member (§10.4 "Purpose", 0.65.0): a sign-in to something it runs, an approval of what
/// `context` names, or neither. A challenge without a purpose, or with a value this app does not know, is ``absent`` and
/// is shown as before 0.65.0.
public enum AuthenticationPurpose: Equatable, Sendable {
    case absent
    case signin
    case approval

    /// The wire value's purpose; any other value (or none) is ``absent``.
    public static func of(_ value: String?) -> AuthenticationPurpose {
        switch value {
        case "signin": .signin
        case "approval": .approval
        default: .absent
        }
    }
}

/// `connection.authenticate.pending` (§10.4): sign a connection's challenge with the credential key.
public struct AuthenticationRequest: Equatable, Sendable {
    public var requestID: String
    public var connectionID: String
    public var context: String?
    public var receivedAt: Date
    public var exp: Date?
    /// Why it is asked (0.65.0); ``AuthenticationPurpose/absent`` when the challenge has none.
    public var purpose: AuthenticationPurpose = .absent
    /// The number the sign-in screen shows too (0.79.0 §10.4 "Match code"), only on a sign-in and only when valid
    /// (``matchCode(_:purpose:)``); display only, never a proof that the screen is the real service.
    public var matchCode: String?
    /// (0.89.0 §10.4 "Approval documents") On an approval challenge that carries a document: `document_sha256`, standard
    /// base64 of its SHA-256, as the vault sent it (checked only against the fetched document, ``ApprovalDocument``).
    /// Never the document itself, which `connection.authenticate.document` fetches.
    public var documentSha256: String?
    /// The document's byte length (`document_size`), when the vault gave a plain integer.
    public var documentSize: Int?
    /// `document_required: true`: an approval that does not sign the document cannot count.
    public var documentRequired = false

    /// Whether the challenge carries a document (§10.4: once the app shows documents, approved only from that screen).
    public var hasDocument: Bool { documentSha256 != nil }

    /// [raw] as a challenge's match code: exactly 2 or 3 ASCII digits, kept as written ("07" stays "07"), and only with
    /// `purpose: "signin"`. Anything else is ignored, not refused: the challenge is shown as one without a code. The code
    /// is never read from `context` (§10.4).
    public static func matchCode(_ raw: String?, purpose: AuthenticationPurpose) -> String? {
        guard purpose == .signin, let raw, (2...3).contains(raw.utf8.count), raw.utf8.allSatisfy({ (0x30...0x39).contains($0) })
        else { return nil }
        return raw
    }
}

/// `grant.pending`, or an entry of `grant.list`'s `pending` (§10.12): a connection asks to read items.
public struct GrantRequest: Equatable, Sendable {
    public var requestID: String
    public var connectionID: String
    public var entries: [GrantEntry]
    public var uses: Int?
    public var expiresIn: Int64?
    public var reason: String?
    public var receivedAt: Date
    public var exp: Date?

    /// The entries an approval grants now (named items that exist); category entries need an answer.
    public var grantable: [Int] { entries.indices.filter { entries[$0].kind == "item" && entries[$0].available } }
}

/// `critical-secret-use.pending`, or an entry of `critical-secret-use.list`'s `incoming` (no [payload] until
/// `critical-secret-use.get`), §10.13: one use of a critical item, consented with the credential password.
public struct CriticalUse: Equatable, Sendable {
    /// The field kinds that can hold an Ed25519 seed for a use (0.21.0 §10.13 Suitability).
    public static let suitableKinds: Set<String> = ["password", "text", "multiline"]

    public var requestID: String
    public var connectionID: String
    public var itemName: String
    public var fieldLabel: String
    public var operation: String
    /// Standard base64, as the vault sent it; "" until fetched.
    public var payload: String
    /// Standard base64 of SHA-256(payload), as the vault sent it.
    public var payloadSha256: String
    public var context: String?
    public var receivedAt: Date
    public var exp: Date?
    /// The field's kind (0.21.0), as the vault recorded it; nil from an older vault.
    public var kind: String?

    /// Whether the field can hold the seed a use needs; nil when the vault did not say. One that cannot is only denied.
    public var suitable: Bool? { kind.map { Self.suitableKinds.contains($0) } }

    /// The payload is here and SHA-256(payload) equals [payloadSha256] (§10.13): only then is it shown and the approval
    /// offered.
    public var payloadVerified: Bool {
        guard !payload.isEmpty, let sha = Self.sha256(payload), let want = try? Base64s.decodeStd(payloadSha256, 32) else { return false }
        return Bytes.constantTimeEquals(sha, want)
    }

    /// SHA-256 of a standard-base64 payload; nil when it is not base64.
    static func sha256(_ payloadB64: String) -> [UInt8]? {
        (try? Base64s.decodeStd(payloadB64)).map { Bytes.sha256($0) }
    }
}

/// `share.pending` (§10.12): items one of the member's share rules asks about. The rule's [tags] and the subject's other
/// [rules] (this one included, to name the rule that asks, 0.23.0) come from `share.rule.list`; empty when unknown. Mirrors
/// vettid-android `Approval.ShareDecision`.
public struct ShareDecision: Equatable, Sendable {
    public var ruleID: String
    public var subjectConnectionID: String?
    public var subjectAgentID: String?
    public var items: [ShareItem]
    public var reason: String?
    public var receivedAt: Date
    public var tags: [String] = []
    public var rules: [ShareRule] = []

    /// This rule, when the subject's rules are known.
    public var rule: ShareRule? { rules.first { $0.ruleID == ruleID } }
}

/// A desktop's or an agent's request (`approval.pending`, `device.session.pending`, §6.8). An access-session request is
/// approved for a length the member chooses; an agent's held approval only when the app shows it in full (AA5, AA8).
public struct DeviceRequest: Equatable, Sendable {
    /// The event type, `approval.pending` or `device.session.pending`.
    public var type: String
    public var id: String
    public var deviceName: String?
    public var role: String?
    public var requestType: String?
    public var receivedAt: Date
    public var exp: Date?
    /// The device that asked (`device_id`); a closing `sync.event` `device.session` names it (VAULT-MESSAGING 0.70.0 §10.4.2).
    public var deviceID: String?
    /// What an `approval.pending` asks (AA5, AA8), read strictly from the vault's own text; nil for a session request.
    public var held: HeldApproval?
    /// The approval an agent's `item.run` or `item.proxy` referred again `replaces` (§6.8 step 4), read from the envelope
    /// whatever ``held`` reads as: a deny-only one still replaces the approval it names.
    public var replaces: String?
    /// The length the device asked for (`device.session.pending` `seconds`, VAULT-MESSAGING §6.8): nil for another request, or
    /// one that did not say (or said something that is not a whole number of seconds from 1).
    public var seconds: Int?

    /// Every string compared as UTF-8 bytes, not as canonically equivalent text (``HeldApproval/==(_:_:)``).
    public static func == (a: DeviceRequest, b: DeviceRequest) -> Bool {
        a.type.sameBytes(b.type) && a.id.sameBytes(b.id) && a.deviceName.sameBytes(b.deviceName) && a.role.sameBytes(b.role)
            && a.requestType.sameBytes(b.requestType) && a.receivedAt == b.receivedAt && a.exp == b.exp
            && a.deviceID.sameBytes(b.deviceID) && a.held == b.held && a.replaces.sameBytes(b.replaces) && a.seconds == b.seconds
    }

    /// Whether [other] is this request as the member reads it: every member ``==`` compares, as bytes, except ``receivedAt``,
    /// which is this phone's stamp and changes when the vault delivers the same `approval.pending` again (VAULT-MESSAGING
    /// §6.8). The check of an approval against the request its screen showed.
    public func sameContent(as other: DeviceRequest) -> Bool {
        var o = other
        o.receivedAt = receivedAt
        return self == o
    }

    /// Whether [other] asks the same as this one, as the AA8 check of a `pending.list` entry against the event kept for the same
    /// `approval_id` needs it: what it asks, its role, type, name, device and `replaces`, as bytes. (The times are not compared:
    /// the list does not say when the event was received.)
    func asksSame(as other: DeviceRequest) -> Bool {
        held == other.held && role.sameBytes(other.role) && requestType.sameBytes(other.requestType)
            && deviceName.sameBytes(other.deviceName) && replaces.sameBytes(other.replaces) && deviceID.sameBytes(other.deviceID)
    }
}

/// The vault's answer to an approved held request (`approval.decide{approve: true}`, §6.8): [result] is `ok`, `referred` (§6.8
/// step 4: asked again), or the code the held request was answered with (`forbidden`, `not_found`, `program_not_allowed`, ...);
/// nil when the answer had none.
public struct DeviceDecision: Equatable, Sendable {
    public var result: String?
    /// An approved access-session request (`device.session.approve`): when the access the answer names ends; nil when it named none.
    public var expiresAt: Date?

    public init(result: String?, expiresAt: Date? = nil) {
        self.result = result
        self.expiresAt = expiresAt
    }
}

/// Something that waits for the member's decision (ANDROID-PLAN §4 Approvals). [key] is stable and unique across the
/// kinds (``FeedAsks`` maps it to the feed item); [connectionName] is resolved from the connection list where the request
/// names a connection. The connection requests are those of ``ConnectionRequestsRepository`` (IOS-PLAN §8 I2.3: they
/// move to Approvals, as in vettid-android). Mirrors vettid-android `Approval` (renamed: VettIDAltChan has an `Approval`, the release approval).
public enum PendingApproval: Equatable, Sendable {
    case connection(PendingConnection)
    case authentication(AuthenticationRequest)
    case grant(GrantRequest)
    case critical(CriticalUse)
    case share(ShareDecision)
    case device(DeviceRequest)

    /// Whether the approval of [key] is of a kind no vault list names (VAULT-MESSAGING §10.4): a member authentication or a
    /// desktop's or agent's request, which only events bring.
    public static func eventOnly(key: String) -> Bool { key.hasPrefix("auth:") || key.hasPrefix("device:") }

    public var key: String {
        switch self {
        case .connection(let r): r.key
        case .authentication(let a): "auth:\(a.requestID)"
        case .grant(let g): "grant:\(g.requestID)"
        case .critical(let c): "critical:\(c.requestID)"
        case .share(let s): "share:\(s.ruleID)"
        case .device(let d): "device:\(d.type):\(d.id)"
        }
    }

    public var receivedAt: Date {
        switch self {
        case .connection(let r): r.receivedAt
        case .authentication(let a): a.receivedAt
        case .grant(let g): g.receivedAt
        case .critical(let c): c.receivedAt
        case .share(let s): s.receivedAt
        case .device(let d): d.receivedAt
        }
    }

    public var exp: Date? {
        switch self {
        case .connection(let r): r.exp
        case .authentication(let a): a.exp
        case .grant(let g): g.exp
        case .critical(let c): c.exp
        case .share: nil
        case .device(let d): d.exp
        }
    }

    /// The connection the request comes from (a share decision's subject), when it names one.
    public var connectionID: String? {
        switch self {
        case .connection: nil
        case .authentication(let a): a.connectionID
        case .grant(let g): g.connectionID
        case .critical(let c): c.connectionID
        case .share(let s): s.subjectConnectionID
        case .device: nil
        }
    }

    /// Whether the member has something to decide: a connection request whose safety code is known and that this member
    /// has not approved yet; every other kind until it is decided.
    public var needsDecision: Bool {
        if case .connection(let r) = self { return r.needsDecision }
        return true
    }
}
