import Foundation
import VettIDCrypto
import VettIDVault

/// TEST ONLY. What the fake saw of `device.pair.create`: the bodies of the requests, and the `r` its code answer names (nil: its own relay).
struct PairCreateSeen {
    var bodies: [String] = []
    var relay: String?
}

/// TEST ONLY. The events of the member's other devices that change the Devices & agents list (§10.1, §10.3, §10.11).
extension FakeVaultService {
    /// `sync.event{kind}` (`device.paired`, `device.unlinked`, `device.session`, `leash.agent.suspended`): this phone gets it.
    public func deviceEventArrives(kind: String, deviceID: String? = nil) throws {
        try locked {
            let body = JsonBuilder().string("kind", kind)
            if let deviceID { body.string("device_id", deviceID) }
            try reply("sync.event", body.build())
        }
    }

    /// The bodies of the `device.pair.create` requests that reached the vault, as sent.
    public var pairCreateBodies: [String] { locked { pairCreate.bodies } }

    /// The `r` of the next code answers: another relay than this fake's own (nil: its own).
    public func answerPairCodesWithRelay(_ r: String?) { locked { pairCreate.relay = r } }

    /// `device.pair.create{role, form: "code"}`: `{pairing_id, code, exp, r}`. Callers hold the lock.
    func pairCreate(_ m: Inner, _ body: JsonObject) throws {
        pairCreate.bodies.append(String(bytes: m.body, encoding: .utf8) ?? "")
        guard VaultJSON.string(body, "form") == "code" else { return try reply(m.type, "{}", re: m.id, error: "unsupported_type") }
        let exp = ISO8601DateFormatter().string(from: Date().addingTimeInterval(600))
        let r = pairCreate.relay ?? relay.baseURL
        try reply(m.type, #"{"pairing_id":"c1","code":"ABCD-EFGH","exp":"\#(exp)","r":"\#(r)"}"#, re: m.id)
    }
}
