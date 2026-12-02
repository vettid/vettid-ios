#if os(iOS)
import Foundation
import Testing
@testable import VettIDApprovalsUI

/// The bottom Back or Close of the screens that say their request is over closes the screen's own route like an answer does, so
/// that the request under it settles; the navigation bar's Back stays a plain pop.
@MainActor
@Suite struct ApprovalCloseButtonTests {
    private final class Counts { var back = 0, done = 0 }

    @Test func theBottomButtonClosesTheOwnRouteAndFallsBackToBack() {
        let c = Counts()
        var a = DecisionActions()
        a.onBack = { c.back += 1 }
        a.onDone = { c.done += 1; return true }
        a.closing()
        #expect(c.done == 1 && c.back == 0)
        a.onDone = nil
        a.closing()
        #expect(c.back == 1)
    }

    /// A close that removed nothing does nothing more: Back would pop a different screen.
    @Test func aCloseThatRemovedNothingDoesNotGoBack() {
        let c = Counts()
        var a = DecisionActions()
        a.onBack = { c.back += 1 }
        a.onDone = { c.done += 1; return false }
        a.closing()
        #expect(c.done == 1 && c.back == 0)
    }

    /// The answer landing (`state.done`) never falls back to Back when its close removed nothing.
    @Test func anAnswerLandingNeverPopsAnotherScreen() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/VettIDApprovalsUI/Screens/ApprovalDetailScreen.swift")
        guard FileManager.default.fileExists(atPath: file.path) else {
            Issue.record("the screen's source is not readable here")
            return
        }
        let code = try String(contentsOf: file, encoding: .utf8)
        #expect(code.contains("if let close = actions.onDone { _ = close() } else { actions.onBack() }"))
        #expect(!code.contains("if !close()") && !code.contains("if !(done?()"))
    }

    /// The gone, not-held and withdrawn screens' bottom buttons use it (the toolbar Back keeps `onBack`).
    @Test func theThreeScreensThatSayTheirRequestIsOverUseIt() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/VettIDApprovalsUI/Screens/ApprovalDetailScreen.swift")
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        let code = try String(contentsOf: file, encoding: .utf8).split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        #expect(code.filter { $0.contains("onPrimary: actions.closing, onBack: actions.onBack") }.count == 3)
        #expect(!code.contains { $0.contains("onPrimary: actions.onBack") })
    }
}
#endif
