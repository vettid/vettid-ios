import Foundation
import Testing
@testable import VettIDApprovals
@testable import VettIDData

// Fixtures stay on one line each.
// swiftlint:disable line_length

/// The VoiceOver expiry announcements (IOS-PLAN §4.12 "VoiceOver"; ANDROID-PLAN §4 "The approvals indicator" 5, 7, 11): the
/// soonest time-critical entry only, once per entry at 2 minutes and at 1 minute.
@Suite struct ExpiryAnnouncementsTests {
    static let now = OpenApprovalsTests.now
    static func sec(_ s: TimeInterval) -> Date { OpenApprovalsTests.sec(s) }
    static func next(_ list: [PendingApproval], at: TimeInterval = 0, announced: Set<ExpiryAnnouncements.Mark> = []) -> ExpiryAnnouncement? {
        ExpiryAnnouncements.next(list, now: sec(at), announced: announced) { OpenApprovalsTests.names[$0] }
    }

    /// A sign-in challenge: time-critical from arrival (5a), named by its connection.
    static func auth(_ id: String, _ exp: Date?, conn: String = "c-a") -> PendingApproval { OpenApprovalsTests.auth(id, exp, conn: conn) }
    static func mark(_ a: PendingApproval, _ t: Int) -> ExpiryAnnouncements.Mark { .init(key: a.key, threshold: t) }

    @Test func theSoonestTimeCriticalEntryOnly() {
        let soon = Self.auth("soon", Self.sec(100), conn: "c-s")
        let later = Self.auth("later", Self.sec(110), conn: "c-p")
        let a = Self.next([later, soon])
        #expect(a == ExpiryAnnouncement(key: soon.key, threshold: 120, name: "Bank", seconds: 100))
        // The soonest one's announcement being made does not move on to the second.
        #expect(Self.next([later, soon], announced: [Self.mark(soon, 120)]) == nil)
    }

    @Test func oncePerThreshold() {
        let a = Self.auth("a", Self.sec(120))
        let first = Self.next([a])
        #expect(first?.threshold == 120)
        let memory: Set = [first!.mark]
        #expect(Self.next([a], at: 10, announced: memory) == nil)
        #expect(Self.next([a], at: 59, announced: memory) == nil)
    }

    @Test func oneMinuteAfterTwoMinutes() {
        let a = Self.auth("a", Self.sec(120))
        let second = Self.next([a], at: 60, announced: [Self.mark(a, 120)])
        #expect(second == ExpiryAnnouncement(key: a.key, threshold: 60, name: "Alex", seconds: 60))
        #expect(Self.next([a], at: 61, announced: [Self.mark(a, 120), Self.mark(a, 60)]) == nil)
    }

    @Test func anArrivalUnderAThresholdIsAnnouncedOnce() {
        let under60 = Self.auth("u", Self.sec(45))
        let once = Self.next([under60])
        #expect(once == ExpiryAnnouncement(key: under60.key, threshold: 60, name: "Alex", seconds: 45))
        #expect(Self.next([under60], announced: [once!.mark]) == nil, "not again at the 2-minute threshold")
        let between = Self.auth("b", Self.sec(90))
        #expect(Self.next([between])?.threshold == 120, "between 60 and 120 s: the 2-minute one, then the 1-minute one")
        #expect(Self.next([between], at: 30, announced: [Self.mark(between, 120)])?.threshold == 60)
    }

    @Test func notWithoutADeadlineOrWhenNotCritical() {
        #expect(Self.next([Self.auth("n", nil)]) == nil, "critical, but no deadline: the clock alone")
        #expect(Self.next([OpenApprovalsTests.grant("g", Self.sec(500))], at: 0) == nil, "not yet in its last 2 minutes")
        #expect(Self.next([OpenApprovalsTests.grant("g", Self.sec(500))], at: 400)?.threshold == 120, "critical in its last 2 minutes")
        #expect(Self.next([OpenApprovalsTests.incoming(.waiting, exp: Self.sec(60))]) == nil, "an entry not waiting for this member")
    }

    @Test func aTimeCriticalEntryWithNoDeadlineIsNotTheSoonest() {
        let nodeadline = Self.auth("n", nil, conn: "c-s")
        let timed = Self.auth("t", Self.sec(90))
        #expect(Self.next([nodeadline, timed])?.key == timed.key)
    }

    @Test func nothingPastItsDeadline() {
        let a = Self.auth("a", Self.sec(30))
        #expect(Self.next([a], at: 30) == nil)
        #expect(Self.next([a], at: 31) == nil)
        #expect(Self.next([a], at: 29.5)?.seconds == 1)
    }

    @Test func theWindowBoundaries() {
        let a = Self.auth("a", Self.sec(1_000))
        #expect(Self.next([a], at: 880)?.threshold == 120, "120 s left")
        #expect(Self.next([a], at: 879) == nil, "121 s left")
        #expect(Self.next([a], at: 940)?.threshold == 60, "60 s left")
        #expect(Self.next([a], at: 939)?.threshold == 120, "61 s left")
    }

    @Test func anEntryWithoutAVisibleNameIsNotAnnounced() {
        let a = Self.auth("a", Self.sec(60), conn: "x")
        #expect(ExpiryAnnouncements.next([a], now: Self.now, announced: []) { _ in " \u{200B} " } == nil)
    }

    @Test func theClockWakesAtOneMinuteToo() {
        #expect(OpenApprovalRules.changesAt([Self.auth("a", Self.sec(500))]) == [Self.sec(380), Self.sec(440), Self.sec(500)])
    }

    @Test func theGateNeedsTheIndicatorTheShellInFrontAndAnActiveScene() {
        func may(shown: Bool = true, front: Bool = true, covered: Bool = false, call: Bool = false, active: Bool = true) -> Bool {
            ExpiryAnnouncements.mayAnnounce(indicatorShown: shown, shellInFront: front, covered: covered, callScreenShown: call, sceneActive: active)
        }
        #expect(may())
        #expect(!may(shown: false) && !may(front: false) && !may(covered: true) && !may(call: true) && !may(active: false))
    }

    @Test func theSoonestEntryIsTheIndicatorsToo() {
        let list = [Self.auth("soon", Self.sec(100), conn: "c-s"), Self.auth("later", Self.sec(110), conn: "c-p"), Self.auth("none", nil)]
        let soonest = OpenApprovalRules.soonestCritical(list, now: Self.now)
        #expect(soonest?.key == list[0].key)
        #expect(OpenApprovalsTests.of(list).critical?.deadline == soonest?.exp)
        #expect(OpenApprovalRules.soonestCritical([Self.auth("past", Self.sec(-1))], now: Self.now) == nil)
    }
}

// swiftlint:enable line_length
