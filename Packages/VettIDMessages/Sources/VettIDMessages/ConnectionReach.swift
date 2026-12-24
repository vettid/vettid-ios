import VettIDData

/// How far a connection can be reached, as the conversation knows it (VAULT-MESSAGING 0.100.30 §10.4 "Messages on a `stale`
/// connection"; §10.4 `relay_held`, 0.90.0 §3.4.2 RK14).
public enum ConnectionReach: Equatable, Sendable {
    case reachable
    /// The connection's state is `stale`; also when `relay_held` is set too (the stale case wins).
    case outOfReach
    /// `relay_held` is set on a connection that is not `stale`.
    case held

    public static func of(_ c: ConnectionInfo?) -> ConnectionReach {
        guard let c else { return .reachable }
        if c.state == .stale { return .outOfReach }
        return c.relayHeld ? .held : .reachable
    }
}

/// What an outgoing message's line says (VAULT-MESSAGING 0.100.30 §10.4 "Messages on a `stale` connection"): with no
/// `delivered` receipt, on a connection that is `stale` or has `relay_held`, "Not confirmed" in place of "Sent"; a receipt
/// makes it delivered (or read), also while the connection is `stale`. The messages the vault has told as not delivered
/// are not matched (§10.4: the notices carry a count and an inner id, not a `message_id`).
public enum MessageStatus: Equatable, Sendable {
    case read, delivered, sent, notConfirmed

    /// Nil for an incoming message.
    public static func of(_ m: MessageInfo, reach: ConnectionReach) -> MessageStatus? {
        guard m.outgoing else { return nil }
        if m.read { return .read }
        if m.delivered { return .delivered }
        return reach == .reachable ? .sent : .notConfirmed
    }

    /// Whether the message shows "Not confirmed" (what the chat's line counts). A message with an attachment goes by the
    /// attachment's state (§10.5.1): only `preparing` and `sending` do; `delivered` and `failed` keep their own text.
    public static func isNotConfirmed(_ m: MessageInfo, reach: ConnectionReach) -> Bool {
        guard m.outgoing, reach != .reachable else { return false }
        if let a = m.attachment { return a.state == .preparing || a.state == .sending }
        return of(m, reach: reach) == .notConfirmed
    }
}

/// The one line a conversation shows for the connection's reach, and where.
public enum ReachLine: Equatable, Sendable {
    /// `stale`, while a message shows "Not confirmed": in place of the inactive-connection text.
    case outOfReach
    /// `relay_held` on a connection that is not `stale`: above the composer.
    case held
}

extension ConversationState {
    public var reach: ConnectionReach { .of(connection) }

    /// The chat has a message that shows "Not confirmed".
    public var hasNotConfirmed: Bool { messages.contains { MessageStatus.isNotConfirmed($0, reach: reach) } }

    /// The stale line wins over the held one (§10.4).
    public var reachLine: ReachLine? {
        switch reach {
        case .reachable: nil
        case .outOfReach: hasNotConfirmed ? .outOfReach : nil
        case .held: .held
        }
    }
}
