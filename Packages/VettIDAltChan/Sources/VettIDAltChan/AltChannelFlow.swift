import Foundation
import VettIDAttestation
import VettIDCrypto

/// A canary manifest installed out of band (VAULT-RELEASES §10.1 step 9).
public protocol CanaryManifestSource: Sendable {
    /// The installed served document's exact bytes, or nil when none is installed.
    func served() -> [UInt8]?
    /// The canary document [served] is no longer needed (the published manifest reached its serial) or no longer
    /// verifies: forget it, unless another document replaced it meanwhile.
    func retire(_ served: [UInt8])
}

/// The device side of the alternate channel, implemented by the vault client (VettIDVault): it owns the keys and the
/// ``AltState`` and records what each request needs to open its result. Mirrors vettid-android `AltParty`.
public protocol AltParty: Sendable {
    /// The highest manifest serial this device has seen for its vault.
    func manifestSerialSeen() -> UInt64
    func vaultIDForUnlock() -> String?
    /// [vaultID]: the vault this request enrolls (the redeem's); kept with the request's nonce.
    func prepareEnroll( // swiftlint:disable:this function_parameter_count
        userGuid: String, pin: String, enclave: VerifiedEnclave, manifest: ReleaseManifest, attester: Attester, unlockSecret: [UInt8]?,
        vaultID: String
    ) async throws -> SealedRequest
    func openEnrollResult(_ raw: [UInt8], requestID: String) async throws -> EnrollResult
    func prepareUnlock( // swiftlint:disable:this function_parameter_count
        userGuid: String, pin: String, enclave: VerifiedEnclave, manifest: ReleaseManifest, attester: Attester, options: UnlockOptions
    ) async throws -> BuiltUnlock
    func openUnlockResult(_ raw: [UInt8]) async throws -> UnlockResult
    /// [built] was not posted (VAULT-MESSAGING §11.14.9 step 2: its PIN may no longer be the one the vault expects): what
    /// ``prepareUnlock(userGuid:pin:enclave:manifest:attester:options:)`` recorded for it goes, as if it had never been
    /// built (the pending unlock, the standing token recorded as issued). Nothing of it reached the vault.
    func abandonPreparedUnlock(_ built: BuiltUnlock) async
}

public extension AltParty {
    func abandonPreparedUnlock(_ built: BuiltUnlock) async {}
}

/// The opened vault.enroll.result, the vault id the API assigned and where it ran.
public struct EnrollOutcome: Equatable, Sendable {
    public let vaultID: String
    public let ok: Bool
    public let code: String?
    public let instanceID: String
    /// (0.43.0) The time scale of the instance the request was sealed to (§11.10.9).
    public var timeScale: UInt64 = TimeScale.real
}

/// The opened vault.unlock.result and where it ran.
public struct UnlockOutcome: Sendable {
    public let result: UnlockResult
    public let instanceID: String
    public let releaseChanged: Bool
    /// (0.43.0) The time scale of the instance the request was sealed to (§11.10.9).
    public var timeScale: UInt64 = TimeScale.real

    public var ok: Bool { result.ok }
}

/// The alternate channel gave up: no answer, or the routed enclave's descriptor names another instance.
public struct AltChannelFailure: Error, Equatable, Sendable, CustomStringConvertible {
    public let message: String

    public var description: String { "alternate channel: \(message)" }
}

/// Verifies a routed enclave (descriptor, attestation, manifest, enroll, now) and records each check (ANDROID-PLAN 0.1.124):
/// VettIDAttestation's `EnclaveVerifier.verify` with the pinned Nitro roots by default.
public typealias EnclaveCheck = @Sendable ([UInt8], [UInt8], ReleaseManifest, Bool, Date) -> EnclaveVerification

/// The alternate-channel flows (§11.3, §11.4, §11.9), as vettid-vault's reference client runs them: verify the served
/// manifest (signature and serial floor) and the routed enclave (Nitro chain, user_data over the descriptor, PCRs listed
/// in the manifest, `active` to enroll), seal, post, poll the slot and open the result. Re-seals with a fresh descriptor
/// after `instance_moved`, an `expired` slot or `etk_unknown` (at most 4 attempts), and refetches the manifest once after
/// a `manifest` result. Mirrors vettid-android `AltChannelFlow`.
public struct AltChannelFlow: Sendable {
    public static let maxAttempts = 4
    public static let codeManifest = "manifest"
    /// The vault refused the device attestation or assertion (§11.7).
    public static let codeAttestation = "attestation"
    /// How many other unconfirmed App Attest keys one unlock tries after `attestation` (IOS-PLAN §6.2; chosen; not in
    /// the spec: the App Attest key's bound on pending keys).
    public static let maxKeySwitches = 8

