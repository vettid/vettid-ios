import Foundation
import Testing
@testable import VettIDCallsWebRTC

/// A switch of cameras stops the running capture and starts the other one only after the stop has completed (a second start on a
/// running capturer made the stack's capture session throw on a phone); a first start does not stop anything.
@Suite struct CaptureHandoverTests {
    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func add(_ s: String) { lock.withLock { items.append(s) } }
        var all: [String] { lock.withLock { items } }
    }

    private struct Failure: Error {}

    @Test func firstStartDoesNotStop() {
        let log = Log()
        CaptureHandover.run(
            running: false, stop: { done in log.add("stop"); done() },
            start: { began in log.add("start"); began(nil) }, started: { log.add("started \($0 == nil)") }
        )
        #expect(log.all == ["start", "started true"])
    }

    @Test func switchStartsOnlyAfterTheStopCompleted() {
        let log = Log()
        let held = Log()
        nonisolated(unsafe) var release: (@Sendable () -> Void)?
        CaptureHandover.run(
            running: true, stop: { done in log.add("stop"); release = done },
            start: { began in log.add("start"); began(nil) }, started: { _ in log.add("started") }
        )
        held.add("waiting")
        #expect(log.all == ["stop"])
        release?()
        #expect(log.all == ["stop", "start", "started"])
    }

    @Test func failedSwitchIsToldAsTheStartsError() {
        let log = Log()
        CaptureHandover.run(
            running: true, stop: { done in log.add("stop"); done() },
            start: { began in log.add("start"); began(Failure()) }, started: { log.add("failed \($0 != nil)") }
        )
        #expect(log.all == ["stop", "start", "failed true"])
    }
}
