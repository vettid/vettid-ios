#if os(iOS)
import Foundation
import SwiftUI
import Testing
@testable import VettIDData
import VettIDDataTesting
import VettIDOnboarding
import VettIDShell
@testable import VettIDShellUI
@testable import VettIDUI

/// The VoiceOver expiry announcements as the shell makes them (IOS-PLAN §4.12 "VoiceOver"): one polite line for the soonest
/// time-critical request, once, and none while the vault is held or due, or the indicator is not on the screen in front.
@MainActor
@Suite(.serialized) struct ShellExpiryAnnouncementTests {
    let repo = FakeVaultRepository(.unlocked)
    let connections = FakeConnections()
    let votes = FakeVotes()
    let approvals: FakeApprovals
    let model: ShellModel

    init() {
        approvals = FakeApprovals(connections: connections)
        model = ShellModel(account: repo, vault: repo, ownerChecks: repo)
        var c = ConnectionInfo(id: "c1", name: "", state: .active)
        c.firstName = "Sam"
        c.lastName = "Lee"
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

    /// What the shell says while [body] runs.
    func said(_ body: () -> Void) -> [String] {
        let saved = Announcer.sink
        var texts: [String] = []
        Announcer.sink = { if case let .announcement(t, .polite) = $0, t.contains("expires in") { texts.append(t) } }
        body()
        Announcer.sink = saved
        return texts
    }

    func expiring(in seconds: TimeInterval) {
        approvals.listed = [.grant(GrantRequest(
            requestID: "g1", connectionID: "c1", entries: [], uses: nil, expiresIn: nil, reason: nil,
            receivedAt: Date(), exp: Date().addingTimeInterval(seconds)
        ))]
    }

    @Test func theSoonestEntryIsAnnouncedOnceNamedByItsConnection() {
        expiring(in: 100)
        let s = shell()
        let memory = ExpiryMemory()
        let first = said { s.announceExpiry(memory: memory) }
        #expect(first.count == 1 && first[0].hasPrefix("\u{2068}Sam Lee\u{2069} expires in 1 minute"), "\(first)")
        #expect(said { s.announceExpiry(memory: memory) }.isEmpty, "the same threshold is not said again")
    }

    @Test func nothingWhileHeldOrDue() {
        expiring(in: 100)
        #expect(said { shell(gated: true).announceExpiry(memory: ExpiryMemory()) }.isEmpty)
    }

    @Test func nothingWhenTheIndicatorIsNotOnTheScreenInFront() {
        expiring(in: 100)
        model.navigate(.approvals)
        #expect(said { shell().announceExpiry(memory: ExpiryMemory()) }.isEmpty, "the Approvals list shows no indicator")
    }

    @Test func nothingWhileCoveredOrInTheBackground() {
        expiring(in: 100)
        let s = shell()
        let memory = ExpiryMemory()
        #expect(said { s.announceExpiry(memory: memory, covered: true) }.isEmpty)
        #expect(said { s.announceExpiry(memory: memory, inBackground: true) }.isEmpty)
        #expect(said { s.announceExpiry(memory: memory) }.count == 1, "said once the cover is gone: nothing was lost to it")
    }

    @Test func nothingBeforeTheLastTwoMinutes() {
        expiring(in: 500)
        #expect(said { shell().announceExpiry(memory: ExpiryMemory()) }.isEmpty)
    }
}
#endif