    /// The sealed answer to [req]: `ok` confirms the key it attested (best effort: the vault already acted, and
    /// `vault.enrolled` or the unlock's fallback confirms it later), anything else discards it.
    static func settle(_ attester: Attester, _ req: SealedRequest, ok: Bool) throws {
        guard let k = req.attestedKeyID else { return }
        if ok { try? attester.confirm(keyID: k) } else { try attester.discard(keyID: k) }
    }

    private let api: MemberApiClient
    private let manifests: ManifestVerifier
    private let now: @Sendable () -> Date
    private let canary: CanaryManifestSource?
    private let verifyEnclave: EnclaveCheck
    private let timeScales: TimeScalePolicy
    private let records: EnclaveRecords?

    /// [records] (ANDROID-PLAN 0.1.124) hears the record of each verification of the enclave the vault runs on (the one a
    /// request is sealed to), and of a manifest refused before any enclave was checked. A verification that could not be
    /// made (nothing fetched) makes none.
    public init(
        api: MemberApiClient,
        trust: AltTrust,
        now: @escaping @Sendable () -> Date = { Date() },
        canary: CanaryManifestSource? = nil,
        verifyEnclave: EnclaveCheck? = nil,
        records: EnclaveRecords? = nil
    ) {
        self.api = api
        manifests = ManifestVerifier(pinned: trust.manifestKeys, releaseLog: trust.releaseLog)
        self.now = now
        self.canary = canary
        timeScales = trust.timeScales
        self.records = records
        let verifier = EnclaveVerifier(nitro: NitroVerifier(roots: trust.nitroRoots))
        self.verifyEnclave = verifyEnclave ?? { d, a, m, e, t in
            verifier.verify(descriptor: d, attestation: a, manifest: m, enroll: e, now: t)
        }
    }

    /// Fetches and verifies the served manifest; refuses one older than [seen]. With a canary manifest installed the one
    /// with the higher serial is used (``CanaryManifests/choose(published:canary:)``): the canary document while it is
    /// newer than the published one, also while nothing is published yet (404); once the published manifest reaches its
    /// serial and passed every check (the release log check included), the canary document is retired. Only a 404 falls
    /// back to the canary (§11.10.1). [record]: the flows that verify the vault's enclave record a list refused (line 1
    /// failed, no enclave checked; ANDROID-PLAN 0.1.124), not the update check.
    ///
    /// Then the release log check of a build that pins it (VAULT-MESSAGING §11.10.1), of the published manifest and of the
    /// canary one: a canary without a valid entry is retired and not used, and a published manifest without one is
    /// refused (line 2 failed), whatever canary is installed. A refusal is handled as a manifest whose signature fails:
    /// fetched once more, which must pass (a 404 there throws the first refusal: no canary), then thrown
    /// (``ReleaseLogFailure``), and nothing is sent.
    /// A canary that was the only candidate (nothing published) and failed the log check throws its ``ReleaseLogFailure``.
    public func manifest(seen: UInt64, record: Bool = false) async throws -> ReleaseManifest {
        do {
            return try await fetchManifest(seen: seen, record: record)
        } catch let first as ReleaseLogFailure {
            do {
                return try await fetchManifest(seen: seen, record: record, afterLogRefusal: true)
            } catch let e as MemberApiError where e.code == MemberApiError.manifestUnavailable && (e.status == 404 || e.status == 0) {
                throw first
            }
        }
    }

