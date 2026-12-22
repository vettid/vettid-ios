import XCTest

/// Apple push on a real phone (PUSH-GATEWAY §5, §6, §11.2; P-1a: no notification extension, so the wake shows the app's own
/// fallback text). `scripts/staging-arrival-test.sh --test testStagingPushWake` starts a member-site sign-in after `ARRIVAL_READY`:
/// the vault then wakes the phone through the gateway, and the wake's `WAKE_FALLBACK` text ("New activity in VettID") shows.
/// Nothing printed or attached holds a token, a code or a payload.
extension StagingTests {
    /// The text of the wake (`WAKE_FALLBACK` in the app's Localizable).
    private static let wakeText = "New activity in VettID"
    /// How long SpringBoard is watched for the wake, from `ARRIVAL_READY`.
    private static let wakeWatch: TimeInterval = 90

    /// Unlock; allow notifications if asked; stay in front with the vault open for `VETTID_STAGING_PUSH_SETTLE` s (default 45) so
    /// that the registration and its challenge push complete; send the app to the background; `ARRIVAL_READY: yes`; watch
    /// SpringBoard for the wake for up to 90 s and print `PUSH_WAKE: shown|none` and `PUSH_WAKE_AFTER: <s>`. Fails when none shows.
    /// Then the app is opened again with the vault left open (not locked).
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
        let ready = Date()
        print("ARRIVAL_READY: yes")
        let found = watchForWake(since: ready)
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

    /// Whether SpringBoard shows the wake within ``wakeWatch`` s of [start]: its banner while it shows, and, near the end, the
    /// Notification Center's list (a banner shows only about 5 s). Prints the seconds from [start] and keeps a screenshot.
    @MainActor
    private func watchForWake(since start: Date) -> Bool {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let match = NSPredicate(format: "label CONTAINS[c] %@", Self.wakeText)
        let end = start.addingTimeInterval(Self.wakeWatch)
        var listed = false
        while Date() < end {
            if springboard.descendants(matching: .any).matching(match).firstMatch.exists { return found(start) }
            // Late in the watch: once, the Notification Center (a pull down from the top), in case the banner was missed.
            if !listed, Date() > start.addingTimeInterval(Self.wakeWatch * 2 / 3) {
                listed = true
                let top = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0))
                top.press(forDuration: 0.1, thenDragTo: springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8)))
                let seen = springboard.descendants(matching: .any).matching(match).firstMatch.waitForExistence(timeout: 3)
                if seen { return found(start) }
                XCUIDevice.shared.press(.home)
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
