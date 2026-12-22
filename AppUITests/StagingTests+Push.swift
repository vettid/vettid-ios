import XCTest

/// Apple push on a real phone (PUSH-GATEWAY §5, §6, §11.2; P-1a: no notification extension, so the wake shows the app's own
/// fallback text). `scripts/staging-arrival-test.sh --test testStagingPushWake` starts a member-site sign-in after `ARRIVAL_READY`:
/// the vault then wakes the phone through the gateway, and the wake's `WAKE_FALLBACK` text ("New activity in VettID") shows.
/// Nothing printed or attached holds a token, a code or a payload. The app's "Show in notifications" must be on Names and the
/// phone's Show Previews not Never: with Nothing or Never the app's own notification would read the same as the wake's.
extension StagingTests {
    /// The text of the wake (`WAKE_FALLBACK` in the app's Localizable).
    private static let wakeText = "New activity in VettID"
    /// How long SpringBoard is watched for the wake, from `ARRIVAL_READY`.
    private static let wakeWatch: TimeInterval = 90
    /// How long the app is left in the background before the sign-in starts (not an input).
    private static let suspendSeconds: TimeInterval = 35

    /// Unlock; allow notifications if asked; stay in front with the vault open for `VETTID_STAGING_PUSH_SETTLE` s (default 45) so
    /// that the registration and its challenge push complete; send the app to the background; count the wakes already in the
    /// Notification Center (`PUSH_WAKE_BEFORE`); wait 35 s so that the app is suspended (its background collection ends at 25 s) and
    /// only an Apple push can show anything (`PUSH_SUSPENDED: 35`); `ARRIVAL_READY: yes`; watch SpringBoard for a NEW wake (a
    /// banner, or more in the Notification Center than before) for up to 90 s and print `PUSH_WAKE: shown|none` and
    /// `PUSH_WAKE_AFTER: <s>`. Fails when none shows. Then the app is opened again with the vault left open (not locked).
    @MainActor
    func testStagingPushWake() throws {
        let pin = try Self.pin()
        let password = try Self.input("VETTID_STAGING_PASSWORD")
        let settle = Self.settleSeconds(ProcessInfo.processInfo.environment["VETTID_STAGING_PUSH_SETTLE"])

        let app = launch()
        guard openAtStart(app, pin: pin, password: password) else { return }
        continueAfterFailure = true
        snap(app, "unlocked")
        // The permission is asked once, when the open app is first shown (it may already be answered).
        allowSystemAlert()
        let until = Date().addingTimeInterval(settle)
        while Date() < until {
            let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
            if springboard.alerts.firstMatch.exists { _ = Self.answer(springboard.alerts.firstMatch) }
            Thread.sleep(forTimeInterval: min(5, max(0.1, until.timeIntervalSinceNow)))
        }
        print("PUSH_SETTLED: \(Int(settle))")

        XCUIDevice.shared.press(.home)
        let before = wakesInNotificationCenter()
        print("PUSH_WAKE_BEFORE: \(before)")
        Thread.sleep(forTimeInterval: Self.suspendSeconds)
        print("PUSH_SUSPENDED: \(Int(Self.suspendSeconds))")
        let ready = Date()
        print("ARRIVAL_READY: yes")
        let found = watchForWake(since: ready, before: before)
        print("PUSH_WAKE: \(found ? "shown" : "none")")
        if !found { fail(app, "No notification \"\(Self.wakeText)\" within \(Int(Self.wakeWatch)) s of the sign-in.") }

        // The request is visible in the open app, and the vault stays open.
        app.activate()
        snap(app, "after_wake")
    }

    /// [value] s, 10 to 300; 45 without a readable one.
    static func settleSeconds(_ value: String?) -> TimeInterval {
        guard let value, let s = Int(value), (10...300).contains(s) else { return 45 }
        return TimeInterval(s)
    }

    /// The elements of the Notification Center that carry the wake's text now (the center is opened and closed).
    @MainActor
    private func wakesInNotificationCenter() -> Int {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let top = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0))
        top.press(forDuration: 0.1, thenDragTo: springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8)))
        Thread.sleep(forTimeInterval: 2)
        let count = springboard.descendants(matching: .any).matching(Self.wakeMatch).count
        XCUIDevice.shared.press(.home)
        return count
    }

    private static var wakeMatch: NSPredicate { NSPredicate(format: "label CONTAINS[c] %@", wakeText) }

    /// Whether SpringBoard shows a NEW wake within ``wakeWatch`` s of [start]: a banner (the app is suspended, so any that shows
    /// came after the sign-in), and, late in the watch, more in the Notification Center than [before] (a banner shows only about
    /// 5 s). Prints the seconds from [start] and keeps a screenshot.
    @MainActor
    private func watchForWake(since start: Date, before: Int) -> Bool {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let end = start.addingTimeInterval(Self.wakeWatch)
        var listed = false
        while Date() < end {
            if springboard.descendants(matching: .any).matching(Self.wakeMatch).firstMatch.exists { return found(start) }
            if !listed, Date() > start.addingTimeInterval(Self.wakeWatch * 2 / 3) {
                listed = true
                if wakesInNotificationCenter() > before { return found(start) }
            }
            Thread.sleep(forTimeInterval: 0.5)
        }
        return false
    }

    @MainActor
    private func found(_ start: Date) -> Bool {
        print("PUSH_WAKE_AFTER: \(Int(Date().timeIntervalSince(start).rounded()))")
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "push_wake"
        shot.lifetime = .keepAlways
        add(shot)
        return true
    }
}
