import Foundation
import Testing
@testable import VettIDData

/// The APNs environment from a provisioning profile (synthetic: a CMS-like envelope around an XML property list; no real profile).
@Suite struct PushEnvironmentTests {
    func profile(_ entitlements: String, junk: [UInt8] = [0x30, 0x82, 0xFF, 0x00, 0x80, 0x3C, 0x3F]) -> Data {
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict><key>Name</key><string>Synthetic</string>
        <key>Entitlements</key><dict>\(entitlements)</dict></dict></plist>
        """
        return Data(junk) + Data(plist.utf8) + Data([0x00, 0x06, 0x09, 0x2A, 0xFF, 0xFE])
    }

    @Test func aDevelopmentProfileIsSandbox() {
        #expect(PushEnvironment.of(profile: profile("<key>aps-environment</key><string>development</string>")) == "sandbox")
    }

    @Test func aProductionProfileIsProduction() {
        #expect(PushEnvironment.of(profile: profile("<key>aps-environment</key><string>production</string>")) == "production")
    }

    @Test func noProfileIsProduction() {
        #expect(PushEnvironment.of(profile: nil) == "production", "TestFlight and the App Store embed none")
    }

    @Test func aProfileWithoutTheEntitlementOrThatCannotBeReadIsProduction() {
        #expect(PushEnvironment.of(profile: profile("<key>get-task-allow</key><true/>")) == "production")
        #expect(PushEnvironment.of(profile: Data([0x30, 0x82, 0x01, 0x02])) == "production")
        #expect(PushEnvironment.of(profile: Data("<?xml version=\"1.0\"?><plist><dict>".utf8)) == "production", "no end of the list")
        #expect(PushEnvironment.of(profile: Data()) == "production")
        #expect(PushEnvironment.of(profile: profile("<key>aps-environment</key><integer>1</integer>")) == "production")
    }

    @Test func theEnvironmentOfTheRunningTestBundleIsOneOfTheTwo() {
        #expect(["sandbox", "production"].contains(PushEnvironment.current()))
    }
}
