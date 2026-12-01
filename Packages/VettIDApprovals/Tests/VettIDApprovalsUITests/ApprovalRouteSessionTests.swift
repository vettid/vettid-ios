#if os(iOS)
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import VettIDApprovals
@testable import VettIDApprovalsUI
@testable import VettIDData
import VettIDDataTesting
import VettIDUI

/// An access-session request on its decision screen: the rows drawn are the choices, a tap on a row goes through the route's
/// real actions and moves the selection, and Allow sends the length the selected row shows. (The hosting view exposes no
/// accessibility tree to a test, so the rows are read from the rows the screen draws, ``SessionFacts/rows(_:_:)``.)
@MainActor
@Suite(.serialized) struct ApprovalRouteSessionTests {
    let fake = FakeApprovals(connections: FakeConnections())
    static let key = "device:device.session.pending:s1"

    func request(seconds: Int?) -> PendingApproval {
        .device(DeviceRequest(
            type: "device.session.pending", id: "s1", deviceName: "Laptop", role: "agent", requestType: nil,
            receivedAt: Date(timeIntervalSince1970: 1_791_115_200), exp: Date().addingTimeInterval(300), deviceID: "dev1",
            seconds: seconds
        ))
    }

    private func rows(_ m: ApprovalDetailViewModel) -> [SessionFacts.Row] {
        guard case .device(let d)? = m.state.approval else { return [] }
        return SessionFacts.rows(d, m.state)
    }

    @Test(arguments: [3_600, 5_430, 899, 930, nil] as [Int?]) func aTappedRowIsTheLengthAllowSends(requested: Int?) async throws {
        fake.listed = [request(seconds: requested)]
        let m = ApprovalDetailViewModel(key: Self.key, approvals: fake, connections: FakeConnections())
        await m.settle()
        // The route draws it.
        let route = ApprovalDetailRoute(Self.key, approvals: fake, connections: FakeConnections(), host: ApprovalsHost())
        let hosted = UIHostingController(rootView: route.vettIDTheme(.light))
        #expect(hosted.sizeThatFits(in: CGSize(width: 390, height: 844)).height > 0)

        let drawn = rows(m)
        #expect(drawn.map(\.seconds) == DeviceAsks.choices(requested: requested), "the rows are the choices")
        let preselected = DeviceAsks.preselected(requested: requested)
        #expect(drawn.filter(\.selected).map(\.seconds) == [preselected], "the length asked for is selected")
        #expect(Set(drawn.map(\.text)).count == drawn.count, "no two rows read the same")

        // A tap on the longest row, through the actions of the render that drew it.
        let target = try #require(drawn.last)
        ApprovalDetailRoute.actions(m, host: ApprovalsHost()).onChooseSeconds(target.seconds)
        let after = rows(m)
        #expect(after.filter(\.selected).map(\.seconds) == [target.seconds])

        // Allow, from the next render's actions.
        ApprovalDetailRoute.actions(m, host: ApprovalsHost()).onApprove()
        await m.settle()
        #expect(fake.lastSessionApproval?.seconds == after.first { $0.selected }?.seconds)
        #expect(fake.lastSessionApproval?.seconds == target.seconds && fake.calls.contains("approveSessionRequest:\(Self.key)"))
    }
}
#endif
