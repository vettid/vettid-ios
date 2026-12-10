import XCTest

/// IOS-PLAN 0.1.96 §4.12 on a real phone: a passed daily check gives exactly one in-app banner per waiting time-critical
/// ask. Driven by `scripts/staging-arrival-test.sh --test testStagingOwedCheck`, which starts the asks at `ARRIVAL_READY`.
/// On staging (1 day = 1 hour) the check's shortest interval, 1 hour, falls due about 2.5 minutes after a pass: the test
/// sets it, passes a check now, waits on Messages until the next check covers the shell, raises the asks then, leaves
/// them `VETTID_STAGING_WAIT` seconds under the check (15 by default), passes it, and counts the banners and SpringBoard's
/// system banners from the asks until 40 s after the pass (a screenshot of the whole screen when a system banner is found,
/// and the spans in which it was). The interval the member had is put back however the test ends. Notifications stay as
/// they are (allowed); the vault is left unlocked.
extension StagingTests {
    @MainActor
    func testStagingOwedCheck() throws {
        let pin = try Self.pin()
        let password = try Self.input("VETTID_STAGING_PASSWORD")
        let under = try Self.seconds("VETTID_STAGING_WAIT", fallback: 15)
        let asks = Int(try Self.seconds("VETTID_STAGING_OWED_ASKS", fallback: 1))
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
            // Left at the shortest interval, a check falls due every few minutes in every later staging test.
            if restored?.chosen != before {
                print("OWED_CHECK_INTERVAL_NEXT: run_item_restore")
                XCTFail("The check's interval was not put back: run --test testStagingOwedCheck --item restore.")
            }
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
        // The asks only once the next check covers the shell, so that they wait under it.
        guard waitUntil(timeout: 240, { shown(app)["owner_check"] != nil }) else {
            return fail(app, "The check did not fall due within 4 minutes of the pass.")
        }
        print("OWED_CHECK_COVERED_AT: \(String(format: "%.1f", Date().timeIntervalSince(passed)))")
        print("ARRIVAL_READY: yes")
        checkBanners(app, pin: pin, password: password, under: under, asks: asks)
    }

    /// From the asks: [under] seconds with the check covering the shell (no banner may show), the check passed, and the
    /// banners in the 40 s after; SpringBoard looked at every 2 s. One banner per ask is about 10 s each ([asks] of them).
    @MainActor
    private func checkBanners(_ app: XCUIApplication, pin: String, password: String, under: TimeInterval, asks: Int) {
        let banner = app.descendants(matching: .any).matching(identifier: "arrival_banner").firstMatch
        let raised = Date()
        var looks = 0
        var system: [(start: TimeInterval, end: TimeInterval)] = []
        var shots = 0
        let look = { [self] in
            looks += 1
            let now = Date().timeIntervalSince(raised)
            guard systemBannerShown(app) else { return }
            // Spans 2 s apart (one per look) are joined; the screen kept for the first few.
            if let last = system.last, now - last.end < 2.5 { system[system.count - 1].end = now } else { system.append((now, now)) }
            if shots < 4 {
                shots += 1
                let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
                shot.name = "system_banner_\(Int(now))"
                shot.lifetime = .keepAlways
                add(shot)
            }
        }
        let before = watch(app, banner: banner, seconds: under, also: look)
        print("OWED_CHECK_BANNERS_UNDER: \(Self.intervals(before))")
        snap(app, "check")
        if !before.isEmpty { fail(app, "A banner showed while the check covered the shell.") }
        let ok = ownerCheck(app, pin: pin, password: password)
        print("OWED_CHECK_PASSED_AGAIN: \(ok ? "yes" : "no")")
        if !ok { fail(app, "The check that fell due did not pass.") }
        let offset = Date().timeIntervalSince(raised)
        let after = watch(app, banner: banner, seconds: 40, also: look).map { (start: $0.start + offset, end: $0.end + offset) }
        print("OWED_CHECK_BANNERS_AFTER: \(Self.intervals(after))")
        print("OWED_CHECK_SYSTEM_BANNER_LOOKS: \(looks)")
        print("OWED_CHECK_SYSTEM_BANNERS: \(Self.intervals(system))")
        snap(app, "after_check")
        let total = after.reduce(0) { $0 + $1.end - $1.start }
        print("OWED_CHECK_BANNER_SECONDS: \(Int(total.rounded()))")
        let expected = 10 * asks
        if total < Double(expected - 4) || total > Double(expected + 5) {
            fail(app, "The banners showed for \(Int(total)) s in all after the check, not about \(expected) s for \(asks) ask(s).")
        }
        if !system.isEmpty { fail(app, "A system notification banner showed.") }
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
