import Foundation
import Network

// What the phone's network is, for the ICE restart after a change of network (VAULT-MESSAGING 0.98.0 §10.10 "Changing a call",
// ANDROID-PLAN §4 "A change of network", IOS-PLAN §4). Behind a protocol so that the tests give the machine the paths.

/// The phone's default network at one moment: whether a path exists, and by which kind of interface.
package struct NetworkPath: Equatable, Sendable {
    package enum Link: Sendable, Equatable { case wifi, cellular, wired, other, none }

    package var satisfied: Bool
    package var link: Link

    package init(satisfied: Bool, link: Link) {
        self.satisfied = satisfied
        self.link = link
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
        return NetworkPath(satisfied: path.status == .satisfied, link: link)
    }
}
