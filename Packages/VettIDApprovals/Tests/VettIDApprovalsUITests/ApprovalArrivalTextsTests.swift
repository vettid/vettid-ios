import Foundation
import Testing
@testable import VettIDApprovals
@testable import VettIDApprovalsUI
@testable import VettIDData

// Fixtures stay on one line each.
// swiftlint:disable line_length

/// What the banner for a new time-critical request says by purpose (ANDROID-PLAN §4 "The approvals indicator" 11,
/// `approval_arrived_*`).
@Suite struct ApprovalArrivalTextsTests {
    static func arrival(_ entry: PendingApproval) -> ApprovalArrival {
        ApprovalArrival(key: entry.key, itemID: "i1", kind: ApprovalArrivals.kind(of: entry) ?? .confirm, entry: entry)
    }

    @Test func eachTextByPurpose() {
        let sam = "\u{2068}Sam Lee\u{2069}"
        #expect(ApprovalArrivalTexts.text(Self.arrival(Samples.auth(purpose: .signin)), name: "Sam Lee") == "Sign in to \(sam)?")
        #expect(ApprovalArrivalTexts.text(Self.arrival(Samples.auth(purpose: .approval)), name: "Sam Lee") == "\(sam) asks you to approve")
        #expect(ApprovalArrivalTexts.text(Self.arrival(Samples.auth(purpose: .absent)), name: "Sam Lee") == "\(sam) asks you to confirm it is you")
    }

    @Test func anApprovalPendingRequestIsAnApprovalAndASessionRequestAsksForAccess() {
        let laptop = "\u{2068}Laptop\u{2069}"
        #expect(ApprovalArrivalTexts.text(Self.arrival(Samples.device("approval.pending")), name: nil) == "\(laptop) asks you to approve")
        #expect(ApprovalArrivalTexts.text(Self.arrival(Samples.device("device.session.pending")), name: nil) == "\(laptop) asks for access")
    }

    @Test func aMissingNameIsSaidAsTheScreensSayIt() {
        #expect(ApprovalArrivalTexts.text(Self.arrival(Samples.auth(purpose: .signin)), name: nil) == "Sign in to a connection?")
        #expect(ApprovalArrivalTexts.text(Self.arrival(Samples.auth(purpose: .approval)), name: nil) == "A connection asks you to approve")
        #expect(ApprovalArrivalTexts.text(Self.arrival(Samples.auth(purpose: .absent)), name: nil) == "A connection asks you to confirm it is you")
    }

    @Test func theButtonIsView() {
        #expect(ApprovalArrivalTexts.view == "View")
    }
}
// swiftlint:enable line_length
