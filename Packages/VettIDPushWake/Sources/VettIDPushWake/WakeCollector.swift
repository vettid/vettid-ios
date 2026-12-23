import Foundation
import VettIDCrypto
import VettIDData
import VettIDNotify
import VettIDRelay
import VettIDVault

/// A `vault.held` or `vault.locking` the wake collected: each ends or suspends the opening, whatever its `unlock_id`
/// (IOS-PLAN §6.9, 0.1.98: a local invalidation).
public struct WakeStateEvent: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case held(WakeContent.Waiting?)
        case locking(unlockID: String?, idle: Bool, expires: Date?)
    }

    /// The relay message's `msg_id`: these bodies carry no feed item id, so it is what "handled" is judged by.
    public var msgID: String
    public var sent: Date
    public var kind: Kind

    public init(msgID: String, sent: Date, kind: Kind) {
        self.msgID = msgID
        self.sent = sent
        self.kind = kind
    }
}

/// What a wake collected and opened in memory.
public struct WakeEvents: Equatable, Sendable {
    public var items: [FeedItem] = []
    /// Cleaned message texts by ``WakeContent/textKey(_:_:)`` (received messages only).
    public var texts: [String: String] = [:]
    public var state: [WakeStateEvent] = []
}

/// Opens what the relay handed out, in memory, with the receive-only keyring of the keys part (IOS-PLAN §6.9): the sender is the
/// vault's relay key (RELAY-PROTOCOL §6.3), the envelope is opened by its recipient kid, and a message that does not verify is
/// dropped, as the app drops it (VAULT-MESSAGING §13.6). Nothing is acked and nothing is written. Reuses the app's own envelope,
/// keyring and message models.
public enum WakeCollector {
    /// Types the wake acts on; any other message is left alone (the app collects it when it opens).
    static let types: Set<String> = ["feed.event", "message.new", "vault.held", "vault.locking"]

    public static func open(_ messages: [RelayMessage], sessions: String, vaultRelayKey: String, now: Date) throws -> WakeEvents {
        // The decoded state and the keyring's keys are wiped on every path out of here.
        var state = try Base64s.decodeStd(sessions)
        defer { for i in state.indices { state[i] = 0 } }
        let keyring = try Keyring.import(state)
        defer { keyring.destroy() }
        let vault = try Base64s.decodeStd(vaultRelayKey)
        var events = WakeEvents()
        for m in messages {
            // §6.3: only the vault's relay key sends to a device.
            guard let sender = m.senderKey, Ed25519.equalPublic(sender, vault) else { continue }
            guard let env = try? Envelope.parse(m.payload), env.mode == .session,
                  let (inner, _) = try? keyring.open(env, now: now), inner.re == nil, types.contains(inner.type) else { continue }
            let message = VaultMessage(inner: inner)
            // An event that ends or suspends the opening invalidates even when its time does not check: a local invalidation only.
            if inner.type == "vault.held" || inner.type == "vault.locking" {
                events.state.append(stateEvent(m.msgID, message))
                continue
            }
            guard (try? inner.checkTime(now: now, durable: inner.exp == nil)) != nil else { continue }
            note(message, in: &events)
        }
        return events
    }

    /// A feed item, or an incoming message's text (matched to its item by connection and message id).
    private static func note(_ message: VaultMessage, in events: inout WakeEvents) {
        switch message.type {
        case "feed.event":
            if let item = FeedItem.of(message.object) { events.items.append(item) }
        case "message.new":
            // The text of a photo with nothing to show is "Photo" (Android `notifyMessageText`); a text with nothing to show is left out.
            guard let msg = Message.of(message.object), msg.direction != "out",
                  let text = NotificationContent.messageText(msg.text, photo: msg.attachment != nil) else { return }
            events.texts[WakeContent.textKey(msg.connectionID, msg.messageID)] = text
        default: break
        }
    }

    private static func stateEvent(_ msgID: String, _ m: VaultMessage) -> WakeStateEvent {
        let o = m.object
        if m.type == "vault.locking" {
            return WakeStateEvent(
                msgID: msgID, sent: m.ts,
                kind: .locking(
                    unlockID: VaultJSON.string(o, "unlock_id"), idle: VaultJSON.string(o, "reason") == "idle", expires: m.inner.exp
                )
            )
        }
        var waiting: WakeContent.Waiting?
        if case .object(let w)? = o["waiting"] {
            func n(_ k: String) -> Int { Int(clamping: max(VaultJSON.int(w, k) ?? 0, 0)) }
            waiting = WakeContent.Waiting(messages: n("messages"), requests: n("requests"), calls: n("calls"), other: n("other"))
        }
        return WakeStateEvent(msgID: msgID, sent: m.ts, kind: .held(waiting))
    }
}

/// Collects without acking (RELAY-PROTOCOL §6.3, owner-signed with the mailbox relay key's copy): the messages reappear after
/// their lease and the app collects, persists and acks them when it is open (PUSH-GATEWAY §11.2 step 2).
public protocol WakeRelaySource: Sendable {
    func collect(relayURL: String, relaySeed: [UInt8]) async throws -> [RelayMessage]
    /// Called when the wake's work is over (its session is invalidated); nothing to do for most.
    func finish()
}

extension WakeRelaySource {
    public func finish() {}
}

/// The relay over `URLSession`: one long poll with no wait, at most ``RelayClient/defaultMax`` messages, one attempt. The app's
/// own client, not a copy. The session is made once and invalidated by ``finish()``.
public final class RelayWakeSource: WakeRelaySource, @unchecked Sendable {
    private let transport: HTTPTransport
    private let session: URLSession?

    /// A source over [transport] (a test's); it owns no session.
    public init(transport: HTTPTransport) {
        self.transport = transport
        session = nil
    }

    /// An ephemeral session (no cache, no cookies), at most one retry of a request that never left the phone, and a short wait
    /// for the network: the extension has about 30 s. Explicit timeouts well under the extension's budget (the system's default is 60 s
    /// per request).
    public init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 15
        configuration.waitsForConnectivity = false
        let made = URLSession(configuration: configuration)
        session = made
        transport = HTTPTransport(session: made, maxRetries: 1, networkWait: 3, backoff: [0.25])
    }

    public func collect(relayURL: String, relaySeed: [UInt8]) async throws -> [RelayMessage] {
        let key = try Ed25519PrivateKey.fromSeed(relaySeed)
        defer { key.destroy() }
        let client = RelayClient(baseURL: relayURL, key: key, transport: transport, maxAttempts: 1)
        return try await client.collect(wait: 0, max: RelayClient.defaultMax, attempts: 1)
    }

    public func finish() { session?.finishTasksAndInvalidate() }
}