    private func fetchManifest(seen: UInt64, record: Bool, afterLogRefusal: Bool = false) async throws -> ReleaseManifest {
        let sink = record ? records : nil
        let canaryDoc = canary?.served()
        var canaryLogFailure: ReleaseLogFailure?
        let c = canaryDoc.flatMap { canaryManifest($0, logFailure: &canaryLogFailure) }
        var published: ReleaseManifest?
        var publishedDoc: [UInt8] = []
        do {
            let served = try await api.manifest()
            do {
                published = try manifests.verify(served)
                publishedDoc = served
            } catch {
                sink?.record(.manifestFailed(at: now()))
                throw error
            }
        } catch let e as MemberApiError {
            if afterLogRefusal { throw e } // The fetch once more after a log refusal: a 404 is no pass, and no canary.
            // Nothing published: a canary refused by the log check says so, rather than that there is no manifest.
            if c == nil, let canaryLogFailure, e.code == MemberApiError.manifestUnavailable, e.status == 404 { throw canaryLogFailure }
            guard c != nil, e.code == MemberApiError.manifestUnavailable, e.status == 404 else { throw e }
        }
        guard let m = CanaryManifests.choose(published: published, canary: c) else {
            throw MemberApiError(status: 0, code: MemberApiError.manifestUnavailable)
        }
        guard m.serial >= seen else {
            sink?.record(.manifestFailed(at: now()))
            throw AltRefused.manifestOlder
        }
        // Line 2, the release log check, of the published manifest, which a canary never masks.
        if let p = published {
            do {
                published = try manifests.logged(p, served: publishedDoc)
            } catch {
                sink?.record(.logFailed(error, manifest: p, at: now()))
                throw error
            }
        }
        // The canary is retired only by a published manifest that reached its serial and passed every check, line 2
        // included: one refused by the log check leaves it installed.
        if let canaryDoc, let c, let published, published.serial >= c.serial { canary?.retire(canaryDoc) }
        return CanaryManifests.choose(published: published, canary: c) ?? m
    }

    /// The installed canary manifest, verified again with its release log entry; one that no longer verifies, or no longer
    /// has a valid entry, is retired and ignored. A release log refusal is kept in [logFailure].
    private func canaryManifest(_ served: [UInt8], logFailure: inout ReleaseLogFailure?) -> ReleaseManifest? {
        do {
            return try manifests.logged(try manifests.verify(served), served: served)
        } catch let e as ReleaseLogFailure {
            logFailure = e
            canary?.retire(served)
            return nil
        } catch {
            canary?.retire(served)
            return nil
        }
    }

    /// The routed enclave (for [release], a PCR0, or the vault's route), verified, with its verification: a failure, or a
    /// refusal after every check passed, is recorded at once; a pass by the caller (``used(_:)``) once the request is to
    /// go to it.
    private func enclave(
        release: String?, manifest m: ReleaseManifest, enroll: Bool, onStarting: (@Sendable (Int) -> Void)? = nil
    ) async throws -> (EnclaveInfo, EnclaveVerification) {
        // A build that checks the release log uses only a manifest that passed it (line 2, with its entry): never one
        // that reached here by a path that skipped the check.
        try Self.requireLogged(m, checksReleaseLog: manifests.checksReleaseLog)
        let info = try await api.enclaveWait(release: release, onStarting: onStarting)
        let v = verifyEnclave(info.descriptor, info.attestation, m, enroll, now())
        let e: VerifiedEnclave
        do {
            e = try v.enclave()
        } catch {
            records?.record(v.record)
            throw error
        }
        // Refused after every check passed: recorded so, so that an earlier pass is not left on the screen.
        guard e.descriptor.instanceID == info.instanceID else {
            refused(v, .otherInstance)
            throw AltChannelFailure(message: "descriptor names another instance")
        }
        // §11.10.9 (0.43.0): a time scale this build does not accept is a malformed descriptor; nothing is sent.
        if !timeScales.accepts(e.descriptor.timeScale) {
            refused(v, .timeScale)
            try timeScales.check(e.descriptor.timeScale)
        }
        return (info, v)
    }

    /// In a build that checks the release log, [m] must carry the entry its check verified (``ReleaseManifest/loggedEntry``);
    /// one without it is refused as having no `tlog` (VAULT-MESSAGING §11.10.1), whatever path it came by.
    static func requireLogged(_ m: ReleaseManifest, checksReleaseLog: Bool) throws(ReleaseLogFailure) {
        if checksReleaseLog, m.loggedEntry == nil { throw .tlogMissing }
    }

    /// Records the verification of the instance a request goes to.
    private func used(_ v: EnclaveVerification) { records?.record(v.record) }

    /// That verification refused after its checks: every line passed (ANDROID-PLAN 0.1.124 "Every check passed, but…").
    private func refused(_ v: EnclaveVerification, _ why: EnclaveRefusal) {
        var r = v.record
        r.refusal = why
        records?.record(r)
    }

