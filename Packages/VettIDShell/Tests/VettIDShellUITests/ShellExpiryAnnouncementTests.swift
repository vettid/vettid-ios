#if os(iOS)
import Foundation
import SwiftUI
import Testing
import UIKit
import VettIDApprovals
@testable import VettIDData
import VettIDDataTesting
import VettIDOnboarding
import VettIDShell
@testable import VettIDShellUI
@testable import VettIDUI

/// A clock for the approvals' deadlines with fake time: it sleeps until the test ticks it to a point.
final class FakeApprovalsClock: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var current: Date

    init(_ start: Date) { current = start }

    var time: Date {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }

    /// How many sleeps are waiting for a tick.
    var pending: Int { lock.withLock { waiting.count } }

    var clock: DeadlineClock {
        DeadlineClock(now: { [self] in time }, sleep: { [self] _ in
            await withCheckedContinuation { c in lock.withLock { waiting.append(c) } }
        })
    }

    /// Moves time to [t] and ends every sleep (one a restarted clock left behind returns cancelled).
    func tick(to t: Date) {
        let all = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            current = t
            defer { waiting = [] }
            return waiting
        }
        all.forEach { $0.resume() }
    }
}

/// The VoiceOver expiry announcements as the shell makes them (IOS-PLAN §4.12 "VoiceOver"): one polite line for the soonest
/// time-critical request at the time it is said, once, and none while the vault is held or due, the indicator is not on the
/// screen in front, a check or the account sheet is over the shell, or the scene is not active.
@MainActor
@Suite(.serialized) struct ShellExpiryAnnouncementTests {
    /// Fixed time: the fake clock's start, and the entries' deadlines are counted from it.
    static let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let repo = FakeVaultRepository(.unlocked)
    let connections = FakeConnections()
    let votes = FakeVotes()
    let approvals: FakeApprovals
    let model: ShellModel
    let fake = FakeApprovalsClock(ShellExpiryAnnouncementTests.t0)

    init() {
        approvals = FakeApprovals(connections: connections)
        model = ShellModel(account: repo, vault: repo, ownerChecks: repo)
        var c = ConnectionInfo(id: "c1", name: "", state: .active)
        c.firstName = "Quinn"
        c.lastName = "Expiry"
        connections.connections = [c]
    }

    func shell(gated: Bool = false) -> AppShell {
        let gate = OwnerCheckGate(gated: gated, warning: false, holdOff: false, notices: [], presenceUnrecorded: false)
        return AppShell(
            account: repo, vault: repo, ownerChecks: repo, credential: repo, profiles: repo, appLock: StillAppLock(),
            model: model, gate: gate, now: Date(), version: AppVersion(name: "2.0.0", build: 1), installedFrom: .apple,
            promptReason: "Unlock VettID", connections: connections, connectionRequests: connections, approvals: approvals,
            votes: votes
        ) {}
    }

    /// A sign-in challenge, time-critical from arrival, [seconds] after the start.
    static func challenge(_ id: String = "a1", expiresAt seconds: TimeInterval) -> PendingApproval {
        .authentication(AuthenticationRequest(
            requestID: id, connectionID: "c1", context: nil, receivedAt: t0, exp: t0.addingTimeInterval(seconds), purpose: .absent
        ))
    }

    /// What the shell says while [body] runs (the polite lines about this suite's connection only: other suites may speak into the global sink meanwhile).
    func said(_ body: () -> Void) -> [String] {
        let saved = Announcer.sink
        var texts: [String] = []
        Announcer.sink = { if case let .announcement(t, .polite) = $0, t.contains("Quinn Expiry") { texts.append(t) } }
        body()
        Announcer.sink = saved
        return texts
    }

    /// The shell in a window with the fake clock, recording what is said until the test ends.
    @MainActor final class Hosted {
        let window: UIWindow
        let saved = Announcer.sink
        var texts: [String] = []

        init(_ shell: AppShell, _ clock: DeadlineClock, phase: ScenePhase) {
            window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
            window.rootViewController = UIHostingController(
                rootView: shell.vettIDTheme(.light).environment(\.scenePhase, phase).environment(\.vettIDApprovalsClock, clock)
            )
            window.isHidden = false
            Announcer.sink = { [self] in if case let .announcement(t, .polite) = $0, t.contains("Quinn Expiry") { texts.append(t) } }
        }

        func end() {
            window.isHidden = true
            Announcer.sink = saved
        }
    }

    /// Waits until the clock is asleep until its next point, so the shell has read the time it was last given.
    func asleep() async -> Bool { await eventually { fake.pending > 0 } }

    /// Time for something that must not happen to have happened.
    func settle() async { try? await Task.sleep(for: .milliseconds(300)) }

    let name = "\u{2068}Quinn Expiry\u{2069}"

    // The shell-level rules, with the time given.

    @Test func theSoonestEntryIsAnnouncedOnceNamedByItsConnection() {
        approvals.listed = [Self.challenge(expiresAt: 100)]
        let s = shell()
        let memory = ExpiryMemory()
        let first = said { s.announceExpiry(memory: memory, now: Self.t0) }
        #expect(first == ["\(name) expires in 1 minute, 40 seconds"])
        #expect(said { s.announceExpiry(memory: memory, now: Self.t0) }.isEmpty, "the same threshold is not said again")
        #expect(said { s.announceExpiry(memory: memory, now: Self.t0.addingTimeInterval(40)) } == ["\(name) expires in 1 minute"])
    }

