import Foundation
import Testing
@testable import VettIDApprovals
@testable import VettIDData
import VettIDDataTesting

// Fixtures stay on one line each.
// swiftlint:disable line_length

/// An access-session request approved from its own screen (VAULT-MESSAGING §6.8 `device.session.approve`; ANDROID-PLAN 0.1.116 §4
/// "Approvals for devices and agents"): a new request and a renewal, from a desktop and from an agent, each allowed for the length
/// chosen, or denied. Mirrors vettid-android `ApprovalDetailViewModel`'s session tests and `DeviceAsksTest`.
@MainActor
@Suite struct SessionApproveViewModelTests {
    let connections = FakeConnections()
    let fake: FakeApprovals
    let now = Date()

    init() { fake = FakeApprovals(connections: connections) }

    let key = "device:device.session.pending:s1"

    func request(role: String = "desktop", seconds: Int? = 900, id: String = "s1") -> DeviceRequest {
        DeviceRequest(type: "device.session.pending", id: id, deviceName: "Laptop", role: role, requestType: nil, receivedAt: Date(), exp: nil, deviceID: "dev1", seconds: seconds)
    }

    func model(_ r: DeviceRequest, live: Date? = nil) async -> ApprovalDetailViewModel {
        fake.listed = [.device(r)]
        let sessions = live.map { ["dev1": $0] } ?? [:]
        fake.sessionsGate = { [fake] in fake.deviceSessions = sessions }
        let m = ApprovalDetailViewModel(key: "device:device.session.pending:\(r.id)", approvals: fake, connections: connections)
        await m.settle()
        return m
    }

    // MARK: - The choices

    @Test func theChoicesAreAndroidsWithTheRequestedLengthAdded() {
        let standard = [900, 3_600, 14_400, 28_800, 86_400]
        #expect(DeviceAsks.choices(requested: nil) == standard)
        #expect(DeviceAsks.choices(requested: 3_600) == standard, "in the list: nothing added")
        #expect(DeviceAsks.choices(requested: 5_400) == [900, 3_600, 5_400, 14_400, 28_800, 86_400])
        #expect(DeviceAsks.choices(requested: 60) == [60] + standard && DeviceAsks.choices(requested: 120).first == 120)
        #expect(DeviceAsks.choices(requested: 59) == [60] + standard && DeviceAsks.choices(requested: 1) == [60] + standard, "under a minute: 1 minute")
        #expect(DeviceAsks.choices(requested: 0) == standard, "none asked")
        #expect(DeviceAsks.choices(requested: 86_401) == standard && DeviceAsks.choices(requested: -1) == standard, "over a day")
        #expect(DeviceAsks.preselected(requested: 900) == 900 && DeviceAsks.preselected(requested: 14_400) == 14_400)
        #expect(DeviceAsks.preselected(requested: 5_400) == 5_400, "a length added is preselected")
        #expect(DeviceAsks.preselected(requested: nil) == 3_600 && DeviceAsks.preselected(requested: 30) == 60, "under a minute: the shortest, not 1 hour")
        #expect(DeviceAsks.preselected(requested: 999_999) == 3_600)
    }

    /// No two rows read the same, and none says what it is not.
    @Test func aRequestedLengthThatReadsLikeARowIsThatRow() {
        let standard = DeviceAsks.standardChoices
        #expect(DeviceAsks.choices(requested: 930) == standard && DeviceAsks.preselected(requested: 930) == 900, "15 minutes, as 900")
        #expect(DeviceAsks.choices(requested: 959) == standard && DeviceAsks.preselected(requested: 959) == 900)
        #expect(DeviceAsks.choices(requested: 899).contains(840) && DeviceAsks.preselected(requested: 899) == 840, "14 minutes")
        #expect(DeviceAsks.choices(requested: 61).contains(60) && DeviceAsks.preselected(requested: 61) == 60, "1 minute")
        #expect(DeviceAsks.preselected(requested: 86_399) == 86_340 && DeviceAsks.choices(requested: 86_399).contains(86_340))
        #expect(DeviceAsks.choices(requested: 5_400).contains(5_400) && DeviceAsks.preselected(requested: 5_400) == 5_400, "its own 90 minutes")
        #expect(DeviceAsks.choices(requested: 5_430).contains(5_400) && DeviceAsks.preselected(requested: 5_430) == 5_400, "90 minutes")
        #expect(DeviceAsks.choices(requested: 7_200).contains(7_200) && DeviceAsks.preselected(requested: 7_200) == 7_200, "2 hours")
        for r in [1, 30, 59, 60, 61, 899, 930, 3_601, 5_400, 5_430, 7_200, 18_000, 86_399] {
            #expect(DeviceAsks.preselected(requested: r) <= max(r, 60), "\(r): more than was asked (or than the shortest length)")
            let labels = DeviceAsks.choices(requested: r).map { DeviceAsks.label($0) }
            #expect(Set(labels).count == labels.count, "\(r): two rows read the same")
            #expect(DeviceAsks.choices(requested: r).contains(DeviceAsks.preselected(requested: r)), "\(r)")
        }
    }

