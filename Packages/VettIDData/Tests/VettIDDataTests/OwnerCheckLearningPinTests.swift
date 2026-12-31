import Foundation
import Testing

/// The owner check tells the app the vault's state, so the push snapshot's capture is taken, and awaited, before its request is
/// sent (IOS-PLAN §6.9, 0.1.98). Pinned in the source.
@Suite struct OwnerCheckLearningPinTests {
    @Test func theCaptureIsAwaitedBeforeTheCheckIsSent() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/VettIDData/Vault/OwnerCheckManager.swift")
        let text = try String(contentsOf: file, encoding: .utf8)
        let start = try #require(text.range(of: "func checkOutcome("))
        let body = text[start.lowerBound...]
        let hook = try #require(body.range(of: "await beforeLearning?()"))
        let send = try #require(body.range(of: "try await o.check("))
        #expect(hook.lowerBound < send.lowerBound)
    }
}