    private static func retryable(_ e: Error?, _ s: Slot?) -> Bool {
        if let e = e as? MemberApiError { return e.code == MemberApiError.instanceMoved }
        guard let s else { return false }
        return s.status == Slot.expired || s.code == Slot.etkUnknown
    }

    /// A posted request that certainly never reached the enclave's processing (`instance_moved`, `etk_unknown`).
    private static func unprocessed(_ e: Error?, _ s: Slot?) -> Bool {
        if let e = e as? MemberApiError { return e.code == MemberApiError.instanceMoved }
        return s?.code == Slot.etkUnknown
    }

    /// Posts [request] with [post] and polls its slot; a member API error is returned, not thrown, for the retry rules.
    private func postAndPoll(_ post: () async throws -> Void, _ requestID: String) async throws -> (Error?, Slot?) {
        do {
            try await post()
        } catch let e as MemberApiError {
            return (e, nil)
        }
        do {
            return (nil, try await api.poll(requestID, deadline: MemberApiClient.slotDeadline))
        } catch var e as MemberApiError {
            e.queued = true
            return (e, nil)
        }
    }

    private static func answered(_ s: Slot?, _ what: String) throws -> [UInt8] {
        guard let s, s.status == Slot.done, let env = s.envelope else {
            throw AltChannelFailure(message: "\(what) not answered (\(s?.status ?? "") \(s?.code ?? ""))")
        }
        return env
    }

    /// Enrolls this app (§11.3) into [vaultID], the vault the setup code's redeem named (§11.12.1). Success also arrives
    /// as vault.enrolled over the relay. (0.34.0, release R) [unlockSecretFor] is given the verified instance's
    /// capabilities (§11.10.9) before each request is built: it returns the phone's unlock secret for release R's shape,
    /// nil for the earlier one, or throws, and then nothing is sent. [onPosting] runs right before each request is
    /// posted (a failure after it may have reached the vault); its throw sends nothing. [onUnprocessed] runs for a
    /// posted request that certainly never reached the enclave's processing: the API refused it (`instance_moved`) or
    /// the enclave could not decrypt it (`etk_unknown`). An `expired` slot is not one: the parent also writes it when the
    /// enclave did not answer (§11.5).
    public func enroll(
        party: AltParty, vaultID: String, userGuid: String, pin: String, attester: Attester,
        unlockSecretFor: @Sendable ([String]) async throws -> [UInt8]? = { _ in nil },
        onPosting: @Sendable () async throws -> Void = {},
        onUnprocessed: @Sendable () async -> Void = {}
    ) async throws -> EnrollOutcome {
        var m = try await manifest(seen: party.manifestSerialSeen(), record: true)
        var refetched = false
        var attempt = 1
        while true {
            let (info, v) = try await enclave(release: nil, manifest: m, enroll: true)
            let e = try v.enclave()
            used(v)
            var secret = try await unlockSecretFor(e.descriptor.capabilities)
            let req: SealedRequest
            do {
                defer { if secret != nil { Bytes.wipe(&secret!) } }
                req = try await party.prepareEnroll(
                    userGuid: userGuid, pin: pin, enclave: e, manifest: m, attester: attester, unlockSecret: secret,
                    vaultID: vaultID
                )
            }
            // From here the request may reach the vault: the caller records that before it is posted.
            try await onPosting()
            var vid = ""
            let (err, slot) = try await postAndPoll(
                { vid = try await api.enroll(vaultID: vaultID, instanceID: info.instanceID, req) }, req.requestID
            )
            if Self.unprocessed(err, slot) {
                await onUnprocessed()
                // It never reached the vault's processing: its key was never bound (IOS-PLAN §6.2).
                if let k = req.attestedKeyID { try attester.discard(keyID: k) }
            }
            if Self.retryable(err, slot), attempt < Self.maxAttempts {
                attempt += 1
                continue
            }
            if let err { throw err }
            let r = try await party.openEnrollResult(try Self.answered(slot, "enrollment"), requestID: req.requestID)
            // The vault's sealed answer to this request says whether it bound the key this request attested (IOS-PLAN
            // §6.2): `ok` binds it, any other sealed answer does not.
            try Self.settle(attester, req, ok: r.ok)
            if !r.ok, r.code == Self.codeManifest, !refetched {
                refetched = true
                m = try await manifest(seen: party.manifestSerialSeen(), record: true)
                continue
            }
            return EnrollOutcome(vaultID: vid, ok: r.ok, code: r.code, instanceID: info.instanceID, timeScale: e.descriptor.timeScale)
        }
    }

