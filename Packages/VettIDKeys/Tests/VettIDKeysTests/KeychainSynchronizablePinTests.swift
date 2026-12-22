import Foundation
import Testing

/// Every keychain item of the app, the push group's included, is made and looked up as not synchronizable (IOS-PLAN §6.1). Pinned in
/// the source: the base query every operation starts from holds it, and the group is only added to it.
@Suite struct KeychainSynchronizablePinTests {
    @Test func theBaseQueryIsNotSynchronizable() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/VettIDKeys/Keychain.swift")
        let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
        let base = try #require(lines.firstIndex(of: "private var base: [CFString: Any] {"))
        let sync = try #require(lines.firstIndex(of: "kSecAttrSynchronizable: false,"))
        let group = try #require(lines.firstIndex(of: "if let accessGroup { q[kSecAttrAccessGroup] = accessGroup }"))
        #expect(base < sync && sync < group, "the group is added to a query that is already not synchronizable")
    }
}
