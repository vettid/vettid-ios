import Foundation
import Testing

/// Every capture the push snapshot takes before a request is ended when the request is over, on every path (a `defer`), so that the
/// next capture is a new one and not an overlapping one. Pinned in the source.
@Suite struct LearningEndedPinTests {
    private func lines(_ name: String) throws -> [String] {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/VettIDData/Vault/\(name)")
        return try String(contentsOf: file, encoding: .utf8).split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
    }

    @Test func theStatusReadEndsItsCapture() throws {
        let text = try lines("VaultManager.swift")
        let begin = try #require(text.firstIndex(of: "let token = await pushHooks.beforeLearning?() ?? .none"))
        #expect(text[begin...].prefix(6).contains("pushHooks.learningEnded?(token, false)"))
        #expect(text[begin + 1] == "defer {")
    }

    @Test func theUnlockEndsItsCapture() throws {
        let text = try lines("VaultManager+Unlock.swift")
        let begin = try #require(text.firstIndex(of: "let token = await pushHooks.beforeLearning?() ?? .none"))
        let head = text[begin...].prefix(5)
        #expect(head.contains("defer { pushHooks.learningEnded?(token, learnedWrite) }"))
        // Only an unlock that opened keeps its capture for the learned write that follows.
        #expect(text[begin...].prefix(8).contains("learnedWrite = o.attempt == .success"))
    }

    @Test func theOwnerCheckEndsItsCapture() throws {
        let text = try lines("OwnerCheckManager.swift")
        let begin = try #require(text.firstIndex(of: "let token = await beforeLearning?() ?? .none"))
        #expect(text[begin...].prefix(5).contains("defer { learningEnded?(token, learnedWrite) }"))
        // Only a check that passed keeps its capture for the learned write that follows.
        let passed = try #require(text.firstIndex(of: "onPassed()"))
        #expect(text[passed + 1] == "learnedWrite = true")
    }

    @Test func theOwnerCheckHookIsWiredToTheAppsHook() throws {
        let text = try lines("VaultManager+PushSnapshot.swift")
        #expect(text.contains("ownerChecks.learningEnded = { hooks.learningEnded?($0, $1) }"))
    }
}
