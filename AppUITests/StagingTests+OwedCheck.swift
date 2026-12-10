import XCTest

/// IOS-PLAN 0.1.96 §4.12 on a real phone: a passed daily check gives exactly one in-app banner per waiting time-critical
/// ask. Driven by `scripts/staging-arrival-test.sh --test testStagingOwedCheck`, which starts the asks at `ARRIVAL_READY`.
/// On staging (1 day = 1 hour) the check's shortest interval, 1 hour, falls due about 2.5 minutes after a pass: the test
/// sets it, passes a check now, raises the asks `VETTID_STAGING_WAIT` seconds later (135 by default, shortly before the
/// check falls due), passes the check when it covers the shell, and counts the banners and SpringBoard's system banners
/// from the asks until 40 s after the pass. The interval the member had is put back however the test ends. Notifications
/// stay as they are (allowed); the vault is left unlocked.
extension StagingTests {
    @MainActor
    func testStagingOwedCheck() throws {
        let pin = try Self.pin()
        let password = try Self.input("VETTID_STAGING_PASSWORD")
        let raiseAt = try Self.seconds("VETTID_STAGING_WAIT", fallback: 135)
        let app = launch()
        guard openAtStart(app, pin: pin, password: password) else { return }
        continueAfterFailure = true
        // `--item restore`: only the interval put back to the default, every 24 hours.
        if ProcessInfo.processInfo.environment["VETTID_STAGING_OWED_ITEM"] == "restore" {
            let done = pickInterval(app, pin: pin, password: password, label: nil, longest: true)
            print("OWED_CHECK_INTERVAL_SET: \(done.map { Self.hours($0.chosen) } ?? "failed")")
            return
        }

        // The interval now, and the shortest one; the old one is put back at the end, whatever happens.
        guard let shortened = pickInterval(app, pin: pin, password: password, label: nil) else {
            return fail(app, "The check's interval could not be read or set.")
        }
        let before = shortened.before
        print("OWED_CHECK_INTERVAL_BEFORE: \(Self.hours(before))")
        addTeardownBlock { @MainActor in
            let restored = self.pickInterval(app, pin: pin, password: password, label: before)
            print("OWED_CHECK_INTERVAL_RESTORED: \(restored.map { $0.chosen == before ? "yes" : "other" } ?? "failed")")
        }

        // A check passed now (the app offers one when the interval gets shorter): the next falls due about 2.5 minutes later.
        if !shortened.passed {
            if shown(app)["owner_check"] != nil { _ = ownerCheck(app, pin: pin, password: password) }
            openAdvancedSecurity(app)
            let now = app.descendants(matching: .any)["owner_check_now"].firstMatch
            guard reveal(app, now) else { return fail(app, "Settings has no \"Check now\".") }
            now.tap()
            confirmCheckNow(app)
            guard waitForAny(app, ["owner_check"], timeout: 30) != nil, ownerCheck(app, pin: pin, password: password) else {
                return fail(app, "The check now did not pass.")
            }
        }
        let passed = Date()
        print("OWED_CHECK_PASSED: yes")
        _ = openFromDrawer(app, item: "drawer_messages", screen: "messages_screen", what: "Messages")
        let wait = raiseAt - Date().timeIntervalSince(passed)
        if wait > 0 { Thread.sleep(forTimeInterval: wait) }
        print("ARRIVAL_READY: yes")
        let raised = Date()
        checkBanners(app, pin: pin, password: password, since: raised)
    }

    /// From the asks: the banners until the check covers the shell (up to 4 minutes), the check passed, and the banners in
    /// the 40 s after; SpringBoard looked at every 2 s.
    @MainActor
    private func checkBanners(_ app: XCUIApplication, pin: String, password: String, since raised: Date) {
        let banner = app.descendants(matching: .any).matching(identifier: "arrival_banner").firstMatch
        var system = 0
        var looks = 0
        let look = { [self] in
            looks += 1
            if systemBannerShown(app) { system += 1 }
        }
        // Before the check: watched in slices until it covers the shell.
        var before: [(start: TimeInterval, end: TimeInterval)] = []
        var coveredAt: TimeInterval?
        while coveredAt == nil, Date().timeIntervalSince(raised) < 240 {
            let offset = Date().timeIntervalSince(raised)
            before += watch(app, banner: banner, seconds: 3, also: look).map { ($0.start + offset, $0.end + offset) }
            if shown(app)["owner_check"] != nil { coveredAt = Date().timeIntervalSince(raised) }
        }
        print("OWED_CHECK_BANNERS_BEFORE: \(Self.intervals(before))")
        print("OWED_CHECK_COVERED_AT: \(coveredAt.map { String(format: "%.1f", $0) } ?? "none")")
        snap(app, "check")
        guard coveredAt != nil else { return fail(app, "The check did not fall due within 4 minutes of the asks.") }
        let ok = ownerCheck(app, pin: pin, password: password)
        print("OWED_CHECK_PASSED_AGAIN: \(ok ? "yes" : "no")")
        let after = watch(app, banner: banner, seconds: 40, also: look)
        print("OWED_CHECK_BANNERS_AFTER: \(Self.intervals(after))")
        print("OWED_CHECK_SYSTEM_BANNER_LOOKS: \(looks)")
        print("OWED_CHECK_SYSTEM_BANNERS: \(system)")
        snap(app, "after_check")
        let total = (before + after).reduce(0) { $0 + $1.end - $1.start }
        print("OWED_CHECK_BANNER_SECONDS: \(Int(total.rounded()))")
        if system > 0 { fail(app, "A system notification banner showed.") }
    }

