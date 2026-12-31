import Foundation

/// The device's persistent state (secret: it holds session keys). Stored only through a ``DeviceStateStore``, encrypted
/// at rest by the app (VettIDData). The device's own private keys are not in it: they come from the Secure Enclave and
/// the encrypted file store as ``DeviceSecrets``. Mutated only under the device's lock. Mirrors vettid-android
/// `DeviceState`.
final class DeviceState: Codable, @unchecked Sendable {
    var role: String
    var name: String
    var relayURL: String
    var vaultID: String?
    var deviceID: String?
    var vault: VaultRecord?
    /// Relay msg_ids seen (16 days, §8.2), with when (epoch ms).
    var seen: [String: Int64] = [:]
    /// Inner ids of the vault's messages seen (16 days, §8.2).
    var seenInner: [String: Int64] = [:]
    /// Expiry of the standing token last given to the vault (epoch ms).
    var issuedExpMs: Int64 = 0
    /// The alternate-channel state (``AltState`` JSON).
    var alt: String?
    var credential: CredentialCopy?
    /// The version of the blob in [credential] whose `credential.ack` (§3.5.3) the vault has not been seen to take. Optional:
    /// older states have none.
    var ackPending: Int64?
    var utks: [UtkRecord] = []
    var recovery: RecoveryRecord?
    var outbox: [OutboxEntry] = []
    /// (VAULT-MESSAGING 0.88.8 §8.6, "A device") The tokens to the vault whose quota refused a deposit (`quota: token`), the
    /// newest last, at most ``VaultDevice/maxSpentTokens``: no outbox entry is sent under one again, also once the entry it
    /// refused has gone. Optional: older states have none.
    var quotaSpentTokens: [String]?
    /// The vault has shown this app a signer on its own `device.list` entry (VAULT-MESSAGING 0.27.0 §11.7.1).
    var signerSeen = false
    /// (VAULT-MESSAGING 0.46.0 §11.14.9 step 1) This device's credential requests that may still reach the vault: inner
    /// id to `exp` (epoch ms), until answered or the vault's clock is past `exp` by more than a minute. Optional: a state
    /// written before it existed has none.
    var unsettled: [String: Int64]?
    /// The member's `user_guid` from a transfer's `device.paired` (0.17.0, §6.7.1), kept until the move is completed: a start
    /// after the app was killed between `device.paired` and the take-over still has it. Optional: older states have none.
    var transferUserGuid: String?
    /// (§6.7.1, 0.90.17) A transfer's `device.paired` came without `transfer: true` and a valid `user_guid`: malformed, and the
    /// transfer was dropped (``VaultDevice/dropTransferWithoutUserGuid()``). Kept until the wait has said so, or a new transfer
    /// starts. Optional: older states have none.
    var transferNoUserGuid: Bool?
    /// (IOS-PLAN 0.1.39 §4.9) The `ctx` of the recovered phone's first handshake that the vault answered (`hs.resp`), kept after the
    /// recovery record goes: the vault's binding is the attested key of the registration it names. Optional: older states have none.
    var recoveryPairedCtx: String?
    /// (RELAY-PROTOCOL §6.1) The mailbox's `visibility_timeout_seconds` as its last registration gave it: a transfer's
    /// settlement window falls back on it when the relay cannot be asked (VAULT-MESSAGING §11.14.10 rule 5). Optional:
    /// older states have none.
    var relayVisibilitySeconds: UInt64?
    /// (VAULT-MESSAGING 0.88.4 §11.14.10 rule 5, "A second scan of the same code") The comparison code of a transfer to
    /// this phone, once the vault's `hs.resp` checked out; saved with the handshake's epoch, so that a scan of the same code
    /// after a restart goes back to it. Not a secret: both phones show it. Gone with the handshake. Optional: older states
    /// have none.
    var transferSas: String?

    init(role: String, name: String, relayURL: String) {
        self.role = role
        self.name = name
        self.relayURL = relayURL
    }
}

