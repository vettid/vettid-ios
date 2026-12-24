import XCTest

/// Apple push on a real phone (PUSH-GATEWAY §5, §6, §11.2; P-1a: no notification extension, so the wake shows the app's own
/// fallback text, or the extension's content). `scripts/staging-arrival-test.sh --test testStagingPushWake` starts a member-site sign-in after `ARRIVAL_READY`:
/// the vault then wakes the phone through the gateway, and the wake's `WAKE_FALLBACK` text ("New activity in VettID") shows.
/// Nothing printed holds a token, a code, a payload or a notification's text, and a picture of the notification is attached only
/// when the result bundle is kept (`--keep-result`). The app's "Show in notifications" must be on Names and the
/// phone's Show Previews not Never: with Nothing or Never the app's own notification would read the same as the wake's. The
/// phone's Auto-Lock must be Never and the phone unlocked: a banner counts only when it is on screen (hittable), not as a
/// lock-screen list entry. The Notification Center look late in the watch is best-effort (grouping or history can hide a real
/// wake): it can give a false fail, never a false pass.
extension StagingTests {
    /// The text of the wake (`WAKE_FALLBACK` in the app's Localizable).
    private static let wakeText = "New activity in VettID"
    /// How long SpringBoard is watched for the wake, from `ARRIVAL_READY`.
    private static let wakeWatch: TimeInterval = 90
    /// How long the app is left in the background before the sign-in starts (not an input).
    private static let suspendSeconds: TimeInterval = 35

    /// Unlock; allow notifications if asked; stay in front with the vault open for `VETTID_STAGING_PUSH_SETTLE` s (default 45) so
    /// that the registration and its challenge push complete; send the app to the background; wait 35 s so that the app is suspended
    /// (its background collection ends at 25 s) and only an Apple push can show anything (`PUSH_SUSPENDED: 35`); require that no
    /// wake is showing (else `PUSH_WAKE: inconclusive`, and no sign-in starts); count the wakes in the Notification Center
    /// (`PUSH_WAKE_BEFORE`); `ARRIVAL_READY: yes`; watch SpringBoard for a NEW wake (a
    /// banner, or more in the Notification Center than before) for up to 90 s and print `PUSH_WAKE: shown|none` and
    /// `PUSH_WAKE_AFTER: <s>`, then `PUSH_WAKE_FORM: fallback|content` (the wake's fallback text, or the extension's content). Fails when none shows. Then the app is opened again with the vault left open (not locked).
    /// A sign-in within 10 minutes of the previous one, or past 10 a day, wakes nothing (VAULT-MESSAGING §10.4.1, §14.2); the script guards against both.
    @MainActor
    func testStagingPushWake() throws {
        let pin = try Self.pin()
        let password = try Self.input("VETTID_STAGING_PASSWORD")
        let settle = Self.settleSeconds(ProcessInfo.processInfo.environment["VETTID_STAGING_PUSH_SETTLE"])

        let app = launch()
        guard openAtStart(app, pin: pin, password: password) else { return }
        continueAfterFailure = true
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
        Thread.sleep(forTimeInterval: Self.suspendSeconds)
        print("PUSH_SUSPENDED: \(Int(Self.suspendSeconds))")
        // A wake banner still showing from before would pass for the new one: the run is then inconclusive, and no sign-in starts
        // (the script starts it only at ARRIVAL_READY).
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let clear = waitUntil(timeout: 10) { !springboard.descendants(matching: .any).matching(Self.wakeMatch).firstMatch.exists }
        guard clear else {
            print("PUSH_WAKE: inconclusive")
            fail(app, "A notification \"\(Self.wakeText)\" was already showing before the sign-in.", onlyInFront: true)
            app.activate()
            return
        }
        let before = wakesInNotificationCenter().count
        print("PUSH_WAKE_BEFORE: \(before)")
        let ready = Date()
        print("ARRIVAL_READY: yes")
        let found = watchForWake(since: ready, before: before)
        print("PUSH_WAKE: \(found ? "shown" : "none")")
        if !found { fail(app, "No notification \"\(Self.wakeText)\" within \(Int(Self.wakeWatch)) s of the sign-in.", onlyInFront: true) }

        // The request is visible in the open app, and the vault stays open.
        app.activate()
    }

    /// [value] s, 10 to 300; 45 without a readable one.
    static func settleSeconds(_ value: String?) -> TimeInterval {
        guard let value, let s = Int(value), (10...300).contains(s) else { return 45 }
        return TimeInterval(s)
    }

