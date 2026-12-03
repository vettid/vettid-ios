import Foundation
import Testing
@testable import VettIDApprovalsUI
@testable import VettIDData
@testable import VettIDApprovals

// Fixtures stay on one line each.
// swiftlint:disable line_length

/// What an access-session request says (vettid-android `approvals_session_*` and `approvals_duration_*`): its title, row line,
/// lengths and the answer, in the same words; free of SwiftUI, so they run on any platform.
@Suite struct SessionTextsTests {
    func request(role: String = "agent", seconds: Int? = 3_600) -> DeviceRequest {
        DeviceRequest(type: "device.session.pending", id: "s1", deviceName: "Laptop", role: role, requestType: nil, receivedAt: Samples.t0, exp: nil, deviceID: "dev1", seconds: seconds)
    }

    @Test func theTextsAreAndroids() {
        #expect(ApprovalsStrings.sessionTitle("Bot") == "Bot asks for access")
        #expect(ApprovalsStrings.sessionAllowFor("Bot") == "Allow Bot to act for you for:")
        #expect(ApprovalsStrings.sessionAgentNote == "It can use only the permissions you gave it.")
        #expect(ApprovalsStrings.sessionAllow == "Allow" && ApprovalsStrings.sessionAllowedPlain == "Access allowed")
        #expect(ApprovalsStrings.sessionAllowed("3:00 PM") == "Access allowed until 3:00 PM")
        #expect(ApprovalsStrings.sessionFor("Agent", "1 hour") == "Agent · for 1 hour")
    }

    @Test func theLengthsAreSaidAsAndroidSaysThem() {
        #expect(ApprovalTexts.sessionLength(900) == "15 minutes" && ApprovalTexts.sessionLength(60) == "1 minute")
        #expect(ApprovalTexts.sessionLength(3_600) == "1 hour" && ApprovalTexts.sessionLength(14_400) == "4 hours")
        #expect(ApprovalTexts.sessionLength(86_400) == "24 hours" && ApprovalTexts.sessionLength(5_400) == "90 minutes")
        #expect(ApprovalTexts.sessionLength(45) == "1 minute" && ApprovalTexts.sessionLength(930) == "15 minutes")
    }

    @Test func theTitleAndTheRowSayWhoAsksAndForHowLong() {
        let a = PendingApproval.device(request())
        #expect(ApprovalTexts.title(a) == "\u{2068}Laptop\u{2069} asks for access")
        #expect(ApprovalTexts.body(a, name: nil) == nil, "its choices follow the title")
        #expect(ApprovalTexts.approveLabel(a) == "Allow")
        #expect(ApprovalTexts.sessionSupporting(request(), now: Samples.t0) == "Agent · for 1 hour")
        #expect(ApprovalTexts.sessionSupporting(request(seconds: 899), now: Samples.t0) == "Agent · for 14 minutes")
        #expect(ApprovalTexts.sessionSupporting(request(seconds: 930), now: Samples.t0) == "Agent · for 15 minutes")
        #expect(ApprovalTexts.sessionSupporting(request(seconds: 30), now: Samples.t0) == "Agent · for 1 minute")
        #expect(ApprovalTexts.sessionSupporting(request(role: "desktop", seconds: nil), now: Samples.t0) == "Desktop")
        #expect(ApprovalTexts.sessionSupporting(request(seconds: 86_400), now: Samples.t0) == "Agent · for 24 hours")
        #expect(ApprovalTexts.sessionSupporting(request(seconds: 99_960), now: Samples.t0) == "Agent", "over 24 hours: no length")
        #expect(ApprovalTexts.sessionSupporting(request(seconds: 0), now: Samples.t0) == "Agent", "0 seconds: no length")
        var waiting = request()
        waiting.exp = Samples.t0.addingTimeInterval(8 * 60 + 30)
        #expect(ApprovalTexts.sessionSupporting(waiting, now: Samples.t0) == "Agent · for 1 hour · Waiting for 8 more minutes")
    }

    @Test func theAnswerSaysUntilWhenOrPlainly() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC") ?? .current
        cal.locale = Locale(identifier: "en_US")
        let now = Date(timeIntervalSince1970: 1_791_115_200)
        let sameDay = ApprovalTexts.outcome(.allowed(until: now.addingTimeInterval(600)), who: "x", now: now, calendar: cal)
        #expect(sameDay.hasPrefix("Access allowed until "))
        let later = ApprovalTexts.untilText(now.addingTimeInterval(3 * 86_400), now: now, calendar: cal)
        let sameDayText = ApprovalTexts.untilText(now.addingTimeInterval(600), now: now, calendar: cal)
        #expect(later.count > sameDayText.count, "another day says the date as well")
        #expect(ApprovalTexts.outcome(.allowed(until: nil), who: "x") == "Access allowed")
    }

    /// The decline-only line is gone: no current request, new or renewal, is told it can only decline.
    @Test func noRequestIsToldItCanOnlyDecline() {
        let missing = "\u{0}missing"
        #expect(ApprovalsStrings.bundle.localizedString(forKey: "approvals_device_v1", value: missing, table: nil) == missing)
        for r in [request(), request(role: "desktop", seconds: nil)] {
            let a = PendingApproval.device(r)
            let said = [ApprovalTexts.title(a), ApprovalTexts.body(a, name: nil) ?? "", ApprovalTexts.sessionSupporting(r, now: Samples.t0)]
            #expect(!said.contains { $0.contains("only decline") })
        }
    }
}

// swiftlint:enable line_length
