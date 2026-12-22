import Foundation
import Testing
@testable import VettIDVault
import VettIDCrypto

// Fixtures (JSON bodies of the fake vault) stay on one line each.
// swiftlint:disable line_length

/// The push registration's ops (VAULT-MESSAGING §14.1) on the wire against the fake vault, the reading of the state they
/// answer, and the mapping of the vault's errors. Mirrors vettid-android `PushWire`'s tests.
@Suite struct PushOpsTests {
    let ops = CredentialOpsTests()
    static let token = String(repeating: "ab", count: 32)
    static let state = #"{"push":{"platform":"apns","environment":"sandbox","app_id":"com.vettid.app.staging","state":"active","registered_at":"2026-12-22T10:00:00Z","last_wake_at":"2026-12-22T11:00:00Z","last_result":"sent"}}"#

    func body(_ req: Inner) -> String { String(bytes: req.body, encoding: .utf8) ?? "" }

    func error(_ code: String, _ detail: String = "", _ body: String? = nil) -> VaultOpError {
        VaultOpError(type: "push.register", code: code, detail: detail, body: body.map { Array($0.utf8) })
    }

    @Test func registeringSendsTheFourMembersAndReadsTheState() async throws {
        let (d, v) = try await ops.base.pairedDevice()
        let api = VaultApi(device: d)
        let call = Task { await api.pushRegister(token: Self.token, appID: "com.vettid.app.staging", environment: "sandbox") }
        let req = try await ops.answer(v, d, "push.register", Self.state)
        #expect(body(req) == #"{"platform":"apns","token":"\#(Self.token)","app_id":"com.vettid.app.staging","environment":"sandbox"}"#)
        let expected = PushState(
            platform: "apns", environment: "sandbox", appId: "com.vettid.app.staging", state: .active,
            registeredAt: "2026-12-22T10:00:00Z", lastWakeAt: "2026-12-22T11:00:00Z", lastResult: "sent"
        )
        #expect(await call.value == .registered(expected))
    }

