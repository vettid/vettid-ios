import Foundation
import Testing
@testable import VettIDVault
import VettIDRelay

/// `vault.held` and `vault.locking` through the receive path (IOS-PLAN §6.9, 0.1.98): the push snapshot's open part is erased
/// before the message is acked, and a message whose erase failed is left unacked for its redelivery.
extension VaultDeviceTests {
    final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        var events: [String] { lock.withLock { items } }
        func add(_ e: String) { lock.withLock { items.append(e) } }
    }

    /// The erase is made while the message is being handled, so before `handle` returns (the collector acks after it returns).
    @Test(arguments: ["vault.held", "vault.locking"])
    func theEraseComesBeforeTheAck(type: String) async throws {
        let (d, v) = try await pairedDevice()
        let log = Log()
        d.setInvalidationObserver {
            log.add("erase")
            return true
        }
        try await d.handle(try v.seal(type, "{}"))
        log.add("acked")
        #expect(log.events == ["erase", "acked"])
    }

    /// A failed erase leaves the message unacked; its redelivery erases and is acked.
    @Test(arguments: ["vault.held", "vault.locking"])
    func aFailedEraseLeavesTheMessageUnacked(type: String) async throws {
        let (d, v) = try await pairedDevice()
        let made = Log()
        let works = Log()
        d.setInvalidationObserver {
            made.add("try")
            return !works.events.isEmpty
        }
        let message = try v.seal(type, "{}")
        await #expect(throws: LeaveUnacked.self) { try await d.handle(message) }
        works.add("now")
        try await d.handle(message)
        #expect(made.events.count == 2)
    }
}