    /// Unlocks the vault (§11.4); [release] (a PCR0) only to abandon an unconfirmed move. [onStarting] hears each
    /// `503 release_starting` while the routed release starts (§11.10.5). [beforePost] runs before each request is built
    /// and again right before it is posted; a throw sends nothing more, and the request built is abandoned
    /// (``AltParty/abandonPreparedUnlock(_:)``).
    public func unlock(
        party: AltParty, userGuid: String, pin: String, attester: Attester, options: UnlockOptions = UnlockOptions(),
        release: String? = nil, onStarting: (@Sendable (Int) -> Void)? = nil,
        unlockSecretFor: (@Sendable ([String]) async throws -> [UInt8]?)? = nil,
        beforePost: (@Sendable () async throws -> Void)? = nil
    ) async throws -> UnlockOutcome {
        guard let vaultID = party.vaultIDForUnlock() else { throw AltRefused.notPaired }
        var m = try await manifest(seen: party.manifestSerialSeen(), record: true)
        var refetched = false
        var attempt = 1
        var switched = 0
        while true {
            // Before anything is built (each pass): building attests, mints the standing token and records the unlock.
            try await beforePost?()
            let (info, v) = try await enclave(release: release, manifest: m, enroll: false, onStarting: onStarting)
            let e = try v.enclave()
            // With a callback, its answer decides (nil: the earlier shape, no secret); without, the caller's. A throw here records
            // nothing (the rule in ``recordedBuild(_:_:)``).
            var secret: [UInt8]?
            if let f = unlockSecretFor { secret = try await f(e.descriptor.capabilities) } else { secret = options.unlockSecret }
            let built: BuiltUnlock
            do {
                var opts = options
                opts.unlockSecret = secret
                defer {
                    opts.unlockSecret = nil // drop the second reference first, so the wipe reaches the buffer itself
                    if secret != nil { Bytes.wipe(&secret!) }
                }
                built = try await recordedBuild(v) {
                    try await party.prepareUnlock(userGuid: userGuid, pin: pin, enclave: e, manifest: m, attester: attester, options: opts)
                }
            }
            try await Self.beforePost(beforePost, abandoning: built, party)
            let (err, slot) = try await postAndPoll(
                { try await api.unlock(vaultID: vaultID, instanceID: info.instanceID, built.request) }, built.request.requestID
            )
            if Self.retryable(err, slot), attempt < Self.maxAttempts {
                attempt += 1
                continue
            }
            if let err { throw err }
            let r = try await party.openUnlockResult(try Self.answered(slot, "unlock"))
            // IOS-PLAN §6.2: an accepted assertion proves the key in use is the bound one; a refused one, while no key is
            // confirmed, tries the next unconfirmed key (bounded; chosen; not in the spec).
            // Best effort: the vault already opened, which a failed write must not turn into a failed unlock.
            // (IOS-PLAN 0.1.38 §4.9: for an identity registered again, an earlier key that opens does not replace the newest.)
            if r.ok { try? attester.confirmUnlocked() }
            // A sealed `attestation` is decided before the PIN is checked (vettid-vault `vault/unlock.go`): a retry with
            // another key never costs a PIN attempt.
            if !r.ok, r.code == Self.codeAttestation, switched < Self.maxKeySwitches, try attester.nextCandidate() {
                switched += 1
                continue
            }
            if !r.ok, r.code == Self.codeManifest, !refetched {
                refetched = true
                m = try await manifest(seen: party.manifestSerialSeen(), record: true)
                continue
            }
            return UnlockOutcome(
                result: r, instanceID: info.instanceID, releaseChanged: built.releaseChanged, timeScale: e.descriptor.timeScale
            )
        }
    }

    /// [build] of an unlock to the instance [v] verified, and that verification recorded (ANDROID-PLAN 0.1.124): a pass once
    /// the request is built; a release older than one this phone has unlocked into, refused after every check; a list older
    /// than one this phone has used (checked again as the request is built), line 1 failed. A route that still names the
    /// release an unconfirmed move left (``AltRefused/notYetRouted``) is not recorded: nothing is sealed to it, and the
    /// screen keeps the last record. So is any other failure (the build's own, before or after its route checks, or the
    /// secret's before it): the route may not have been classified, and it may be an older release or the one a move left,
    /// which are not passes (accepted; vettid-android records the pass before the secret).
    private func recordedBuild(_ v: EnclaveVerification, _ build: () async throws -> BuiltUnlock) async throws -> BuiltUnlock {
        do {
            let b = try await build()
            used(v)
            return b
        } catch AltRefused.rollbackRelease {
            refused(v, .olderRelease)
            throw AltRefused.rollbackRelease
        } catch AltRefused.manifestOlder {
            records?.record(.manifestFailed(at: now()))
            throw AltRefused.manifestOlder
        }
    }

