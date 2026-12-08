import XCTest

/// The approvals indicator on a real phone (IOS-PLAN §4.12): a member-site sign-in started while the app is open and
/// unlocked on another screen than Approvals. `scripts/staging-arrival-test.sh` starts the sign-in after `ARRIVAL_READY`.
extension StagingTests {
    /// Unlock; `ARRIVAL_READY`; the banner (its text, View, how long it shows); the indicator; Approvals, opened by
    /// tapping the indicator (the rows and the countdown); with `VETTID_STAGING_ARRIVAL_VIEW=1` View is tapped instead of
    /// waiting the banner out. Then the request is left to expire (up to 330 s) and the indicator must clear. Fails on
    /// any step that is not as the spec says. The times are read from the accessibility labels (the pill's time, or
    /// the pill's spoken label; the row's "Expires in" line, or the row's combined label); the visual m:ss, the badges
    /// and the layout are checked only in the screenshots, which are kept in the result bundle. Then the vault is locked.
    @MainActor
    func testStagingApprovalsArrival() throws {
        let pin = try Self.pin()
        let password = try Self.input("VETTID_STAGING_PASSWORD")
        let viewMode = ProcessInfo.processInfo.environment["VETTID_STAGING_ARRIVAL_VIEW"] == "1"

        let app = launch()
        guard openAtStart(app, pin: pin, password: password) else { return }
        continueAfterFailure = true
        snap(app, "unlocked")
        print("ARRIVAL_INDICATOR_BEFORE: \(Self.kind(indicatorState(app)))")
        print("ARRIVAL_READY: yes")

        let banner = app.descendants(matching: .any).matching(identifier: "arrival_banner").firstMatch
        var ends: Date?
        if arrivalBanner(app, banner: banner, viewMode: viewMode) {
            ends = arrivalApprovals(app, banner: banner)
        }

        // Left undecided: it expires, and the indicator clears on Messages, not before the countdown's end (a hidden
        // indicator, on another screen or under a gate, would read the same).
        let gone = waitUntil(timeout: 330) { indicatorState(app) == "none" }
        let early = ends.map { Date() < $0.addingTimeInterval(-5) }
        let any = app.descendants(matching: .any)
        let onMessages = any["messages_screen"].exists && !any["owner_check"].exists && !any["messages_held"].exists
        let state = !gone ? "still_shown" : early == nil ? "cleared_untimed" : early == true ? "cleared_early"
            : onMessages ? "cleared" : "cleared_elsewhere"
        print("ARRIVAL_AFTER_EXPIRY: \(state)")
        snap(app, "after_expiry")
        if state != "cleared" { fail(app, "After the expiry the indicator is not cleared as it should be: \(state).") }
        lock(app)
    }

