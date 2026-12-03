#if os(iOS)
import Foundation
import SwiftUI
import Testing
import UIKit
import VettIDApprovals
@testable import VettIDApprovalsUI
@testable import VettIDData
@testable import VettIDUI

/// Requests with deadlines, relative to `now`.
enum Deadlines {
    static let now = Date(timeIntervalSince1970: 1_795_996_800)
    static func sec(_ s: TimeInterval) -> Date { now.addingTimeInterval(s) }

    static func auth(_ id: String, _ exp: Date?, _ purpose: AuthenticationPurpose = .absent) -> PendingApproval {
        .authentication(AuthenticationRequest(
            requestID: id, connectionID: "c-a", context: nil, receivedAt: now, exp: exp, purpose: purpose
        ))
    }

    static func grant(_ id: String, _ exp: Date?) -> PendingApproval {
        .grant(GrantRequest(
            requestID: id, connectionID: "c-k", entries: [], uses: nil, expiresIn: nil, reason: nil, receivedAt: now, exp: exp
        ))
    }
}

/// A time-critical row's "Expires in M:SS" (ANDROID-PLAN §4 "The approvals indicator" 5; IOS-PLAN §4.12).
@MainActor
@Suite struct ApprovalExpiresTests {
    @Test func theLineReadsExpiresInMinutesAndSeconds() {
        #expect(ExpiresLine.text(80) == "Expires in 1:20")
        #expect(ExpiresLine.text(59) == "Expires in 0:59")
        #expect(ExpiresLine.spoken(80) == "Expires in 1 minute, 20 seconds")
        let c = ApprovalCountdown(deadline: Deadlines.now.addingTimeInterval(79.2), urgent: true)
        #expect(ExpiresLine.left(c, Deadlines.now) == 80)
        #expect(ExpiresLine.left(c, Deadlines.now.addingTimeInterval(200)) == 0)
    }

    @Test func aSignInIsNeutralAndOtherKindsUrgent() {
        let c = VettIDColors.light
        #expect(ExpiresLine.color(urgent: true, c) == c.error)
        #expect(ExpiresLine.color(urgent: false, c) == c.onSurface)
    }

    /// The row shows the line for a time-critical entry only: not once expired, not for a quiet one, not without the clock.
    @Test func onlyATimeCriticalRowShowsTheLine() {
        let critical = Deadlines.auth("a", Deadlines.sec(80))
        let signIn = Deadlines.auth("s", Deadlines.sec(80), .signin)
        let quiet = Deadlines.grant("g", Deadlines.sec(900))
        let expired = Deadlines.auth("e", Deadlines.sec(-5))
        func height(_ a: PendingApproval, now: Date?) -> CGFloat {
            let row = ApprovalRow(approval: a, name: "Sam Lee", now: now, onOpen: { _ in })
            return UIHostingController(rootView: row.vettIDTheme(.light)).sizeThatFits(in: CGSize(width: 390, height: 844)).height
        }
        let plain = height(quiet, now: Deadlines.now)
        #expect(height(critical, now: Deadlines.now) > plain)
        #expect(height(signIn, now: Deadlines.now) > plain)
        #expect(height(critical, now: nil) == plain)
        #expect(height(expired, now: Deadlines.now) == plain)
        #expect(ApprovalOrder.countdown(.one(quiet), now: Deadlines.now) == nil)
    }

    /// A batch's row shows its line for a time-critical batch only.
    @Test func aBatchRowShowsTheLineWhileTimeCritical() {
        func height(_ asks: [PendingApproval], now: Date?) -> CGFloat {
            let row = BatchRow(
                key: "b", asks: asks, receivedAt: Deadlines.now, name: "Sam", open: false, now: now, onOpen: { _ in }, onToggle: {}
            )
            return UIHostingController(rootView: row.vettIDTheme(.light)).sizeThatFits(in: CGSize(width: 390, height: 844)).height
        }
        let critical = [Deadlines.auth("a1", Deadlines.sec(80)), Deadlines.grant("g1", Deadlines.sec(600))]
        let quiet = [Deadlines.grant("g2", Deadlines.sec(900)), Deadlines.grant("g3", Deadlines.sec(600))]
        let expired = [Deadlines.auth("e1", Deadlines.sec(-9)), Deadlines.auth("e2", Deadlines.sec(-3))]
        let plain = height(quiet, now: Deadlines.now)
        #expect(height(critical, now: Deadlines.now) > plain)
        #expect(height(critical, now: nil) == plain)
        #expect(height(expired, now: Deadlines.now) == plain)
    }

    /// The screen's clock yields its instants as the pure function does (the schedule never has to be built again).
    @Test func theListClockFollowsTheApprovals() {
        let list = [Deadlines.grant("g", Deadlines.sec(300))]
        let clock = ApprovalsListClock(times: ApprovalsListTimes(list, covered: false))
        let dates = Array(clock.entries(from: Deadlines.now, mode: .normal))
        #expect(dates.count == 122 && dates[1] == Deadlines.sec(180) && dates.last == Deadlines.sec(300))
        let covered = ApprovalsListClock(times: ApprovalsListTimes(list, covered: true))
        #expect(Array(covered.entries(from: Deadlines.now, mode: .normal)) == [Deadlines.now])
    }
}
#endif
