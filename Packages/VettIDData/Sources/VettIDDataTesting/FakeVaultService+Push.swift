#if DEBUG
import Foundation
import VettIDCrypto

// Fixtures (JSON bodies of the fake vault) stay on one line each.
// swiftlint:disable line_length

// TEST ONLY. Apple push registration (VAULT-MESSAGING §14.1) as vettid-vault answers it, without a gateway: `push.register`
// answers `active`, or `pending` while ``pushPending`` is set (then `push.confirm` answers `active`), and `push.unregister` `{}`.
extension FakeVaultService {
    /// The push types the vault received, in order (never a token or a code).
    public var pushRequests: [String] { locked { pushRequestsValue } }

    /// `push.register` answers `pending` (a challenge is due) instead of `active`.
    public var pushPending: Bool {
        get { locked { pushPendingValue } }
        set { locked { pushPendingValue = newValue } }
    }

    /// Callers hold ``cond``.
    func pushRequest(_ m: Inner, _ body: JsonObject) throws {
        pushRequestsValue.append(m.type)
        switch m.type {
        case "push.register":
            let appID = (try? body.string("app_id")) ?? ""
            let env = (try? body.string("environment")) ?? "sandbox"
            let state = pushPendingValue ? "pending" : "active"
            try reply(m.type, #"{"push":{"platform":"apns","environment":"\#(env)","app_id":"\#(appID)","state":"\#(state)","registered_at":"2026-12-22T10:00:00Z"}}"#, re: m.id)
        case "push.confirm":
            try reply(m.type, #"{"push":{"platform":"apns","environment":"sandbox","app_id":"a.b","state":"active","registered_at":"2026-12-22T10:00:00Z"}}"#, re: m.id)
        default: try reply(m.type, "{}", re: m.id)
        }
    }
}
// swiftlint:enable line_length
#endif
