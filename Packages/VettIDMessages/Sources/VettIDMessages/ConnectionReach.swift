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