    @Test func aLateTapAfterTheOutcomeSendsNothing() async {
        let m = await model(request())
        let shown = m.shownSession()
        m.approve(session: shown)
        await m.settle()
        #expect(m.state.outcome != nil)
        fake.calls = []
        m.approve(session: shown)
        await m.settle()
        #expect(fake.calls.isEmpty)
    }

    // MARK: - Allow

    @Test(arguments: ["desktop", "agent"]) func aNewRequestIsAllowedForTheLengthChosen(role: String) async {
        let m = await model(request(role: role))
        #expect(m.state.renewalUntil(at: now) == nil && m.state.canApprove(at: now))
        #expect(m.state.allowSeconds == 900, "the length asked for is preselected")
        m.chooseSeconds(14_400)
        #expect(m.state.allowSeconds == 14_400)
        fake.sessionExpiresAt = now.addingTimeInterval(14_400)
        m.approve(session: m.shownSession())
        await m.settle()
        #expect(fake.calls.contains("approveSessionRequest:\(key)") && fake.lastSessionApproval?.seconds == 14_400)
        #expect(m.state.outcome == .allowed(until: now.addingTimeInterval(14_400)))
        #expect(!m.state.done, "the outcome is said before the screen closes")
    }

    @Test func theLengthAskedForIsSentWhenNothingIsChosen() async {
        let m = await model(request(seconds: 5_400))
        m.approve(session: m.shownSession())
        await m.settle()
        #expect(fake.lastSessionApproval?.seconds == 5_400)
        let none = await model(request(seconds: nil, id: "s2"))
        none.approve(session: none.shownSession())
        await none.settle()
        #expect(fake.lastSessionApproval?.seconds == 3_600, "a request that did not say: 1 hour")
    }

    @Test func anAnswerWithoutAnEndIsAllowedPlainly() async {
        let m = await model(request())
        fake.sessionExpiresAt = nil
        m.approve(session: m.shownSession())
        await m.settle()
        #expect(m.state.outcome == .allowed(until: nil))
    }

    @Test func onlyALengthOfferedIsChosen() async {
        let m = await model(request(seconds: 5_400))
        m.chooseSeconds(1_234)
        #expect(m.state.allowSeconds == 5_400)
        m.chooseSeconds(5_400)
        m.chooseSeconds(86_400)
        #expect(m.state.allowSeconds == 86_400)
    }

    @Test func approveNeedsTheShownRequest() async {
        let m = await model(request())
        m.approve()
        await m.settle()
        #expect(!fake.calls.contains { $0.hasPrefix("approveSessionRequest") }, "nothing without what the screen showed")
    }

    @Test func aRequestThatLeftIsNoLongerWaiting() async {
        let m = await model(request())
        fake.fail["approveSessionRequest"] = VaultFailure(.notFound)
        m.approve(session: m.shownSession())
        await m.settle()
        #expect(m.state.outcome == .noLongerWaiting)
    }

    // MARK: - Deny

    @Test(arguments: ["desktop", "agent"]) func aNewRequestIsDenied(role: String) async {
        let m = await model(request(role: role))
        m.deny()
        await m.settle()
        #expect(fake.calls.contains("declineDeviceRequest:\(key)") && !fake.calls.contains { $0.hasPrefix("approveSessionRequest") })
        #expect(m.state.done)
    }

    // MARK: - Renewals: Allow beside the notice and the end of access

    @Test func aRenewalIsAllowedForTheLengthChosenAndKeepsItsNotice() async {
        let until = now.addingTimeInterval(1_800)
        let m = await model(request(), live: until)
        #expect(m.state.renewalUntil(at: now) == until && m.state.canApprove(at: now))
        m.askEndAccess()
        #expect(m.state.confirmEnd, "\"Deny and end access now\" is still there")
        m.dismissEndAccess()
        m.chooseSeconds(28_800)
        fake.sessionExpiresAt = now.addingTimeInterval(28_800)
        m.approve(session: m.shownSession())
        await m.settle()
        #expect(fake.lastSessionApproval?.seconds == 28_800 && m.state.outcome == .allowed(until: now.addingTimeInterval(28_800)))
        #expect(!fake.calls.contains { $0.hasPrefix("endDeviceAccess") })
    }