    /// Settings → the check's interval: picks [label] (the shortest choice when nil) and returns the label selected before
    /// and the one chosen. A check that covers the shell on the way is passed. Nil when the picker could not be used.
    @MainActor
    func pickInterval(
        _ app: XCUIApplication, pin: String, password: String, label: String?, longest: Bool = false
    ) -> IntervalPick? {
        if waitUntil(timeout: 2, { shown(app)["owner_check"] != nil }) { _ = ownerCheck(app, pin: pin, password: password) }
        openAdvancedSecurity(app)
        let row = app.descendants(matching: .any)["owner_check_interval"].firstMatch
        guard reveal(app, row) else { return nil }
        row.tap()
        let cancel = app.buttons["choice_cancel"]
        guard cancel.waitForExistence(timeout: 10) else { return nil }
        let options = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Every'")).allElementsBoundByIndex
        guard let current = options.first(where: { $0.isSelected })?.label,
              let fallback = longest ? options.last : options.first else { return nil }
        let target = label.flatMap { l in options.first { $0.label == l } } ?? fallback
        let chosen = target.label
        target.tap()
        // A shorter interval asks "Check now?"; its check is passed here.
        let asked = confirmCheckNow(app)
        var passed = false
        if waitUntil(timeout: asked ? 30 : 5, { shown(app)["owner_check"] != nil }) {
            passed = ownerCheck(app, pin: pin, password: password)
                && waitUntil(timeout: 10, { shown(app)["owner_check"] == nil })
        }
        return IntervalPick(before: current, chosen: chosen, passed: passed && asked)
    }

    /// Taps "Check now" in the app's "Check now?" alert when it shows within 5 s; true when it did.
    @MainActor
    @discardableResult
    func confirmCheckNow(_ app: XCUIApplication) -> Bool {
        let button = app.alerts.buttons["Check now"].firstMatch
        guard button.waitForExistence(timeout: 5) else { return false }
        button.tap()
        // Gone before the check's screen is used: a leftover alert sets off the tests' alert handler, which then taps the
        // check's own Cancel.
        _ = waitUntil(timeout: 10, { app.alerts.count == 0 })
        Thread.sleep(forTimeInterval: 1)
        return true
    }

    /// Settings → Advanced security, where the check's rows are (ANDROID-PLAN 0.1.124 §4).
    @MainActor
    func openAdvancedSecurity(_ app: XCUIApplication) {
        if app.descendants(matching: .any)["owner_check_interval"].firstMatch.exists { return }
        openSettings(app)
        let row = app.buttons["advanced_security"]
        if reveal(app, row) { row.tap() }
        _ = app.descendants(matching: .any)["owner_check_interval"].firstMatch.waitForExistence(timeout: 15)
    }

    /// The hours in an interval's label ("Every 24 hours (staging: 1 hour)" → "24", "Every hour" → "1").
    static func hours(_ label: String) -> String {
        guard let r = label.range(of: "[0-9]+", options: .regularExpression), label.firstRange(of: "(")
            .map({ r.lowerBound < $0.lowerBound }) ?? true else { return "1" }
        return String(label[r])
    }

    /// Devices & agents → the test agent ("iOS staging test agent") → Remove, confirmed; then the list is read again.
    /// Reports `AGENT_UNPAIR: removed|not_listed|failed` and `AGENT_LISTED_AFTER: yes|no`.
    @MainActor
    func unpairAgent(_ app: XCUIApplication) {
        let label = "iOS staging test agent"
        guard openFromDrawer(app, item: "drawer_devices", screen: "devices", what: "Devices & agents") else { return }
        let rows = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'device_' AND label CONTAINS %@", label))
        guard rows.firstMatch.waitForExistence(timeout: 20) else {
            print("AGENT_UNPAIR: not_listed")
            return
        }
        rows.firstMatch.tap()
        guard waitForAny(app, ["device_page"], timeout: 20) != nil else {
            print("AGENT_UNPAIR: failed")
            return fail(app, "The agent's page did not open.")
        }
        let remove = app.buttons.matching(NSPredicate(format: "label == 'Remove'")).firstMatch
        guard remove.waitForExistence(timeout: 10) else {
            print("AGENT_UNPAIR: failed")
            return fail(app, "The agent's page has no Remove.")
        }
        remove.tap()
        // The confirmation's own Remove (an alert); tapped directly, never left to the alert handler.
        let confirm = app.alerts.buttons["Remove"].firstMatch
        guard confirm.waitForExistence(timeout: 10) else {
            print("AGENT_UNPAIR: failed")
            return fail(app, "Remove was not confirmed.")
        }
        confirm.tap()
        _ = waitForAny(app, ["devices"], timeout: 30)
        snap(app, "after_remove")
        let gone = waitUntil(timeout: 30, { !rows.firstMatch.exists })
        print("AGENT_UNPAIR: \(gone ? "removed" : "failed")")
        print("AGENT_LISTED_AFTER: \(gone ? "no" : "yes")")
        if !gone { fail(app, "The agent is still listed after Remove.") }
    }
}

/// What ``StagingTests/pickInterval(_:pin:password:label:longest:)`` did: the label selected before, the one chosen, and
/// whether the check the app offered for a shorter interval was passed.
struct IntervalPick {
    let before: String
    let chosen: String
    let passed: Bool
}