    /// [check] right before [built] is posted: held back, nothing of what the build recorded stays behind.
    private static func beforePost(
        _ check: (@Sendable () async throws -> Void)?, abandoning built: BuiltUnlock, _ party: AltParty
    ) async throws {
        do {
            try await check?()
        } catch {
            await party.abandonPreparedUnlock(built)
            throw error
        }
    }

    /// What the app must know before it asks for the PIN (§11.2 step 4, §11.10.6): the verified manifest and the release
    /// the vault is routed to, compared with the release this device last unlocked into ([state]). [onStarting] hears each
    /// `release_starting` while the routed release starts (§11.10.5).
    public func preflight(
        _ state: AltState, release: String? = nil, onStarting: (@Sendable (Int) -> Void)? = nil
    ) async throws -> UnlockPreflight {
        let m = try await manifest(seen: state.manifestSerial, record: true)
        let (_, v) = try await enclave(release: release, manifest: m, enroll: false, onStarting: onStarting)
        let e = try v.enclave()
        var p = UnlockPreflight.of(state, routed: e.release, manifest: m)
        // An older release than this phone has unlocked into gets no PIN (§11.10.6); the way back of an unconfirmed move
        // ([release]) may be older, and a route that still names the release the move left is not recorded (as for the
        // unlock: nothing is sealed to it).
        if release != nil || !p.rollback {
            used(v)
        } else if !Self.namesMovedFrom(state, e.release) {
            refused(v, .olderRelease)
        }
        p.capabilities = e.descriptor.capabilities
        p.timeScale = e.descriptor.timeScale
        return p
    }

    /// [routed] is exactly the release an unconfirmed move left (number and PCR0, IOS-PLAN §4.3 point 6).
    static func namesMovedFrom(_ state: AltState, _ routed: Release) -> Bool {
        guard let m = state.moveUnconfirmed else { return false }
        return routed.pcr0 == m.from.pcr0 && routed.number == m.from.number
    }

    /// Asks the leaseholder to lock the vault and waits for the slot: until it is no longer queued, or for [atMost]. An
    /// answered slot from a release before L says that the request was handled, **not** that the vault locked; from release
    /// L a `done` carries a code (``Slot/codeLocked``, ``Slot/codeNotRunning``, ``Slot/codeStale``), the host's word.
    /// [unlockID]: a bound lock (MEMBER-API 2.10.1).
    public func lock(vaultID: String, atMost: TimeInterval? = nil, unlockID: String? = nil) async throws -> Slot {
        let rid = Ulid.new(now())
        try await api.lock(vaultID: vaultID, requestID: rid, unlockID: unlockID)
        return try await api.poll(rid, atMost: atMost)
    }

    /// Registers this app for a recovery (§11.11.3) with the portal's code. [build] seals the request to the verified
    /// enclave; [open] opens vault.recovery.result.
    /// [attester] hears whether the vault bound the key the request attested (IOS-PLAN §6.2), as for an enrollment.
    /// The instance's time scale (refused above when this build does not accept it) reaches [build] with the verified
    /// enclave (`descriptor.timeScale`): the recovery on a new phone (I3) stores it with the vault it brings. [onSent] runs
    /// each time the member API has taken a request (its `202`).
    public func recoveryRegister(
        vaultID: String,
        attester: Attester? = nil,
        build: @Sendable (VerifiedEnclave) async throws -> SealedRequest,
        open: @Sendable ([UInt8], String) async throws -> RecoveryResult,
        onSent: @Sendable () async -> Void = {}
    ) async throws -> RecoveryResult {
        let m = try await manifest(seen: 0, record: true)
        var attempt = 1
        while true {
            let (info, v) = try await enclave(release: nil, manifest: m, enroll: false)
            let e = try v.enclave()
            used(v)
            let req = try await build(e)
            let taken = TakenMark()
            // A transport error (no answer to the POST: the member API may have taken it) is thrown with the key kept (chosen; not in
            // the spec: for the registration such a POST got no `202`, IOS-PLAN 0.1.38 §4.9; the open falls back to another key).
            let (err, slot) = try await postAndPoll(
                {
                    try await api.recoveryRegister(vaultID: vaultID, instanceID: info.instanceID, req)
                    taken.set()
                    await onSent()
                }, req.requestID
            )
            // A POST the member API answered without taking it (no `202`) never reached the enclave: its key was never bound
            // (IOS-PLAN §6.2).
            if !taken.value || Self.unprocessed(err, slot), let attester, let k = req.attestedKeyID { try attester.discard(keyID: k) }
            if Self.retryable(err, slot), attempt < Self.maxAttempts {
                attempt += 1
                continue
            }
            if let err { throw err }
            let r = try await open(try Self.answered(slot, "recovery"), req.requestID)
            if let attester { try Self.settle(attester, req, ok: r.ok) }
            return r
        }
    }

