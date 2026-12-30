#if os(iOS)
import Foundation
import Observation
import SwiftUI
import Testing
import UIKit
import VettIDData
import VettIDDataTesting
import VettIDMessages
@testable import VettIDMessagesUI
import VettIDUI

/// What the route does with the covers: hosted, with a parent that plays the app lock (it locks in its own `onChange` of the
/// scene phase, the update in which the chat comes to the front, and tells the chat's environment one update later).
@MainActor @Observable
final class SeeableCoverFlags {
    var phase = ScenePhase.background
    /// The lock as the app reads it live; the environment value comes later (or, in these tests, when the test says).
    var live = false
    var env = false
    var moveHold = false
}

struct SeeableLockHarness: View {
    let flags: SeeableCoverFlags
    let route: ConversationRoute

    var body: some View {
        route
            .environment(\.vettIDLocked, flags.env)
            .environment(\.vettIDMoveHold, flags.moveHold)
            .environment(\.scenePhase, flags.phase)
            .onChange(of: flags.phase) { _, now in if now == .active { flags.live = true } }
            .vettIDTheme(.light)
    }
}

@MainActor
@Suite(.serialized) struct ReadWhenSeeableRouteTests {
    let messages = FakeMessages()
    let connections = FakeConnections()
    let flags = SeeableCoverFlags()

    init() {
        connections.connections = [MessagesScreensTests.connection("c1", first: "Sam")]
        messages.connections = connections.connections
        messages.byConnection = ["c1": [MessagesScreensTests.message("m1")]]
    }

    private var marks: Int { messages.calls.filter { $0 == "markRead:c1" }.count }

    private func host() async throws -> UIWindow {
        let flags = flags
        let route = ConversationRoute(
            "c1", messages: messages, connections: connections, host: MessagesHost(), isLocked: { flags.live }
        )
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIHostingController(rootView: SeeableLockHarness(flags: flags, route: route))
        window.isHidden = false
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(300))
        return window
    }

    private func pause() async throws { try await Task.sleep(for: .milliseconds(300)) }

    private func eventually(_ condition: @MainActor () -> Bool) async -> Bool {
        let clock = ContinuousClock()
        let end = clock.now.advanced(by: .seconds(5))
        while clock.now < end {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    /// The lock comes in the update that brings the app to the front: nothing is marked until it is gone, then once.
    @Test func theLockThatComesWithTheReturnHoldsTheMark() async throws {
        let window = try await host()
        defer { window.isHidden = true }
        #expect(marks == 0, "in the background")
        flags.phase = .active
        try await pause()
        #expect(marks == 0, "the live lock, before the environment says so")
        flags.env = true
        try await pause()
        #expect(marks == 0, "locked")
        flags.live = false
        flags.env = false
        #expect(await eventually { marks == 1 })
        try await pause()
        #expect(marks == 1)
    }

    /// A chat opened under a cover (here "Finish the move") learns of it at once, and marks once it is gone.
    @Test func aChatOpenedUnderTheMoveHoldMarksNothingUntilItIsGone() async throws {
        flags.phase = .active
        flags.moveHold = true
        let window = try await host()
        defer { window.isHidden = true }
        #expect(marks == 0)
        flags.moveHold = false
        #expect(await eventually { marks == 1 })
    }
}
#endif