/// What the device knows about its vault. Keys are standard base64.
struct VaultRecord: Codable, Sendable {
    var ik: String
    var kem: String
    var relayURL: String
    var mailbox: String
    var relayPk: String
    var token = ""
    var tokenExpMs: Int64 = 0
    /// The keyring's export (base64).
    var sessions = ""
    var suite = 0
    /// The vault's rekeys this device answered with `hs.resp` whose `hs.fin` has not arrived (§6.5): kept across a
    /// restart, so that the `hs.fin` still finds its handshake. Secret, like [sessions].
    var awaiting: [AwaitingRekey] = []
    /// (0.87.0, VAULT-MESSAGING §6.3.1 "Responder") The device's confirmed epoch with its vault (the id, base64): the
    /// newest in which the vault sent it anything but `hs.fin`. Nil: the current epoch. Optional, as a state written
    /// before release 29 has none.
    var confirmed: String?
    /// When the device last queued `hs.confirm` (ms): it queues one again 12 days later while its current epoch is not
    /// its confirmed one (0.88.1, "`hs.confirm` again").
    var confirmAtMs: Int64?
    /// The links of the vault's identity this device followed since pairing (`identity.rotate` or a rekey's `rotations`),
    /// oldest first, uncapped: links already followed are skipped when they come again, and no new link leads to a key in it
    /// that was left (VAULT-MESSAGING §3.4.1 "A device or agent and its vault's links"). Optional: a state written before has
    /// none.
    var followedLinks: [FollowedLink]?
    /// Valid links of the vault's keys seen and not followed, at most one per old key and 32 in all (rule C, VAULT-MESSAGING
    /// §3.4.1): a later link giving one of these keys another successor is a conflict once the key is the vault's.
    var seenLinks: [FollowedLink]?
    /// A second successor of one of the vault's keys (rule C, "Between a vault and its own device or agent"): two copies of
    /// the vault are rotating. The first successor stays, the other was refused. Kept for as long as the record is.
    var keyConflict: KeyConflict?
    /// The conflicts already shown to the member, durably (at most 32, the oldest dropped), by old key and second successor: after
    /// the warning ended (the vault's own new link followed after a replacement of its keys from this phone), the same second
    /// successor is still refused but does not raise it again; a different one does. (Chosen; not in the spec.)
    var shownConflicts: [KeyConflict]?
    /// When (ms, this phone's clock) a rekey of the vault was first refused for its identity or its links, with none
    /// established since: the clock of the day-long warning (§3.4.1). Cleared by an established rekey.
    var rekeyRefusedMs: Int64?
    /// The warning of new keys this phone cannot confirm was judged true (a `wait=0` collect, or a short batch, read the mailbox to
    /// its end after the day) and is shown from now on, also at the next opening. Cleared with ``rekeyRefusedMs``, and when an
    /// answer to a rekey starts to wait for its `hs.fin` (it may come: judged again after a day). (Chosen; not in the spec.)
    var keysProved: Bool?
    /// The conflict a replacement of the vault's keys was asked for, stored when the `credential.rotate` request itself goes out.
    /// Its `ok` ends nothing by itself: the mark stays, and the vault's own new link, followed after it (``replacingSeen``), ends
    /// only that conflict, also when the answer was lost. Put back to the earlier mark when the vault refuses the request or it never
    /// went out. (Chosen; not in the spec.)
    var replacing: KeyConflict?
    /// When (ms, the vault's time as this phone knows it, the keys' clock; this phone's less 5 minutes when it knows none) the
    /// `credential.rotate` request that set ``replacing`` went out: a link of the vault ends the conflict only from a message whose
    /// `ts` is later, allowing 60 s for the clocks.
    var replacingMs: Int64?
    /// The marked request got its `ok`: only then is a conflict that stays told as the unconfirmed keys, since a request that was
    /// lost may never have been carried out, and replacing the keys still helps then.
    var replacingOk: Bool?
    /// The links seen (as `old>new`) when that request went out: a link followed that is not among them, from a message no older
    /// than the request, is the vault's own replacement and ends the conflict. A link only seen, not followed, ends nothing.
    var replacingSeen: [String]?
    /// When (ms, the `ts` of the message) the vault's keys last moved: a late `hs.init` under a former key made before it
    /// starts no clock.
    var keysMovedMs: Int64?
}

/// Two valid successors of one key of the vault's: the key, the successor recorded first (it stays) and the other (refused),
/// standard base64.
struct KeyConflict: Codable, Sendable, Equatable {
    let old: String
    let first: String
    let second: String
}

/// One link of the vault's identity followed: its old and new `ik` and the KEM key it announced, standard base64.
struct FollowedLink: Codable, Sendable, Equatable {
    let old: String
    let new: String
    let kem: String
}

/// A responder awaiting `hs.fin` (its export, base64) and when it began; the inner id of the `hs.init` it answers and the
/// `hs.resp` it deposits (base64) while that may not have reached the relay, so that a redelivered `hs.init` gets the same
/// bytes again (VAULT-MESSAGING §6.3: one `hs.resp` per `hs.init`). Both absent in a record written before.
struct AwaitingRekey: Codable, Sendable {
    let createdMs: Int64
    let state: String
    var initId: String?
    var resp: String?
}

/// This app's copy of the Protean Credential (§3.5): the sealed blob, useless without the vault's CEK and the password.
struct CredentialCopy: Codable, Sendable {
    let blob: String
    let version: Int64
}

/// An issued one-time transaction key (§3.5.4).
struct UtkRecord: Codable, Sendable, Equatable {
    let id: String
    let ek: String
    let expiresAtMs: Int64
}