    @Test func aRenewalIsDenied() async {
        let m = await model(request(), live: now.addingTimeInterval(1_800))
        m.deny()
        await m.settle()
        #expect(fake.calls.contains("declineDeviceRequest:\(key)") && !fake.calls.contains { $0.hasPrefix("approveSessionRequest") })
        #expect(m.state.done)
    }

    // MARK: - What the render showed is what is sent

    @Test func aFailureThatIsNotNotFoundKeepsTheRequestAndAllowIsOfferedAgain() async {
        let m = await model(request())
        fake.fail["approveSessionRequest"] = VaultFailure(.network)
        m.approve(session: m.shownSession())
        await m.settle()
        #expect(m.state.error == .network && m.state.outcome == nil && m.state.approval != nil && !m.state.busy && !m.state.done)
        #expect(m.state.canApprove(at: now) && m.shownSession() != nil, "Allow is offered again")
        m.approve(session: m.shownSession())
        await m.settle()
        #expect(m.state.outcome == .allowed(until: nil))
    }

    @Test func aRequestThatChangesBetweenTheRenderAndTheTapSendsNothing() async {
        let m = await model(request())
        let shown = m.shownSession()
        var changed = request()
        changed.deviceName = "Another"
        fake.listed = [.device(changed)]
        m.approve(session: shown)
        await m.settle()
        #expect(fake.calls.contains("approveSessionRequest:changed:\(key)") && !fake.calls.contains("approveSessionRequest:\(key)"))
        #expect(m.state.outcome == nil)
    }

    @Test func aRequestThatLeavesBetweenTheRenderAndTheTapSendsNothing() async {
        let m = await model(request())
        let shown = m.shownSession()
        fake.listed = []
        m.approve(session: shown)
        await m.settle()
        #expect(!fake.calls.contains { $0.hasPrefix("approveSessionRequest") } && m.state.outcome == nil)
    }

    @Test func aRenderFromBeforeAChangeOfLengthSendsNothing() async {
        let m = await model(request())
        let stale = m.shownSession()
        #expect(stale?.seconds == 900)
        m.chooseSeconds(14_400)
        m.approve(session: stale)
        await m.settle()
        #expect(fake.calls.contains("approveSessionRequest:changed:\(key)") && fake.lastSessionApproval?.seconds == 900)
        #expect(!fake.calls.contains("approveSessionRequest:\(key)") && m.state.outcome == nil)
        m.approve(session: m.shownSession())
        await m.settle()
        #expect(fake.lastSessionApproval?.seconds == 14_400 && m.state.outcome != nil)
    }

    @Test func aDoubleTapSendsOnce() async {
        let m = await model(request())
        let shown = m.shownSession()
        m.approve(session: shown)
        m.approve(session: shown)
        await m.settle()
        #expect(fake.calls.filter { $0 == "approveSessionRequest:\(key)" }.count == 1)
    }

    @Test func aChoiceThatIsNotOfferedIsNotKept() async {
        let m = await model(request(seconds: 900))
        m.local.sessionSeconds = 1_234
        #expect(m.state.allowSeconds == 900, "not among this request's choices: the preselected length")
        m.local.sessionSeconds = 28_800
        #expect(m.state.allowSeconds == 28_800)
        // The same choice is not kept for a request that offers other lengths.
        m.local.sessionSeconds = 5_400
        #expect(m.state.allowSeconds == 900)
    }

    @Test func allowWaitsWhileTheEndOfAccessIsBeingConfirmed() async {
        let m = await model(request(), live: now.addingTimeInterval(1_800))
        m.askEndAccess()
        #expect(m.state.confirmEnd)
        m.approve(session: m.shownSession())
        await m.settle()
        #expect(!fake.calls.contains { $0.hasPrefix("approveSessionRequest") })
        m.dismissEndAccess()
        m.approve(session: m.shownSession())
        await m.settle()
        #expect(fake.calls.contains("approveSessionRequest:\(key)"))
    }

    // MARK: - What cannot be approved

    @Test func aRequestWithoutAnIDIsDeclineOnly() async {
        let m = await model(request(id: ""))
        #expect(!m.state.canApprove(at: now))
        m.approve(session: m.shownSession())
        await m.settle()
        #expect(!fake.calls.contains { $0.hasPrefix("approveSessionRequest") })
    }

    @Test func anExpiredRequestIsNotApproved() async {
        var r = request()
        r.exp = Date().addingTimeInterval(-1)
        let m = await model(r)
        #expect(!m.state.canApprove(at: now) && m.shownSession() == nil)
    }
}

// swiftlint:enable line_length
