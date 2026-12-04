#if os(iOS)
import Foundation
import Observation
import SwiftUI
import Testing
import UIKit
import VettIDApprovals
@testable import VettIDApprovalsUI
@testable import VettIDData
@testable import VettIDUI

/// The Approvals list drawn in a window, with its real clock: the clock follows what the screen is given (covered or not,
/// an entry arriving) and the order is held, not computed by time alone. The waits are of a few seconds at most (the
/// clock's own second).
@MainActor
@Suite(.serialized) struct ApprovalsListClockTests {
    @MainActor @Observable final class Model {
        var state = ApprovalsState()
        var covered = false
        init(_ approvals: [PendingApproval], covered: Bool = false) {
            state.loading = false
            state.approvals = approvals
            self.covered = covered
        }
    }

    /// The draws of the list: the instant of each and the keys in the order drawn.
    struct Draw {
        let at: Date
        let keys: [String]
        let covered: Bool
    }

    @MainActor final class Draws {
        var all: [Draw] = []
        var count: Int { all.count }
        var lastKeys: [String] { all.last?.keys ?? [] }
    }

    struct Host: View {
        let model: Model
        let draws: Draws
        var body: some View {
            var screen = ApprovalsScreen(
                state: model.state, chrome: ShellChrome(accountName: "Ada Lovelace", onMenu: {}, onAvatar: {}),
                actions: ApprovalsActions()
            )
            screen.onDraw = { [draws] at, keys, covered in draws.all.append(Draw(at: at, keys: keys, covered: covered)) }
            return screen.environment(\.vettIDCovered, model.covered)
        }
    }

    private func auth(_ id: String, in seconds: TimeInterval) -> PendingApproval {
        .authentication(AuthenticationRequest(
            requestID: id, connectionID: "c-a", context: nil, receivedAt: Date(), exp: Date().addingTimeInterval(seconds),
            purpose: .absent
        ))
    }

    private func quiet(_ id: String, in seconds: TimeInterval = 3600, ago: TimeInterval = 0) -> PendingApproval {
        .grant(GrantRequest(
            requestID: id, connectionID: "c-\(id)", entries: [], uses: nil, expiresIn: nil, reason: nil,
            receivedAt: Date().addingTimeInterval(-ago), exp: Date().addingTimeInterval(seconds)
        ))
    }

    private func show(_ model: Model, _ draws: Draws) -> UIWindow {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIHostingController(rootView: Host(model: model, draws: draws).vettIDTheme())
        window.isHidden = false
        window.layoutIfNeeded()
        return window
    }

    /// Lets the main actor run for [seconds].
    private func wait(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }

    /// A screen first drawn covered has no clock; once uncovered, it ticks every second in an open countdown window.
    @Test func aCoveredListTicksOnceUncovered() async {
        let model = Model([auth("a", in: 90)], covered: true)
        let draws = Draws()
        let window = show(model, draws)
        defer { window.isHidden = true }
        await wait(2.5)
        let whileCovered = draws.count
        #expect((1...2).contains(whileCovered), "no clock while covered: \(whileCovered) draws")
        model.covered = false
        await wait(0.3)
        let atUncover = draws.count
        await wait(2.6)
        #expect(draws.count - atUncover >= 2, "ticks after uncovering: \(draws.count - atUncover)")
    }

    /// An entry arriving while the list is open, with a window of its own, gets that window's seconds, and goes first.
    @Test func anArrivalGetsItsOwnSecondsAndTheFirstPlace() async {
        let model = Model([quiet("q")])
        let draws = Draws()
        let window = show(model, draws)
        defer { window.isHidden = true }
        await wait(2.2)
        #expect(draws.count <= 2, "a quiet list has no ticking clock: \(draws.count)")
        model.state.approvals = [quiet("q"), auth("a", in: 90)]
        await wait(0.3)
        let atArrival = draws.count
        #expect(draws.lastKeys.first?.contains("a") == true, "\(draws.lastKeys)")
        await wait(2.6)
        #expect(draws.count - atArrival >= 2, "ticks after the arrival: \(draws.count - atArrival)")
    }

    /// Time alone moves no row: an entry that becomes time-critical keeps its place, though a sort made then would move it.
    @Test func timeAloneDoesNotSortAgain() async {
        let model = Model([quiet("q"), quiet("a", in: 121, ago: 5)])
        let draws = Draws()
        let window = show(model, draws)
        defer { window.isHidden = true }
        await wait(0.3)
        let held = draws.lastKeys
        #expect(held.first?.contains("q") == true, "\(held)")
        await wait(2.5)
        let later = ApprovalOrder.ordered(model.state.entries, now: Date()).map(\.key)
        #expect(later != held, "the test needs a sort made now to differ from the held order")
        #expect(draws.lastKeys == held)
    }
}

#endif
