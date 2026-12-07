import XCTest

/// The approvals indicator on a real phone (IOS-PLAN §4.12): a member-site sign-in started while the app is open and
/// unlocked on another screen than Approvals. `scripts/staging-arrival-test.sh` starts the sign-in after `ARRIVAL_READY`.
extension StagingTests {
    /// Unlock; `ARRIVAL_READY`; the banner (its text, View, how long it shows); the indicator; Approvals (the rows'
    /// order and the countdown); with `VETTID_STAGING_ARRIVAL_VIEW=1` View is tapped instead of waiting the banner out.
    /// Then waits for the request to expire (`VETTID_STAGING_WAIT`, 330 s) and reads the indicator again. Screenshots
    /// are kept in the result bundle. Then the vault is locked.
    @MainActor
    func testStagingApprovalsArrival() throws {
        let pin = try Self.pin()
        let password = try Self.input("VETTID_STAGING_PASSWORD")
        let viewMode = ProcessInfo.processInfo.environment["VETTID_STAGING_ARRIVAL_VIEW"] == "1"
        let expiry = try Self.wait(330)

        let app = launch()
        guard openAtStart(app, pin: pin, password: password) else { return }
        continueAfterFailure = true
        snap(app, "unlocked")
        print("ARRIVAL_INDICATOR_BEFORE: \(indicatorState(app))")
        print("ARRIVAL_READY: yes")

        let banner = app.descendants(matching: .any).matching(identifier: "arrival_banner").firstMatch
        arrivalBanner(app, banner: banner, viewMode: viewMode)
        arrivalApprovals(app, banner: banner)

        // Leave it undecided: wait for it to expire, then the indicator again.
        let gone = waitUntil(timeout: expiry) { indicatorState(app) == "none" }
        print("ARRIVAL_AFTER_EXPIRY: \(gone ? "cleared" : "still_shown")")
        snap(app, "after_expiry")
        lock(app)
    }

    /// The banner: its text and View, the indicator beside it, then View tapped (`viewMode`) or the banner waited out.
    @MainActor
    private func arrivalBanner(_ app: XCUIApplication, banner: XCUIElement, viewMode: Bool) {
        let shownAt = Date()
        let appeared = banner.waitForExistence(timeout: 180)
        print("ARRIVAL_BANNER: \(appeared ? "shown" : "none")")
        if appeared {
            snap(app, "banner")
            let texts = banner.descendants(matching: .staticText).allElementsBoundByIndex.map(\.label)
            let label = ([banner.label] + texts).joined(separator: " | ")
            print("ARRIVAL_BANNER_TEXT: \(label.contains("Sign in to ") ? "sign_in" : "other")")
            print("ARRIVAL_BANNER_VIEW: \(app.buttons["View"].exists ? "yes" : "no")")
            print("ARRIVAL_INDICATOR_WITH_BANNER: \(indicatorState(app))")
            if viewMode {
                let view = app.buttons["View"].firstMatch
                _ = waitUntil(timeout: 3) { view.exists && view.isEnabled }
                Thread.sleep(forTimeInterval: 1.2) // the banner takes no tap for its first second
                tap(view)
                let opened = waitForAny(app, ["approval_detail"], timeout: 15) != nil
                let title = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Sign in to '")).firstMatch.exists
                print("ARRIVAL_VIEW: \(opened ? (title ? "opened_sign_in" : "opened_other") : "not_opened")")
                print("ARRIVAL_BANNER_AFTER_VIEW: \(banner.exists ? "still" : "gone")")
                snap(app, "after_view")
                if app.buttons["top_bar_back"].exists { tap(app.buttons["top_bar_back"].firstMatch) }
            } else {
                _ = waitUntil(timeout: 60) { !banner.exists }
                print("ARRIVAL_BANNER_SECONDS: \(Int(Date().timeIntervalSince(shownAt).rounded()))")
            }
        }
        print("ARRIVAL_INDICATOR: \(indicatorState(app))")
        snap(app, "indicator")
    }

    /// Approvals: the rows, the first one, the countdown in both forms; then back to Messages.
    @MainActor
    private func arrivalApprovals(_ app: XCUIApplication, banner: XCUIElement) {
        if openFromDrawer(app, item: "drawer_approvals", screen: "approvals_screen", what: "Approvals") {
            Thread.sleep(forTimeInterval: 2)
            snap(app, "approvals")
            if let root = try? app.snapshot() {
                let rows = ordered(under: root).filter {
                    $0.identifier.hasPrefix("approval_") && !$0.identifier.hasPrefix("approval_batch_toggle_")
                        && !$0.identifier.hasPrefix("approval_expires")
                }
                print("ARRIVAL_ROWS: \(rows.count)")
                let first = rows.first.map { Self.plain($0.label).hasPrefix("Sign in to ") } ?? false
                print("ARRIVAL_ROW_FIRST: \(first ? "sign_in" : rows.isEmpty ? "none" : "other")")
            }
            let shortForm = app.staticTexts.matching(NSPredicate(format: "label MATCHES 'Expires in [0-9]{1,2}:[0-9]{2}'")).firstMatch
            let spoken = app.descendants(matching: .any).matching(NSPredicate(
                format: "identifier BEGINSWITH 'approval_expires'"
            )).firstMatch
            print("ARRIVAL_ROW_EXPIRES: \(shortForm.exists ? Self.countdown(shortForm.label) : "none")")
            print("ARRIVAL_ROW_EXPIRES_SPOKEN: \(spoken.exists && spoken.label.contains(" minute") ? "minutes_seconds" : "none")")
            print("ARRIVAL_BANNER_ON_APPROVALS: \(banner.exists ? "shown" : "none")")
            print("ARRIVAL_INDICATOR_ON_APPROVALS: \(indicatorState(app))")
            _ = openFromDrawer(app, item: "drawer_messages", screen: "messages_screen", what: "Messages")
        }
    }

    /// `pill:<m:ss>`, `pill_urgent:<m:ss>`, `bell` (with a count), `bell_clock`, or `none`.
    @MainActor
    private func indicatorState(_ app: XCUIApplication) -> String {
        let any = app.descendants(matching: .any)
        for id in ["approvals_pill_urgent", "approvals_pill"] where any[id].firstMatch.exists {
            let time = any["approvals_pill_time"].firstMatch
            return "\(id.replacingOccurrences(of: "approvals_", with: "")):\(time.exists ? Self.countdown(time.label) : "notime")"
        }
        if any["approvals_clock_badge_urgent"].firstMatch.exists || any["approvals_clock_badge"].firstMatch.exists {
            return "bell_clock"
        }
        if any["top_bar_approvals"].firstMatch.exists { return any["approvals_badge"].firstMatch.exists ? "bell" : "bell_plain" }
        return "none"
    }

    /// The first m:ss in [label], or `nomatch`.
    static func countdown(_ label: String) -> String {
        guard let r = label.range(of: "[0-9]{1,2}:[0-9]{2}", options: .regularExpression) else { return "nomatch" }
        return String(label[r])
    }
}