    @Test func nothingWhileHeldOrDue() {
        approvals.listed = [Self.challenge(expiresAt: 100)]
        #expect(said { shell(gated: true).announceExpiry(memory: ExpiryMemory(), now: Self.t0) }.isEmpty)
    }

    @Test func nothingWhenTheIndicatorIsNotOnTheScreenInFront() {
        approvals.listed = [Self.challenge(expiresAt: 100)]
        model.navigate(.approvals)
        #expect(said { shell().announceExpiry(memory: ExpiryMemory(), now: Self.t0) }.isEmpty, "the Approvals list shows no indicator")
    }

    @Test func nothingWhileCoveredOrTheSceneIsNotActive() {
        approvals.listed = [Self.challenge(expiresAt: 100)]
        let s = shell()
        let memory = ExpiryMemory()
        #expect(said { s.announceExpiry(memory: memory, now: Self.t0, covered: true) }.isEmpty)
        #expect(said { s.announceExpiry(memory: memory, now: Self.t0, sceneActive: false) }.isEmpty)
        #expect(said { s.announceExpiry(memory: memory, now: Self.t0) }.count == 1, "said once the cover is gone: nothing was lost to it")
    }

    @Test func nothingWhileTheMemberAskedCheckOrTheAccountSheetIsOverTheShell() {
        approvals.listed = [Self.challenge(expiresAt: 100)]
        let s = shell()
        let memory = ExpiryMemory()
        model.ownerCheck(holdOff: false)
        #expect(said { s.announceExpiry(memory: memory, now: Self.t0) }.isEmpty, "the daily check the member asked for")
        model.ownerCheckDone()
        model.showAccount = true
        #expect(said { s.announceExpiry(memory: memory, now: Self.t0) }.isEmpty, "the account sheet")
        model.showAccount = false
        #expect(said { s.announceExpiry(memory: memory, now: Self.t0) }.count == 1)
    }

    @Test func nothingBeforeTheLastTwoMinutes() {
        approvals.listed = [Self.challenge(expiresAt: 500)]
        #expect(said { shell().announceExpiry(memory: ExpiryMemory(), now: Self.t0) }.isEmpty)
    }

    // The wiring, in a window with the fake clock.

    @Test func aClockTickCrossingTwoMinutesAnnouncesOnceAndOneMinuteLater() async {
        approvals.listed = [Self.challenge(expiresAt: 200)]
        let h = Hosted(shell(), fake.clock, phase: .active)
        defer { h.end() }
        #expect(await asleep())
        #expect(h.texts.isEmpty, "200 seconds left")
        fake.tick(to: Self.t0.addingTimeInterval(80))
        #expect(await eventually { h.texts.count == 1 })
        #expect(h.texts == ["\(name) expires in 2 minutes"])
        #expect(await asleep())
        fake.tick(to: Self.t0.addingTimeInterval(140))
        #expect(await eventually { h.texts.count == 2 })
        #expect(h.texts[1] == "\(name) expires in 1 minute")
        await settle()
        #expect(h.texts.count == 2, "each threshold once")
    }

    @Test func anArrivalSpeaksTheTimeLeftNotTheClocksLastPoint() async {
        let h = Hosted(shell(), fake.clock, phase: .active)
        defer { h.end() }
        #expect(await eventually { h.window.rootViewController?.view != nil })
        await settle()
        // The clock did not tick: its last point is the start, 30 seconds ago.
        fake.time = Self.t0.addingTimeInterval(30)
        approvals.listed = [Self.challenge(expiresAt: 100)]
        #expect(await eventually { !h.texts.isEmpty })
        #expect(h.texts == ["\(name) expires in 1 minute, 10 seconds"])
    }

    @Test func leavingTheApprovalsListAfterAThresholdPassedSpeaksTheTimeLeftThen() async {
        model.navigate(.approvals)
        approvals.listed = [Self.challenge(expiresAt: 200)]
        let h = Hosted(shell(), fake.clock, phase: .active)
        defer { h.end() }
        #expect(await asleep())
        fake.tick(to: Self.t0.addingTimeInterval(80))
        #expect(await asleep())
        await settle()
        #expect(h.texts.isEmpty, "the list shows no indicator, so nothing is said")
        fake.time = Self.t0.addingTimeInterval(125)
        model.navigate(.messages)
        #expect(await eventually { !h.texts.isEmpty })
        #expect(h.texts == ["\(name) expires in 1 minute, 15 seconds"])
    }

    @Test func nothingIsSaidWhileTheSceneIsInactive() async {
        approvals.listed = [Self.challenge(expiresAt: 200)]
        let h = Hosted(shell(), fake.clock, phase: .inactive)
        defer { h.end() }
        #expect(await asleep())
        fake.tick(to: Self.t0.addingTimeInterval(80))
        #expect(await asleep())
        await settle()
        #expect(h.texts.isEmpty, "CallKit's screen, Notification Center and the app switcher make the scene inactive")
    }
}
#endif
