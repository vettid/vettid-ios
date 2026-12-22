import Foundation
import Testing

/// The push snapshot is told of a changed opening only after the state file holds it (IOS-PLAN §6.9, 0.1.98). Pinned in the source.
@Suite struct PushStateSavedPinTests {
    @Test func theObserverIsToldAfterTheStateIsSaved() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/VettIDVault/VaultDevice.swift")
        let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
        let save = try #require(lines.firstIndex(of: "try cfg.store.save(Array(data))"))
        let told = try #require(lines.firstIndex(of: "pushStateSaved()"))
        #expect(save < told)
        #expect(told - save <= 4, "told right after the save, with only the bookkeeping between")
    }
}
