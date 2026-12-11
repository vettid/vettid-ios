import XCTest

/// The approvals indicator on a real phone (IOS-PLAN §4.12): a member-site sign-in started while the app is open and
/// unlocked on another screen than Approvals. `scripts/staging-arrival-test.sh` starts the sign-in after `ARRIVAL_READY`.
extension StagingTests {
    /// Unlock; `ARRIVAL_READY`; the banner (its text, View, how long it shows); the indicator; Approvals, opened by
    /// tapping the indicator (the rows and the countdown); with `VETTID_STAGING_ARRIVAL_VIEW=1` View is tapped about a second
    /// after the banner appears, and with `VETTID_STAGING_ARRIVAL_VIEW=late` at about 9.5 s of its 10 s, instead of waiting
    /// the banner out. View staying tappable for the whole 10 s (and the longer time with VoiceOver or Switch Control) is
    /// checked for a single request with no other notification arriving during its banner (IOS-PLAN 0.1.95 §4.12): a second
    /// request arriving while the banner shows gets a system banner that may cover View (the stated residual). That, a
    /// batch's later ask, the cap, the `[]` wait and the marked replay are unit-tested (`OneBannerPerRequestTests`,
    /// `OneBannerLaterAskTests`), not here.
    /// No system notification banner may show with it (IOS-PLAN 0.1.95 §4.12, one banner per request); with
    /// `VETTID_STAGING_ARRIVAL_EXPECT_SYSTEM_BANNER=1` one must show instead (a run against a build without that rule, so that
    /// the look is known to see one). Then the request is left to expire (up to 330 s) and the indicator must clear. Fails on
    /// any step that is not as the spec says. The times are read from the accessibility labels (the pill's time, or
    /// the pill's spoken label; the row's "Expires in" line, or the row's combined label); the visual m:ss, the badges
    /// and the layout are checked only in the screenshots, which are kept in the result bundle. Then the vault is locked.
    @MainActor
    func testStagingApprovalsArrival() throws {
        let pin = try Self.pin()
        let password = try Self.input("VETTID_STAGING_PASSWORD")
        let viewMode = ArrivalView(ProcessInfo.processInfo.environment["VETTID_STAGING_ARRIVAL_VIEW"])
        let expectSystemBanner = ProcessInfo.processInfo.environment["VETTID_STAGING_ARRIVAL_EXPECT_SYSTEM_BANNER"] == "1"

        let app = launch()
        guard openAtStart(app, pin: pin, password: password) else { return }
        continueAfterFailure = true
        snap(app, "unlocked")
        print("ARRIVAL_INDICATOR_BEFORE: \(Self.kind(indicatorState(app)))")
        // What one look at SpringBoard costs on this iPhone, measured before the request comes: a look before View's tap is
        // taken only when it is cheap.
        let probe = Date()
        _ = systemBannerShown(app)
        let lookCost = Date().timeIntervalSince(probe)
        print("ARRIVAL_SYSTEM_BANNER_COST: \(String(format: "%.1f", lookCost))")
        print("ARRIVAL_READY: yes")

        let banner = app.descendants(matching: .any).matching(identifier: "arrival_banner").firstMatch
        var ends: Date?
        let looks = SystemBannerLooks(app: app, cost: lookCost, expected: expectSystemBanner)
        if arrivalBanner(app, banner: banner, viewMode: viewMode, looks: looks) {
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

    /// When View is tapped: never (`wait`: the banner is waited out), about a second after the banner appears, or about 9.5 s.
    enum ArrivalView {
        case wait, early, late

        init(_ value: String?) {
            switch value {
            case "1": self = .early
            case "late": self = .late
            default: self = .wait
            }
        }

        /// Seconds after the banner appears.
        var tapAt: TimeInterval? {
            switch self {
            case .wait: nil
            case .early: 1.0 // the banner takes no tap for its first second
            case .late: 9.5 // the banner closes at 10 s; View is uncovered then only for a lone request (IOS-PLAN §4.12)
            }
        }
    }

    /// SpringBoard's notification banner: its short look's identifiers, or, as a fallback, a label naming the app ("VettID
    /// Staging") at the top of the screen. On iOS 27 the short look is not an `other` element, and its label names the app
    /// in capitals ("<APP NAME>, now, <title>, <body>"), so both are looked for among elements of any type and without case.
    private static let bannerIDs = ["NotificationShortLookView", "BannerNotification"]
    /// The most elements naming the app that the fallback looks at (SpringBoard may name it elsewhere, as an icon's label).
    private static let namedLimit = 4

    /// Whether the system shows a notification banner now: a query of SpringBoard's elements by the banner's identifiers;
    /// with none, the elements whose label names the app, each judged by its place (never only the first of them, which
    /// may be another element naming the app), never a walk of its whole tree.
    @MainActor
    func systemBannerShown(_ app: XCUIApplication) -> Bool {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let any = springboard.descendants(matching: .any)
        // The short look of this app's notification only: its label starts with the app's name ("<APP NAME>, now, …").
        // Another app's may name VettID in its text (the sign-in's email in Mail), so a label merely holding it is not enough.
        let short = NSPredicate(format: "identifier IN %@ AND label BEGINSWITH[c] %@", Self.bannerIDs, "VettID")
        if any.matching(short).firstMatch.exists { return true }
        // Never an icon: a home screen's top row names the app at the top of the screen too.
        let named = any.matching(NSPredicate(
            format: "label BEGINSWITH[c] %@ AND elementType != %@", "VettID", NSNumber(value: XCUIElement.ElementType.icon.rawValue)
        ))
        // A label naming the app: a banner only in the top quarter of the screen, and not a full-screen element.
        let height = app.frame.height > 0 ? app.frame.height : 800
        for i in 0..<min(named.count, Self.namedLimit) {
            guard let found = try? named.element(boundBy: i).snapshot() else { continue }
            if found.frame.minY < height / 4 && found.frame.height < height / 4 { return true }
        }
        return false
    }

    /// The looks at SpringBoard for a system notification banner while the in-app banner shows, and what is expected of them.
    @MainActor
    final class SystemBannerLooks {
        /// A look before View's tap only when one costs at most this (measured before the request came).
        static let cheap: TimeInterval = 0.5
        /// A system banner shows for about 5 s: a run must have looked before then, or it saw nothing it could have seen.
        static let lookBy: TimeInterval = 5
        let app: XCUIApplication
        let cost: TimeInterval
        /// `VETTID_STAGING_ARRIVAL_EXPECT_SYSTEM_BANNER=1`: one must show.
        let expected: Bool
        private(set) var marks: [TimeInterval] = []
        private(set) var seen = false

        init(app: XCUIApplication, cost: TimeInterval, expected: Bool) {
            self.app = app
            self.cost = cost
            self.expected = expected
        }

        var isCheap: Bool { cost <= Self.cheap }

        /// Whether a look at [mark] s still leaves View's tap at [tapAt] s on time.
        func fits(at mark: TimeInterval, before tapAt: TimeInterval) -> Bool { mark + cost + 0.5 <= tapAt }

        /// One look now, its time after [shownAt] noted.
        func look(_ test: StagingTests, since shownAt: Date) {
            marks.append(Date().timeIntervalSince(shownAt))
            if test.systemBannerShown(app) { seen = true }
        }

        /// Prints the looks taken and what they saw, and fails when none was taken before ``lookBy`` (a slow iPhone, where a
        /// look costs too much to come before a late tap), or when a system banner was seen (or, with [expected], when none
        /// was).
        func report(_ test: StagingTests) {
            let times = marks.map { String(format: "%.1f", $0) }
            print("ARRIVAL_SYSTEM_BANNER_LOOKS: \(times.count)")
            print("ARRIVAL_SYSTEM_BANNER_MARKS: \(times.isEmpty ? "none" : times.joined(separator: ","))")
            print("ARRIVAL_SYSTEM_BANNER: \(seen ? "shown" : "none")")
            if times.isEmpty { test.fail(app, "SpringBoard was not looked at for a system notification banner.") }
            if !times.isEmpty, !marks.contains(where: { $0 < Self.lookBy }) {
                test.fail(app, "SpringBoard was not looked at within \(Int(Self.lookBy)) s of the banner, while a system banner shows.")
            }
            if expected, !seen { test.fail(app, "No system notification banner was seen, though one was expected.") }
            if !expected, seen { test.fail(app, "A system notification banner showed with the in-app banner.") }
        }

        /// One look at [mark] s after [shownAt], unless that time has passed by more than a second (then it is not taken,
        /// and the marks printed say so).
        func look(_ test: StagingTests, at mark: TimeInterval, since shownAt: Date) {
            let wait = mark - Date().timeIntervalSince(shownAt)
            guard wait > -1 else { return }
            if wait > 0 { Thread.sleep(forTimeInterval: wait) }
            look(test, since: shownAt)
        }
    }

    /// The banner: its text and View, the indicator beside it, then View tapped (`viewMode`) or the banner waited out,
    /// with SpringBoard looked at for a system notification banner meanwhile ([looks]): with View, before the tap only once,
    /// at about 0.5 s (early, only when a look is cheap) or 2 s (late, when the look still leaves the tap on time), and right
    /// after the tap; waited out, at about 2, 5 and 8 s. A run with no look before 5 s fails (``SystemBannerLooks/lookBy``).
    /// False when no banner came (the rest is skipped; the expiry is still waited for).
    @MainActor
    private func arrivalBanner(_ app: XCUIApplication, banner: XCUIElement, viewMode: ArrivalView, looks: SystemBannerLooks) -> Bool {
        let appeared = banner.waitForExistence(timeout: 180)
        let shownAt = Date()
        print("ARRIVAL_BANNER: \(appeared ? "shown" : "none")")
        guard appeared else {
            fail(app, "No banner within 3 minutes of the sign-in.")
            return false
        }
        // With View, nothing slow comes before the tap: on a slower iPhone a few reads take seconds, and the banner closes
        // at 10 s. So one snapshot of the app gives the banner's texts and View's place, and View is tapped by its place, at
        // its time (an element tap would first wait for the app to settle).
        let tree = try? app.snapshot()
        let all = tree.map { ordered(under: $0) } ?? []
        let bannerNode = all.first { $0.identifier == "arrival_banner" }
        let labels = bannerNode.map { ordered(under: $0).map(\.label) } ?? [banner.label]
        let signIn = labels.contains { $0.contains("Sign in to ") }
        let viewNode = all.first { $0.elementType == .button && $0.label == "View" }
        let hasView = viewNode != nil
        if let tapAt = viewMode.tapAt {
            if viewMode == .early, looks.isCheap {
                looks.look(self, at: 0.5, since: shownAt)
            } else if viewMode == .late, looks.fits(at: 2, before: tapAt) {
                looks.look(self, at: 2, since: shownAt)
            }
            tapView(app, frame: viewNode?.frame, at: tapAt, since: shownAt)
            looks.look(self, since: shownAt)
        } else {
            snap(app, "banner")
        }
        print("ARRIVAL_BANNER_TEXT: \(signIn ? "sign_in" : "other")")
        print("ARRIVAL_BANNER_VIEW: \(hasView ? "yes" : "no")")
        if !signIn { fail(app, "The banner does not read \"Sign in to …?\".") }
        if !hasView { fail(app, "The banner has no View.") }
        if viewMode != .wait {
            arrivalViewOpened(app, banner: banner)
        } else {
            expectPendingPill(app, "ARRIVAL_INDICATOR_WITH_BANNER")
            for mark in [2.0, 5.0, 8.0] { looks.look(self, at: mark, since: shownAt) }
            let left = waitUntil(timeout: 60) { !banner.exists }
            let seconds = Int(Date().timeIntervalSince(shownAt).rounded())
            print("ARRIVAL_BANNER_SECONDS: \(left ? String(seconds) : "stayed")")
            if !left || seconds < 8 || seconds > 13 { fail(app, "The banner showed for \(left ? "\(seconds) s" : "over 60 s"), not 10 s.") }
        }
        looks.report(self)
        expectPendingPill(app, "ARRIVAL_INDICATOR")
        snap(app, "indicator")
        return true
    }

    /// Taps View by its place [frame] (nil when there was none) [tapAt] s after [shownAt], and prints when.
    @MainActor
    private func tapView(_ app: XCUIApplication, frame: CGRect?, at tapAt: TimeInterval, since shownAt: Date) {
        let wait = tapAt - Date().timeIntervalSince(shownAt)
        if wait > 0 { Thread.sleep(forTimeInterval: wait) }
        if let frame {
            let origin = app.coordinate(withNormalizedOffset: .zero)
            origin.withOffset(CGVector(dx: frame.midX, dy: frame.midY)).tap()
        }
        print("ARRIVAL_VIEW_TAPPED_AT: \(frame != nil ? String(format: "%.1f", Date().timeIntervalSince(shownAt)) : "none")")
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