    /// Opens a registered recovery (§11.14.6, release R), routed like an unlock. Never retried here: every open may use
    /// an attempt, so the member sends again. [onSent] runs each time the member API has taken a request. The one exception:
    /// a readable `attestation` (the vault checks the assertion against the registration's attestation before anything is
    /// counted) tries the next key [attester] holds, as an unlock does, bounded by ``maxKeySwitches`` (IOS-PLAN 0.1.38 §4.9:
    /// a register sent again attests a key of its own, and the vault's binding may be an earlier copy's); `ok` confirms the
    /// key in use.
    public func recoveryOpen(
        vaultID: String,
        attester: Attester? = nil,
        build: @Sendable (VerifiedEnclave, ReleaseManifest) async throws -> SealedRequest,
        open: @Sendable ([UInt8], String) async throws -> RecoveryOpen.Result,
        onSent: @Sendable () async -> Void = {}
    ) async throws -> RecoveryOpen.Result {
        let m = try await manifest(seen: 0, record: true)
        var switched = 0
        while true {
            let (info, v) = try await enclave(release: nil, manifest: m, enroll: false)
            let e = try v.enclave()
            used(v)
            let req = try await build(e, m)
            try await api.recoveryOpen(vaultID: vaultID, instanceID: info.instanceID, req)
            await onSent()
            let s = try await api.poll(req.requestID, deadline: MemberApiClient.slotDeadline)
            let r = try await open(try Self.answered(s, "recovery open"), req.requestID)
            if r.ok { try? attester?.confirmInUse() }
            if !r.ok, r.code == Self.codeAttestation, let attester, switched < Self.maxKeySwitches, try attester.nextCandidate() {
                switched += 1
                continue
            }
            return r
        }
    }
}

/// Whether the member API took a request (its `202`).
final class TakenMark: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func set() { lock.withLock { done = true } }
    var value: Bool { lock.withLock { done } }
}

/// The release check before an unlock (§11.10.6). [routed] is the manifest entry of the attested instance the vault is
/// routed to.
public struct UnlockPreflight: Equatable, Sendable {
    public let routed: Release
    public let lastNumber: UInt64
    public let manifestSerial: UInt64
    /// The newest `active` release when it is newer than the routed one: the member may approve the move (§11.10.3).
    public let offer: Release?
    /// The manifest's releases between the routed one and [offer] (What's new lists their summaries).
    public let between: [Release]
    /// The routed instance's capabilities (§11.10.9), from its verified descriptor; empty when not known.
    public var capabilities: [String] = []
    /// (0.43.0) The routed instance's time scale (§11.10.9), from its verified descriptor; 1 when not known.
    public var timeScale: UInt64 = TimeScale.real

    /// Older than the release this device last unlocked into: the app MUST NOT send the PIN.
    public var rollback: Bool { lastNumber != 0 && routed.number < lastNumber }
    /// Newer than the last one (another device moved the vault): the app tells the member before sending the PIN.
    public var softwareUpdated: Bool { lastNumber != 0 && routed.number > lastNumber }

    public static func of(_ state: AltState, routed: Release, manifest m: ReleaseManifest) -> UnlockPreflight {
        let offer = m.newest().flatMap { $0.number > routed.number ? $0 : nil }
        let between = offer.map { o in m.releases.filter { $0.number > routed.number && $0.number < o.number } } ?? []
        return UnlockPreflight(routed: routed, lastNumber: state.releaseNumber, manifestSerial: m.serial, offer: offer, between: between)
    }
}