    @Test func aPendingAnswerIsPendingAndAnUnreadableOneHasNoAnswer() async throws {
        let (d, v) = try await ops.base.pairedDevice()
        let api = VaultApi(device: d)
        let pending = Task { await api.pushRegister(token: Self.token, appID: "a.b", environment: "production") }
        _ = try await ops.answer(v, d, "push.register", #"{"push":{"platform":"apns","environment":"production","app_id":"a.b","state":"pending","registered_at":"2026-12-22T10:00:00Z"}}"#)
        guard case .registered(let s) = await pending.value else { Issue.record("not registered"); return }
        #expect(s.pending && !s.active && s.lastWakeAt == nil && s.lastResult == nil)
        // No `push` member, an unknown state, and no `registered_at` are not states.
        for bad in ["{}", #"{"push":{"platform":"apns","app_id":"a.b","state":"gone","registered_at":"x"}}"#, #"{"push":{"platform":"apns","app_id":"a.b","state":"active"}}"#] {
            let call = Task { await api.pushRegister(token: Self.token, appID: "a.b", environment: "production") }
            _ = try await ops.answer(v, d, "push.register", bad)
            #expect(await call.value == .noAnswer, "\(bad)")
        }
    }

    @Test func confirmingSendsTheCodeAlone() async throws {
        let (d, v) = try await ops.base.pairedDevice()
        let api = VaultApi(device: d)
        let call = Task { await api.pushConfirm(code: "Ab_-09") }
        let req = try await ops.answer(v, d, "push.confirm", Self.state)
        #expect(body(req) == #"{"code":"Ab_-09"}"#)
        guard case .confirmed(let s) = await call.value else { Issue.record("not confirmed"); return }
        #expect(s.active)
        // A code that is not 1 to 64 base64url characters is never sent.
        for bad in ["", "a b", "a+b", "a=", String(repeating: "a", count: 65), "é"] {
            #expect(await api.pushConfirm(code: bad) == .refused("bad_request"), "\(bad)")
        }
        #expect(await ops.base.relay.noDeposit(within: 0.2))
    }

    @Test func unregisteringSendsAnEmptyObject() async throws {
        let (d, v) = try await ops.base.pairedDevice()
        let api = VaultApi(device: d)
        let call = Task { await api.pushUnregister() }
        let req = try await ops.answer(v, d, "push.unregister", "{}")
        #expect(body(req) == "{}")
        #expect(await call.value)
        let refused = Task { await api.pushUnregister() }
        _ = try await ops.answer(v, d, "push.unregister", code: "forbidden", errorBody: "{}")
        #expect(await refused.value == false)
    }

    @Test func theRegisterErrorsMapAsAndroidMapsThem() {
        #expect(VaultApi.registerOutcome(error("unavailable")) == .unavailable)
        #expect(VaultApi.registerOutcome(error("limit", "", #"{"limit":"push_registrations"}"#)) == .limit)
        #expect(VaultApi.registerOutcome(error("gateway_error")) == .gatewayError(retryAfter: nil))
        #expect(VaultApi.registerOutcome(error("gateway_error", "", #"{"retry_after":30}"#)) == .gatewayError(retryAfter: 30))
        #expect(VaultApi.registerOutcome(error("gateway_error", "", #"{"retry_after":99999}"#)) == .gatewayError(retryAfter: 3600), "capped")
        #expect(VaultApi.registerOutcome(error("gateway_error", "", #"{"retry_after":0}"#)) == .gatewayError(retryAfter: nil))
        #expect(VaultApi.registerOutcome(error("gateway_error", "", #"{"retry_after":-4}"#)) == .gatewayError(retryAfter: nil))
        for code in ["credential_required", "forbidden", "bad_request", "something_new"] {
            #expect(VaultApi.registerOutcome(error(code)) == .refused(code))
        }
        #expect(VaultApi.registerOutcome(error("")) == .noAnswer)
        #expect(VaultApi.registerOutcome(VaultStateError(message: "timeout")) == .noAnswer)
    }

    @Test func theConfirmErrorsMapAsAndroidMapsThem() {
        #expect(VaultApi.confirmOutcome(error("gateway_error", "challenge_expired")) == .challengeFailed)
        #expect(VaultApi.confirmOutcome(error("gateway_error", "challenge_invalid")) == .challengeFailed)
        #expect(VaultApi.confirmOutcome(error("gateway_error", "", #"{"retry_after":5}"#)) == .gatewayError(retryAfter: 5))
        #expect(VaultApi.confirmOutcome(error("gateway_error")) == .gatewayError(retryAfter: nil))
        #expect(VaultApi.confirmOutcome(error("bad_request", "no_pending_registration")) == .noPending)
        #expect(VaultApi.confirmOutcome(error("bad_request", "other")) == .refused("bad_request"))
        #expect(VaultApi.confirmOutcome(error("unavailable")) == .unavailable)
        #expect(VaultApi.confirmOutcome(error("forbidden")) == .refused("forbidden"))
        #expect(VaultApi.confirmOutcome(error("credential_required")) == .refused("credential_required"))
        #expect(VaultApi.confirmOutcome(error("")) == .noAnswer)
        #expect(VaultApi.confirmOutcome(VaultStateError(message: "timeout")) == .noAnswer)
    }

    @Test func aTokenNeededEventNamesItsReason() throws {
        func reason(_ body: String) -> PushTokenReason {
            VaultApi.pushTokenNeededReason(VaultMessage(inner: Inner(id: Ulid.new(), type: "push.token-needed", ts: Date(), body: Array(body.utf8))))
        }
        #expect(reason(#"{"reason":"token_gone"}"#) == .tokenGone)
        #expect(reason(#"{"reason":"token_invalid"}"#) == .tokenInvalid)
        #expect(reason(#"{"reason":"blob_invalid"}"#) == .blobInvalid)
        // Without a reason, or with one this app does not know, the token is replaced.
        #expect(reason("{}") == .tokenGone)
        #expect(reason(#"{"reason":"new_one"}"#) == .tokenGone)
    }

    @Test func theChallengeCodeAlphabet() {
        for ok in ["a", "A", "0", "-", "_", "Zz09-_", String(repeating: "x", count: 64)] { #expect(PushChallengeCode.valid(ok), "\(ok)") }
        for bad in ["", " ", "a.b", "a/b", "a+b", "a=", "a\n", String(repeating: "x", count: 65)] { #expect(!PushChallengeCode.valid(bad), "\(bad)") }
    }

    @Test func theDeviceListShowsPushOnTheAppsOwnEntryOnly() async throws {
        let (d, v) = try await ops.base.pairedDevice()
        let api = VaultApi(device: d)
        let list = Task { try await api.deviceList() }
        _ = try await ops.answer(v, d, "device.list", #"{"devices":[{"id":"dev-1","kind":"app","state":"active","push":{"platform":"apns","environment":"production","app_id":"com.vettid.app","state":"active","registered_at":"2026-12-22T10:00:00Z"}},{"id":"d2","kind":"desktop","state":"active"}]}"#)
        let devices = try await list.value
        #expect(devices.first { $0.id == "d2" }?.push == nil)
        #expect(devices.first { $0.id == "dev-1" }?.push?.environment == "production")
        let own = Task { try await api.pushStateOfThisApp() }
        _ = try await ops.answer(v, d, "device.list", #"{"devices":[{"id":"d2","kind":"desktop","state":"active"},{"id":"dev-1","kind":"app","state":"active"}]}"#)
        #expect(try await own.value == nil, "no registration in force")
        let there = Task { try await api.pushStateOfThisApp() }
        _ = try await ops.answer(v, d, "device.list", #"{"devices":[{"id":"dev-1","kind":"app","state":"active","push":{"platform":"apns","environment":"sandbox","app_id":"com.vettid.app.staging","state":"active","registered_at":"2026-12-22T10:00:00Z","last_result":"rate_limited"}}]}"#)
        #expect(try await there.value?.lastResult == "rate_limited")
    }

    /// A `push` this app cannot read (a future state, a missing member, not an object) is nil; the list and the other entries stay.
    @Test func aPushThatCannotBeReadDoesNotFailTheList() async throws {
        let (d, v) = try await ops.base.pairedDevice()
        let api = VaultApi(device: d)
        for bad in [#"{"platform":"apns","app_id":"a.b","state":"suspended","registered_at":"x"}"#, #"{"platform":"apns"}"#, #""x""#, "7"] {
            let list = Task { try await api.deviceList() }
            _ = try await ops.answer(v, d, "device.list", #"{"devices":[{"id":"dev-1","kind":"app","state":"active","push":\#(bad)},{"id":"d2","kind":"desktop","state":"active"}]}"#)
            let devices = try await list.value
            #expect(devices.count == 2 && devices[0].push == nil && devices[0].id == "dev-1", "\(bad)")
        }
    }
}
// swiftlint:enable line_length
