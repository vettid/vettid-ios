import Foundation
import Testing
@testable import VettIDCalls

/// (IOS-PLAN §4 "Calls" (C4), difference 1) The camera is asked only when video is first used, and only when it was never asked.
@MainActor
@Suite struct CameraPermissionTests {
    @MainActor
    final class Authorizer: CameraAuthorizer {
        var status: CameraStatus
        let answer: Bool
        private(set) var asked = 0

        init(_ status: CameraStatus, answer: Bool = false) {
            self.status = status
            self.answer = answer
        }

        func request() async -> Bool {
            asked += 1
            return answer
        }
    }

    @Test func aGrantedCameraIsAllowedWithoutAsking() async {
        let a = Authorizer(.granted)
        #expect(await CameraPermission(a).allowed())
        #expect(a.asked == 0)
    }

    @Test func aCameraNeverAskedIsAskedOnceAndTheAnswerCounts() async {
        let yes = Authorizer(.undetermined, answer: true)
        #expect(await CameraPermission(yes).allowed())
        #expect(yes.asked == 1)
        let no = Authorizer(.undetermined, answer: false)
        #expect(await CameraPermission(no).allowed() == false)
        #expect(no.asked == 1)
    }

    @Test func aRefusedOrRestrictedCameraIsNotAskedAgain() async {
        let a = Authorizer(.denied, answer: true)
        #expect(await CameraPermission(a).allowed() == false)
        #expect(a.asked == 0, "iOS asks no more; the call is a voice call")
    }

    #if canImport(AVFoundation)
    @Test func theSystemAuthorizerIsConstructedWithoutAskingAnything() {
        // Reading the status never shows a prompt; the request is reached only through CameraPermission.allowed().
        _ = SystemCameraAuthorizer().status
    }
    #endif
}

/// (ANDROID-PLAN §4 "Video in calls (C4)": the rationale of 0.1.42 before the system's prompt) Our own words come first, only when the
/// camera was never asked.
@MainActor
extension CameraPermissionTests {
    @Test func theRationaleIsShownFirstAndOnlyWhenNeverAsked() async {
        var shown = 0
        let never = Authorizer(.undetermined, answer: true)
        #expect(await CameraPermission(never, explain: { shown += 1; return true }).allowed())
        #expect(shown == 1 && never.asked == 1)
        let granted = Authorizer(.granted)
        let denied = Authorizer(.denied, answer: true)
        #expect(await CameraPermission(granted, explain: { shown += 1; return true }).allowed())
        #expect(await CameraPermission(denied, explain: { shown += 1; return true }).allowed() == false)
        #expect(shown == 1, "never when already determined")
    }

    @Test func notNowOnTheRationaleAsksNothingAndLeavesAVoiceCall() async {
        let a = Authorizer(.undetermined, answer: true)
        #expect(await CameraPermission(a, explain: { false }).allowed() == false)
        #expect(a.asked == 0)
    }

    @Test func theExplainerWaitsForTheMembersAnswer() async {
        let e = CameraExplainer()
        let asked = Task { await e.explain() }
        await Task.yield()
        #expect(e.asking)
        e.allow()
        #expect(await asked.value && !e.asking)
        let second = Task { await e.explain() }
        await Task.yield()
        e.notNow()
        #expect(await second.value == false && !e.asking)
        e.allow()
        e.notNow()
    }

    @Test func theRationaleIsThePlansTextCharacterForCharacter() {
        #expect(
            CallStrings.cameraRationale
                == "To show your face in a call, VettID needs the camera. " + "It's used only while you're in a video call."
        )
    }
}
