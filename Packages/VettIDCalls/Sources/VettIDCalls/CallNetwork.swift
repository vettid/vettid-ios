import Foundation
import Network

// What the phone's network is, for the ICE restart after a change of network (VAULT-MESSAGING 0.98.0 §10.10 "Changing a call",
// ANDROID-PLAN §4 "A change of network", IOS-PLAN §4). Behind a protocol so that the tests give the machine the paths.

/// The phone's default network at one moment: whether a path exists, and by which kind of interface.
package struct NetworkPath: Sendable {
    package enum Link: Sendable, Equatable { case wifi, cellular, wired, other, none }

    package var satisfied: Bool
    package var link: Link
    /// The primary interface (its name) and the gateways: a move from one Wi-Fi network to another, or between two interfaces of
    /// one kind, is a change of path too (chosen; not in the spec). Compared only, never logged.
    package var interface: String?
    package var gateways: [String]

    /// The first IPv4 gateway, or none: gateways come and go (a late IPv6 router advertisement, dual-stack lists) without the path
    /// changing, and each restart costs one of the 10 offers of 10 minutes.
    var firstIPv4Gateway: String? { gateways.first { $0.contains(".") && !$0.contains(":") } }

    /// What identifies the gateway: the first IPv4 one, or, on a network with none (IPv6 only, NAT64), the first IPv6 one. An IPv6
    /// gateway added beside an IPv4 one is not a change.
    var gatewayIdentity: String? { firstIPv4Gateway ?? gateways.first }

    package init(satisfied: Bool, link: Link, interface: String? = nil, gateways: [String] = []) {
        self.satisfied = satisfied
        self.link = link
        self.interface = interface
        self.gateways = gateways
    }
}

/// The default network's paths, the first one the path at the time of the call to ``paths()`` (the machine takes that as the
/// baseline, not as a change).
@MainActor
package protocol NetworkPathMonitor: AnyObject {
    func paths() -> AsyncStream<NetworkPath>
}

/// ``NetworkPathMonitor`` on `NWPathMonitor`. Each call of ``paths()`` watches until its stream is no longer read.
@MainActor
package final class SystemNetworkPathMonitor: NetworkPathMonitor {
    package init() {}

    package func paths() -> AsyncStream<NetworkPath> {
        AsyncStream { continuation in
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { continuation.yield(Self.map($0)) }
            continuation.onTermination = { _ in monitor.cancel() }
            monitor.start(queue: DispatchQueue(label: "org.vettid.calls.network"))
        }
    }

    /// The bare address of a gateway endpoint.
    nonisolated static func address(_ endpoint: NWEndpoint) -> String? {
        guard case .hostPort(let host, _) = endpoint else { return nil }
        switch host {
        case .ipv4(let a): return "\(a)"
        case .ipv6(let a): return "\(a)"
        default: return nil
        }
    }

    nonisolated static func map(_ path: NWPath) -> NetworkPath {
        let link: NetworkPath.Link
        if path.status != .satisfied {
            link = .none
        } else if path.usesInterfaceType(.wifi) {
            link = .wifi
        } else if path.usesInterfaceType(.cellular) {
            link = .cellular
        } else if path.usesInterfaceType(.wiredEthernet) {
            link = .wired
        } else {
            link = .other
        }
        return NetworkPath(
            satisfied: path.status == .satisfied, link: link, interface: path.availableInterfaces.first?.name,
            gateways: path.gateways.compactMap(Self.address)
        )
    }
}

extension NetworkPath: Equatable {
    /// A change of path: status, kind of link, primary interface name, or the first IPv4 gateway (the first IPv6 one when there is none; chosen; not in the spec).
    package static func == (a: NetworkPath, b: NetworkPath) -> Bool {
        a.satisfied == b.satisfied && a.link == b.link && a.interface == b.interface && a.gatewayIdentity == b.gatewayIdentity
    }
}