/// Set while this app recovers a vault (§11.11).
struct RecoveryRecord: Codable, Sendable {
    let recoveryID: String
    var requestID = ""
    var credentialBackup: Bool?
    /// (IOS-PLAN 0.1.38 §4.9) The `request_id` of every `vault.recovery.open` this identity built, kept before the request is
    /// posted: a phone that could not tell whether an open recovered the vault reads the slot of the earlier one once.
    /// Optional: a state written before it existed has none.
    var opens: [RecoveryOpenEntry]?
    /// (IOS-PLAN 0.1.38 §4.9) The registration this one replaced (an identity registered again for a new recovery): a register
    /// that did not reach the vault puts it back (``VaultDevice/restoreRecoveryRegistration()``).
    var replaced: ReplacedRecovery?
    /// (IOS-PLAN 0.1.39 §4.9) The `recovery_id`s this identity registered for before this one, oldest first (an identity registered
    /// again for each new recovery): after an `ok` to an unlock the vault's invitation may be one of theirs. Optional: a state
    /// written before it existed has none.
    var earlier: [String]?
    /// (IOS-PLAN 0.1.39 §4.9) The vault's bundle came with an unlock's `ok` (a lost ok), not with this registration's open: the
    /// handshake tries each `recovery_id` this identity registered for, newest first. Written in the save that keeps the bundle.
    var lostOk: Bool?
    /// The `ctx` of the last `hs.init` sent after the `ok`, saved with it.
    var pairing: String?
    /// (IOS-PLAN 0.1.40 §4.9, VAULT-MESSAGING 0.67.0 §11.14.6 "Pairing") The `invitation_recovery_id` of the last unlock's `ok`
    /// while recovering, nil when it had none (an older vault), saved with that result.
    var invitation: String?
    /// The `hs.init` with [invitation] as `ctx` was sent, or is about to be (saved before its deposit): it is not sent again until a
    /// new unlock names one.
    var invitationSent: Bool?

    /// The `recovery_id`s registered for before this one, oldest first. A state from a build before [earlier] names only the one
    /// this registration replaced (older ones were never recorded).
    var registeredBefore: [String] { earlier ?? replaced.map { [$0.recoveryID] } ?? [] }
}

/// The `recovery_id` and register `request_id` of a registration a later register replaced.
struct ReplacedRecovery: Codable, Sendable {
    let recoveryID: String
    var requestID = ""
}

/// What is known of one open this identity built (IOS-PLAN 0.1.38 §4.10): kept per open, never as the last answer. An entry is
/// written, unanswered, in the same save that stores its `request_id`, before the open is posted.
public struct RecoveryOpenEntry: Codable, Sendable, Equatable {
    public enum State: Codable, Sendable, Equatable {
        /// Posted (or about to be) with no answer that proves no step 1 was stored.
        case unanswered
        /// Proven not to have stored step 1: a definite non-acceptance, or an answer that proves it (the code).
        case refused(String)
        /// The vault answered `ok`.
        case ok
    }

    public let id: String
    public var state: State
}

/// A deposit not yet answered 201 by the relay (§8.3: the entry goes once the relay accepted it).
struct OutboxEntry: Codable, Sendable, Equatable {
    let id: String
    let type: String
    let relayURL: String
    let mailbox: String
    /// The token it is deposited under: re-addressed to the vault's held token once the one it had is spent (§8.6).
    var token: String
    let envelope: String
    var attempts = 0
    /// (VAULT-MESSAGING 0.88.8 §8.6 `quota_exceeded`, "A device"; RELAY-PROTOCOL §7.1) The token whose quota refused this
    /// entry (`quota: token`): it is never sent under it again, and waits for another standing token for the vault.
    var quotaToken: String?
    /// A handshake's fin: the time (epoch ms) after which it is dropped, not sent again (nil for any other entry).
    var dropAfterMs: Int64?
    /// A handshake's fin: the ids (``Epoch/ctx``) of the epoch it was sealed under and of the epochs a rekey moved that
    /// handshake to, so that the `device.paired` that opened under any of them removes it and no other handshake's does (nil
    /// for any other entry).
    var epochIDs: [String]?
    /// The vault request this entry answers (an answer to the vault's `relay.token.refresh`), nil for the device's own.
    var re: String?
}

/// Where the device state is kept. [save] must be durable before it returns (ack after persist, §8.3).
public protocol DeviceStateStore: Sendable {
    func load() throws -> [UInt8]?
    func save(_ state: [UInt8]) throws
    func clear() throws
}

/// In memory only (tests).
public final class InMemoryDeviceStateStore: DeviceStateStore, @unchecked Sendable {
    private let lock = NSLock()
    private var b: [UInt8]?

    public init() {}

    public func load() -> [UInt8]? { lock.withLock { b } }
    public func save(_ state: [UInt8]) { lock.withLock { b = state } }
    public func clear() { lock.withLock { b = nil } }
}
