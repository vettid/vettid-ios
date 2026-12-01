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