    /// The elements of the Notification Center that carry the wake's text now (the center is opened and closed).
    @MainActor
    private func wakesInNotificationCenter(screenshotIfMoreThan limit: Int? = nil) -> (count: Int, label: String) {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let top = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0))
        top.press(forDuration: 0.1, thenDragTo: springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8)))
        Thread.sleep(forTimeInterval: 2)
        let matches = springboard.descendants(matching: .any).matching(Self.wakeMatch)
        let count = matches.count
        // The newest is the first listed; only its label is judged, and it is never printed.
        let label = count > 0 ? matches.firstMatch.label : ""
        if let limit, count > limit, Self.keepsResult { attachScreenshot(of: matches.firstMatch) }
        XCUIDevice.shared.press(.home)
        return (count, label)
    }

    /// Any VettID notification: the wake's own fallback, or what the notification service extension makes of it. The app is suspended
    /// when it is watched for, so any that shows is the wake's.
    private static var wakeMatch: NSPredicate {
        // A notification's banner or its entry in the Notification Center, not the app's icon or any text or button whose label holds
        // the app's name: an `other` or a `cell` on earlier iOS; on iOS 27.3 the notification's own view, `NotificationShortLookView`
        // (its `ListCell` and `ShortLook.Platter.Content.Seamless` buttons and its title text also hold the name, and are not counted).
        NSPredicate(
            format: "label CONTAINS[c] %@ AND (identifier == %@ OR elementType == %d OR elementType == %d)", appName, shortLook,
            XCUIElement.ElementType.other.rawValue, XCUIElement.ElementType.cell.rawValue
        )
    }
    /// The app's name, as the notification's label starts with it.
    private static let appName = "VettID"
    /// SpringBoard's identifier of a notification's view on iOS 27.3 (seen in the Notification Center; the banner is matched the same way).
    private static let shortLook = "NotificationShortLookView"
    /// Whether [label] is the wake's fallback text (the title or the body), and not the extension's content.
    static func isFallback(_ label: String) -> Bool { label.localizedCaseInsensitiveContains(wakeText) }

    /// Whether the app keeps the result bundle (a picture of the notification is attached only then).
    private static var keepsResult: Bool { ProcessInfo.processInfo.environment["VETTID_STAGING_KEEP_RESULT"] == "1" }

    /// Whether SpringBoard shows a NEW wake within ``wakeWatch`` s of [start]: a banner (the app is suspended, so any that shows
    /// came after the sign-in), and, late in the watch, more in the Notification Center than [before] (a banner shows only about
    /// 5 s). Prints the seconds from [start] and keeps a screenshot.
    @MainActor
    private func watchForWake(since start: Date, before: Int) -> Bool {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let end = start.addingTimeInterval(Self.wakeWatch)
        var listed = false
        while Date() < end {
            // A banner is on screen (hittable); a lock-screen list entry is not one.
            let banner = springboard.descendants(matching: .any).matching(Self.wakeMatch).firstMatch
            if banner.exists, banner.isHittable { return found(start, banner) }
            if !listed, Date() > start.addingTimeInterval(Self.wakeWatch * 2 / 3) {
                listed = true
                let counted = wakesInNotificationCenter(screenshotIfMoreThan: before)
                if counted.count > before { return found(start, label: counted.label) }
            }
            Thread.sleep(forTimeInterval: 0.5)
        }
        return false
    }

    /// [shown]: the element that shows the wake (a banner), its picture kept only with the result bundle; [listed]: the label of the
    /// Notification Center's newest entry, judged and never printed.
    @MainActor
    private func found(_ start: Date, _ shown: XCUIElement? = nil, label listed: String = "") -> Bool {
        print("PUSH_WAKE_AFTER: \(Int(Date().timeIntervalSince(start).rounded()))")
        // Only the form is printed, never the text.
        let label = shown?.label ?? listed
        print("PUSH_WAKE_FORM: \(Self.isFallback(label) ? "fallback" : "content")")
        if let shown, Self.keepsResult { attachScreenshot(of: shown) }
        return true
    }

    /// The picture of the wake's own element only (never the whole screen, which may show the phone's other notifications or
    /// the app), kept for the run's result bundle.
    @MainActor
    private func attachScreenshot(of element: XCUIElement) {
        let shot = XCTAttachment(screenshot: element.screenshot())
        shot.name = "push_wake"
        shot.lifetime = .keepAlways
        add(shot)
    }
}
