import Foundation
import Testing
@testable import VettID

/// Apple push at the app level (PUSH-GATEWAY §5, §6, §11.2).
struct PushWiringTests {
    /// The token goes to the vault as lowercase hex (VAULT-MESSAGING §14.1).
    @Test func theTokenIsLowercaseHex() {
        #expect(AppDelegate.hex(Data([0x00, 0x0F, 0xAB, 0xFF, 0x10])) == "000fabff10")
        #expect(AppDelegate.hex(Data()) == "")
        let token = AppDelegate.hex(Data((0..<32).map { UInt8(truncatingIfNeeded: $0 * 9) }))
        #expect(token.count == 64 && token == token.lowercased())
    }

    /// The wake's `loc-key` is resolved in the app's main bundle (PUSH-GATEWAY §6).
    @Test func theWakeFallbackTextIsInTheAppsOwnBundle() {
        let bundle = Bundle(for: AppDelegate.self)
        #expect(bundle.localizedString(forKey: "WAKE_FALLBACK", value: "missing", table: nil) == "New activity in VettID")
    }

    /// The challenge push reaches the app without it being in front.
    @Test func theAppReceivesRemoteNotificationsInTheBackground() {
        let modes = Bundle(for: AppDelegate.self).object(forInfoDictionaryKey: "UIBackgroundModes") as? [String]
        #expect(modes?.contains("remote-notification") == true)
    }
}