    /// The banner: its text and View, the indicator beside it, then View tapped (`viewMode`) or the banner waited out.
    /// False when no banner came (the rest is skipped; the expiry is still waited for).
    @MainActor
    private func arrivalBanner(_ app: XCUIApplication, banner: XCUIElement, viewMode: Bool) -> Bool {
        let appeared = banner.waitForExistence(timeout: 180)
        let shownAt = Date()
        print("ARRIVAL_BANNER: \(appeared ? "shown" : "none")")
        guard appeared else {
            fail(app, "No banner within 3 minutes of the sign-in.")
            return false
        }
        // With View, the tap comes about a second after the banner appears, before anything slower: the app's local
        // notification for the same request (IOS-PLAN §4.12, before phase P) lands over the banner a few seconds in and
        // covers View, and XCUITest waits for it to leave before an element tap, which puts the tap at the banner's own
        // close. So one snapshot of the app gives the banner's texts and View's place, and View is tapped by its place.
        let tree = try? app.snapshot()
        let all = tree.map { ordered(under: $0) } ?? []
        let bannerNode = all.first { $0.identifier == "arrival_banner" }
        let labels = bannerNode.map { ordered(under: $0).map(\.label) } ?? [banner.label]
        let signIn = labels.contains { $0.contains("Sign in to ") }
        let viewNode = all.first { $0.elementType == .button && $0.label == "View" }
        let hasView = viewNode != nil
        if viewMode {
            let wait = 1.0 - Date().timeIntervalSince(shownAt) // the banner takes no tap for its first second
            if wait > 0 { Thread.sleep(forTimeInterval: wait) }
            if let frame = viewNode?.frame {
                let origin = app.coordinate(withNormalizedOffset: .zero)
                origin.withOffset(CGVector(dx: frame.midX, dy: frame.midY)).tap()
            }
            print("ARRIVAL_VIEW_TAPPED_AT: \(hasView ? String(format: "%.1f", Date().timeIntervalSince(shownAt)) : "none")")
        } else {
            snap(app, "banner")
        }
        print("ARRIVAL_BANNER_TEXT: \(signIn ? "sign_in" : "other")")
        print("ARRIVAL_BANNER_VIEW: \(hasView ? "yes" : "no")")
        if !signIn { fail(app, "The banner does not read \"Sign in to …?\".") }
        if !hasView { fail(app, "The banner has no View.") }
        if viewMode {
            arrivalViewOpened(app, banner: banner)
        } else {
            expectPendingPill(app, "ARRIVAL_INDICATOR_WITH_BANNER")
            let left = waitUntil(timeout: 60) { !banner.exists }
            let seconds = Int(Date().timeIntervalSince(shownAt).rounded())
            print("ARRIVAL_BANNER_SECONDS: \(left ? String(seconds) : "stayed")")
            if !left || seconds < 8 || seconds > 13 { fail(app, "The banner showed for \(left ? "\(seconds) s" : "over 60 s"), not 10 s.") }
        }
        expectPendingPill(app, "ARRIVAL_INDICATOR")
        snap(app, "indicator")
        return true
    }

    /// After View: the sign-in request opens and the banner is gone; then back.
    @MainActor
    private func arrivalViewOpened(_ app: XCUIApplication, banner: XCUIElement) {
        let opened = waitForAny(app, ["approval_detail"], timeout: 15) != nil
        let title = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Sign in to '")).firstMatch.exists
        let state = opened ? (title ? "opened_sign_in" : "opened_other") : "not_opened"
        print("ARRIVAL_VIEW: \(state)")
        print("ARRIVAL_BANNER_AFTER_VIEW: \(banner.exists ? "still" : "gone")")
        snap(app, "after_view")
        if state != "opened_sign_in" { fail(app, "View did not open the sign-in request: \(state).") }
        if banner.exists { fail(app, "The banner stayed after View.") }
        if app.buttons["top_bar_back"].exists { tap(app.buttons["top_bar_back"].firstMatch) }
    }

