#if os(iOS)
import SwiftUI
import Testing
@testable import VettIDOnboardingUI

/// The unlock route tells its model the screen is shown only while it is on screen and the app is active.
@Suite struct UnlockShownTests {
    @Test func shownOnlyOnScreenAndActive() {
        #expect(UnlockFlow.shown(appeared: true, phase: .active))
        #expect(!UnlockFlow.shown(appeared: true, phase: .inactive))
        #expect(!UnlockFlow.shown(appeared: true, phase: .background))
        #expect(!UnlockFlow.shown(appeared: false, phase: .active))
    }
}
#endif
