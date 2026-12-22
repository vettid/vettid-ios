import Foundation
import Testing
@testable import VettIDPushWake

/// The access groups the extension names, from its own bundle (PUSH-GATEWAY §10.4, IOS-PLAN §6.9).
@Suite struct WakeGroupsTests {
    @Test func theGroupsComeFromTheExtensionsBundleIDAndTheBuildsPrefix() {
        let g = WakeGroups.from(prefix: "ABCDE12345.", extensionBundleID: "com.vettid.app.staging.NotificationService")
        #expect(g == WakeGroups(appGroup: "group.com.vettid.app.staging", pushKeychain: "ABCDE12345.com.vettid.app.staging.push"))
        let production = WakeGroups.from(prefix: "ABCDE12345.", extensionBundleID: "com.vettid.app.NotificationService")
        #expect(production?.appGroup == "group.com.vettid.app" && production?.pushKeychain == "ABCDE12345.com.vettid.app.push")
    }

    @Test func aPrefixTheBuildDidNotExpandOrAnotherBundleHasNoGroups() {
        #expect(WakeGroups.from(prefix: nil, extensionBundleID: "com.vettid.app.NotificationService") == nil)
        #expect(WakeGroups.from(prefix: "", extensionBundleID: "com.vettid.app.NotificationService") == nil)
        #expect(WakeGroups.from(prefix: "$(AppIdentifierPrefix)", extensionBundleID: "com.vettid.app.NotificationService") == nil)
        #expect(WakeGroups.from(prefix: "ABCDE12345.", extensionBundleID: "com.vettid.app") == nil)
        #expect(WakeGroups.from(prefix: "ABCDE12345.", extensionBundleID: ".NotificationService") == nil)
        #expect(WakeGroups.from(prefix: "ABCDE12345.", extensionBundleID: nil) == nil)
    }
}