    /// Approvals, opened by tapping the indicator: the rows, the first one and its countdown; then back to Messages,
    /// where the pill must still show. Returns when the request expires, from the countdown (nil without one).
    @MainActor
    private func arrivalApprovals(_ app: XCUIApplication, banner: XCUIElement) -> Date? {
        let pill = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'approvals_pill'")).firstMatch
        if pill.exists { tap(pill) }
        let opened = waitForAny(app, ["approvals_screen"], timeout: 10) != nil
        print("ARRIVAL_INDICATOR_TAP: \(opened ? "approvals" : "nothing")")
        if !opened {
            fail(app, "Tapping the indicator did not open Approvals.")
            guard openFromDrawer(app, item: "drawer_approvals", screen: "approvals_screen", what: "Approvals") else { return nil }
        }
        Thread.sleep(forTimeInterval: 2)
        snap(app, "approvals")
        // The undecided rows (`approval_<key>`): a batch's toggle and its countdown line are not rows.
        let rows = (try? app.snapshot()).map { root in
            ordered(under: root).filter {
                $0.identifier.hasPrefix("approval_") && !$0.identifier.hasPrefix("approval_batch_toggle_")
                    && !$0.identifier.hasPrefix("approval_expires")
            }
        } ?? []
        let first = rows.first.map { Self.plain($0.label) } ?? ""
        print("ARRIVAL_ROWS: \(rows.count)")
        print("ARRIVAL_ROW_FIRST: \(first.hasPrefix("Sign in to ") ? "sign_in" : rows.isEmpty ? "none" : "other")")
        if !first.hasPrefix("Sign in to ") { fail(app, "The first row is not the sign-in.") }
        // The countdown: its own element (`approval_expires`, `approval_expires_urgent` when urgent) when the tree
        // shows it, else a text reading "Expires in", else the row's combined label.
        let readAt = Date()
        let own = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'approval_expires'")).firstMatch
        let line = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Expires in '")).firstMatch
        let expires = Self.countdown(own.exists ? own.label : line.exists ? line.label : first)
        print("ARRIVAL_ROW_EXPIRES: \(expires)")
        print("ARRIVAL_ROW_EXPIRES_FROM: \(own.exists ? "own" : line.exists ? "line" : "row")")
        if expires == "nomatch" { fail(app, "The sign-in row has no \"Expires in\" countdown.") }
        if own.exists && own.identifier == "approval_expires_urgent" { fail(app, "The sign-in's countdown is shown as urgent.") }
        print("ARRIVAL_BANNER_ON_APPROVALS: \(banner.exists ? "shown" : "none")")
        if banner.exists { fail(app, "The banner shows on Approvals.") }
        _ = openFromDrawer(app, item: "drawer_messages", screen: "messages_screen", what: "Messages")
        expectPendingPill(app, "ARRIVAL_INDICATOR_BACK")
        return Self.seconds(expires).map { readAt.addingTimeInterval(TimeInterval($0)) }
    }

    /// Prints the indicator under [key] and fails unless it is the neutral pill with a time (a sign-in is not urgent).
    @MainActor
    private func expectPendingPill(_ app: XCUIApplication, _ key: String) {
        let state = indicatorState(app)
        print("\(key): \(state)")
        if !state.hasPrefix("pill:") || state.hasSuffix(":nomatch") {
            fail(app, "The indicator is \(state), not the pill with its time.")
        }
    }

    /// `pill:<m:ss>`, `pill_urgent:<m:ss>` (`:nomatch` without a readable time), `bell`, or `none`. The time is read
    /// from `approvals_pill_time` when the tree shows it, else from the pill's own label.
    @MainActor
    private func indicatorState(_ app: XCUIApplication) -> String {
        let any = app.descendants(matching: .any)
        for id in ["approvals_pill_urgent", "approvals_pill"] where any[id].firstMatch.exists {
            let time = any["approvals_pill_time"].firstMatch
            let label = time.exists ? time.label : any[id].firstMatch.label
            return "\(id.replacingOccurrences(of: "approvals_", with: "")):\(Self.countdown(label))"
        }
        return any["top_bar_approvals"].firstMatch.exists ? "bell" : "none"
    }

    /// The seconds of an m:ss, nil for `nomatch`.
    static func seconds(_ mss: String) -> Int? {
        let p = mss.split(separator: ":").compactMap { Int($0) }
        return p.count == 2 ? p[0] * 60 + p[1] : nil
    }

    /// `pill`, `pill_urgent`, `bell` or `none`: the state without its time.
    static func kind(_ state: String) -> String { String(state.split(separator: ":").first ?? "none") }

    /// The time in [label] as m:ss: "4:36", or the spoken "4 minutes, 36 seconds" (and "1 minute", "36 seconds");
    /// `nomatch` when there is none.
    static func countdown(_ label: String) -> String {
        if let r = label.range(of: "[0-9]{1,2}:[0-9]{2}", options: .regularExpression) { return String(label[r]) }
        func number(_ unit: String) -> Int? {
            guard let r = label.range(of: "[0-9]+ \(unit)s?\\b", options: .regularExpression) else { return nil }
            return Int(label[r].prefix { $0.isNumber })
        }
        let m = number("minute"), s = number("second")
        guard m != nil || s != nil else { return "nomatch" }
        return "\(m ?? 0):" + String(format: "%02d", s ?? 0)
    }
}
