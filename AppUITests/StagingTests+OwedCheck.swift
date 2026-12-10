import XCTest

/// IOS-PLAN 0.1.96 §4.12 and §6.7 (0.1.76) on a real phone: a passed daily check replays each waiting time-critical ask
/// once. With notifications allowed the replay gets the usual options, so each ask gets a system banner and no in-app
/// banner; with `--item notifications_off` the replay delivers no banner, so each ask gets its owed in-app banner, the
/// first once the post-pass reads are done. Driven by `scripts/staging-arrival-test.sh --test testStagingOwedCheck`, which starts the asks at
/// `ARRIVAL_READY` and passes their number (`VETTID_STAGING_OWED_ASKS`). On staging (1 day = 1 hour) the check's shortest
/// interval, 1 hour, falls due about 2.5 minutes after a pass: the test sets it, passes a check now, waits on Messages
/// until the next check covers the shell, raises the asks then, leaves them `VETTID_STAGING_WAIT` seconds under the check
/// (30 by default; nothing may show then), passes it, and watches the banners of both kinds (a screenshot of the whole
/// screen when a system banner is found). Notifications are turned on for the default item; with `notifications_off`
/// they are turned off and back on however the test ends. The member's interval is put back however the test ends; the
/// vault is left unlocked.
extension StagingTests {
    @MainActor
    func testStagingOwedCheck() throws {
        let pin = try Self.pin()
        let password = try Self.input("VETTID_STAGING_PASSWORD")
        let under = try Self.seconds("VETTID_STAGING_WAIT", fallback: 30)
        let asks = Int(try Self.seconds("VETTID_STAGING_OWED_ASKS", fallback: 1))
        let item = ProcessInfo.processInfo.environment["VETTID_STAGING_OWED_ITEM"] ?? ""
        // `--item restore`: only the interval put back to the default, every 24 hours.
        if item == "restore" { return restoreInterval(pin: pin, password: password) }
        let off = item == "notifications_off"
        guard prepareNotifications(off: off) else { return }
        let app = launch()
        guard openAtStart(app, pin: pin, password: password) else { return }
        continueAfterFailure = true
        // A due check hides the shell, the approvals indicator included: passed first, so an earlier ask can be seen.
        if waitUntil(timeout: 3, { shown(app)["owner_check_pin"] != nil }) { _ = ownerCheck(app, pin: pin, password: password) }
        guard earlierAskCleared(app) else { return }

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
        if !shortened.passed, !passCheckNow(app, pin: pin, password: password) { return }
        let passed = Date()
        print("OWED_CHECK_PASSED: yes")
        _ = openFromDrawer(app, item: "drawer_messages", screen: "messages_screen", what: "Messages")
        // The asks only once the next check covers the shell, so that they wait under it.
        guard waitUntil(timeout: 240, { shown(app)["owner_check_pin"] != nil }) else {
            return fail(app, "The check did not fall due within 4 minutes of the pass.")
        }
        print("OWED_CHECK_COVERED_AT: \(String(format: "%.1f", Date().timeIntervalSince(passed)))")
        print("ARRIVAL_READY: yes")
        checkBanners(app, pin: pin, password: password, plan: CheckPlan(under: under, asks: asks, inApp: off))
    }

    /// Settings → Advanced security → "Check now", confirmed and passed. False, with the failure recorded, when it was not.
    @MainActor
    private func passCheckNow(_ app: XCUIApplication, pin: String, password: String) -> Bool {
        if shown(app)["owner_check_pin"] != nil { _ = ownerCheck(app, pin: pin, password: password) }
        // "Check now" is in Settings → Security, one screen above Advanced security, where the interval was picked.
        let now = app.descendants(matching: .any)["owner_check_now"].firstMatch
        if !now.exists {
            if app.descendants(matching: .any)["owner_check_interval"].firstMatch.exists, app.buttons["top_bar_back"].exists {
                app.buttons["top_bar_back"].tap()
            } else {
                openSettings(app)
            }
        }
        guard reveal(app, now) else {
            fail(app, "Settings has no \"Check now\".")
            return false
        }
        now.tap()
        confirmCheckNow(app)
        guard waitForAny(app, ["owner_check_pin"], timeout: 30) != nil, ownerCheck(app, pin: pin, password: password) else {
            fail(app, "The check now did not pass.")
            return false
        }
        return true
    }

    /// `--item restore`: the check's interval put back to the longest choice, every 24 hours.
    @MainActor
    private func restoreInterval(pin: String, password: String) {
        let app = launch()
        guard openAtStart(app, pin: pin, password: password) else { return }
        let done = pickInterval(app, pin: pin, password: password, label: nil, longest: true)
        print("OWED_CHECK_INTERVAL_SET: \(done.map { Self.hours($0.chosen) } ?? "failed")")
    }

    /// The notification setting made off ([off]) or on before the launch (the app reads it then); put back on at the end
    /// when made off. False, with the failure recorded, when it could not be set.
    @MainActor
    private func prepareNotifications(off: Bool) -> Bool {
        XCUIApplication().terminate()
        let setting = setNotifications(!off)
        print("OWED_NOTIFICATIONS: \(setting)")
        if off { addTeardownBlock { @MainActor in print("OWED_NOTIFICATIONS_RESTORED: \(self.setNotifications(true))") } }
        guard setting == (off ? "off" : "on") else {
            XCTFail("The notification setting could not be made \(off ? "off" : "on").")
            return false
        }
        return true
    }

    /// From the asks: [under] seconds with the check covering the shell, the check passed, then 20 s past one 10 s banner
    /// per ask; SpringBoard looked at every 2 s, and just before and after the check's own steps. While the check covers
    /// the shell the shell is hidden from XCUITest (the in-app banner too); what is checked is no system banner then, and
    /// after the pass: with [inApp] one in-app banner of about 10 s per ask ([asks]), the first within 15 s (so the asks
    /// were waiting), and no system banner; else system banners (at least one, at most one span per ask) and no in-app
    /// banner. The approvals indicator must show the asks waiting after the pass either way.
    @MainActor
    private func checkBanners(_ app: XCUIApplication, pin: String, password: String, plan: CheckPlan) {
        let banner = app.descendants(matching: .any).matching(identifier: "arrival_banner").firstMatch
        let raised = Date()
        var looks: [String] = []
        var system: [(start: TimeInterval, end: TimeInterval)] = []
        var shots = 0
        let look = { [self] in
            let now = Date().timeIntervalSince(raised)
            let found = systemBannerShown(app)
            looks.append(String(format: found ? "%.1f*" : "%.1f", now))
            guard found else { return }
            // Looks about 2 s apart, a slow one up to about 4 s: spans closer than 4 s are one banner. The screen is kept
            // for the first few.
            if let last = system.last, now - last.end < 4 { system[system.count - 1].end = now } else { system.append((now, now)) }
            if shots < 4 {
                shots += 1
                let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
                shot.name = "system_banner_\(Int(now))"
                shot.lifetime = .keepAlways
                add(shot)
            }
        }
        _ = watch(app, banner: banner, seconds: plan.under, also: look)
        snap(app, "check")
        look()
        let ok = ownerCheck(app, pin: pin, password: password)
        // The shell is back: the pass is timed here, before any look, and the watch (whose first round looks) starts at
        // once, so the in-app banners are timed from the shell's return.
        let passed = Date()
        let passedAt = passed.timeIntervalSince(raised)
        print("OWED_CHECK_PASSED_AGAIN: \(ok ? "yes" : "no")")
        print(String(format: "OWED_CHECK_PASSED_EPOCH: %.1f", passed.timeIntervalSince1970))
        if !ok { fail(app, "The check that fell due did not pass.") }
        let watched = Date().timeIntervalSince(passed)
        let after = watch(app, banner: banner, seconds: Double(10 * plan.asks + 20), also: look)
            .map { (start: $0.start + watched, end: $0.end + watched) }
        let underCheck = system.filter { $0.start < passedAt }
        let systemAfter = system.filter { $0.start >= passedAt }
        print("OWED_CHECK_BANNERS_AFTER: \(Self.intervals(after))")
        print("OWED_CHECK_FIRST_BANNER_AT: \(after.first.map { String(format: "%.1f", $0.start) } ?? "none")")
        print("OWED_CHECK_PENDING_AFTER: \(pendingShown(app) ? "yes" : "no")")
        print("OWED_CHECK_SYSTEM_BANNER_LOOKS: \(looks.count)")
        // Each look's time from the asks, "*" where it found a system banner.
        print("OWED_CHECK_SYSTEM_LOOK_TIMES: \(looks.joined(separator: ","))")
        // From the asks (the in-app banners after the pass are counted from the pass).
        print("OWED_CHECK_SYSTEM_BANNERS: \(Self.intervals(system))")
        snap(app, "after_check")
        print("OWED_CHECK_BANNER_SECONDS: \(Int(after.reduce(0) { $0 + $1.end - $1.start }.rounded()))")
        judge(app, plan: plan, after: after, systemAfter: systemAfter, underCheck: underCheck)
    }

    /// The verdicts of ``checkBanners(_:pin:password:plan:)``, from the banners after the pass and the system banners'
    /// spans under the check and after it.
    @MainActor
    private func judge(
        _ app: XCUIApplication, plan: CheckPlan, after: [(start: TimeInterval, end: TimeInterval)],
        systemAfter: [(start: TimeInterval, end: TimeInterval)], underCheck: [(start: TimeInterval, end: TimeInterval)]
    ) {
        if !underCheck.isEmpty { fail(app, "A system notification banner showed while the check covered the shell.") }
        if !pendingShown(app) { fail(app, "No ask is waiting after the check; the asks did not reach the phone.") }
        guard plan.inApp else {
            if !after.isEmpty { fail(app, "An in-app banner showed although the replay's system banner was delivered.") }
            if systemAfter.isEmpty || systemAfter.count > plan.asks {
                fail(app, "\(systemAfter.count) system banner span(s) after the check, not one per ask (\(plan.asks)).")
            }
            return
        }
        // Not at once, as after `sheet_off`'s sheet: an owed banner waits for the replay's barrier, which comes down after the
        // post-pass reads (`pending.list`, the feed's full read), network round trips of a few seconds (6 s on a 16e).
        if let first = after.first, first.start > 15 {
            fail(app, "The first banner came \(Int(first.start)) s after the pass, not within 15 s.")
        }
        // One banner per ask: as many banners as asks, each about 10 s (the asks' texts are alike, so not told apart).
        if after.count != plan.asks || after.contains(where: { $0.end - $0.start < 6 || $0.end - $0.start > 15 }) {
            let seen = Self.intervals(after)
            fail(app, "\(after.count) banner(s) after the check (\(seen)), not one of about 10 s for each of \(plan.asks).")
        }
        if !systemAfter.isEmpty { fail(app, "A system notification banner showed with notifications off.") }
    }

    /// Settings → the check's interval: picks [label] (the shortest choice when nil) and returns the label selected before
    /// and the one chosen. A check that covers the shell on the way is passed. Nil when the picker could not be used.
    @MainActor
    func pickInterval(
        _ app: XCUIApplication, pin: String, password: String, label: String?, longest: Bool = false
    ) -> IntervalPick? {
        // The check's keypad, not only its screen: a check just passed may still be closing.
        if waitUntil(timeout: 2, { shown(app)["owner_check_pin"] != nil }) { _ = ownerCheck(app, pin: pin, password: password) }
        declineCheckOffer(app, timeout: 1)
        openAdvancedSecurity(app)
        let row = app.descendants(matching: .any)["owner_check_interval"].firstMatch
        if !reveal(app, row) {
            // A longer interval applies from the check after it, so the one before can still fall due here and cover the
            // screen: passed, and the row looked for once more.
            guard waitUntil(timeout: 5, { shown(app)["owner_check_pin"] != nil }), ownerCheck(app, pin: pin, password: password)
            else { return nil }
            declineCheckOffer(app, timeout: 1)
            openAdvancedSecurity(app)
            guard reveal(app, row) else { return nil }
        }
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
        if waitUntil(timeout: asked ? 30 : 5, { shown(app)["owner_check_pin"] != nil }) {
            passed = ownerCheck(app, pin: pin, password: password)
                && waitUntil(timeout: 10, { shown(app)["owner_check"] == nil })
            // When the check fell due at once, it covered the app before the "Check now?" alert showed; the alert shows
            // once the check closes, and is declined here since the check has just passed.
            declineCheckOffer(app, timeout: asked ? 1 : 10)
        }
        // Passed whether or not the alert was seen in time: the check that showed was this one.
        return IntervalPick(before: current, chosen: chosen, passed: passed)
    }

    /// Taps "Check now" in the app's "Check now?" alert when it shows within 10 s (on the 16e it took about 5 s); true when
    /// it did.
    @MainActor
    @discardableResult
    func confirmCheckNow(_ app: XCUIApplication) -> Bool {
        let button = app.alerts.buttons["Check now"].firstMatch
        guard button.waitForExistence(timeout: 10) else { return false }
        button.tap()
        // Gone before the check's screen is used: a leftover alert sets off the tests' alert handler, which then taps the
        // check's own Cancel.
        _ = waitUntil(timeout: 10, { app.alerts.count == 0 })
        Thread.sleep(forTimeInterval: 1)
        return true
    }

    /// Cancels the app's "Check now?" alert when it shows within `timeout` seconds.
    @MainActor
    func declineCheckOffer(_ app: XCUIApplication, timeout: TimeInterval) {
        let alert = app.alerts.containing(.button, identifier: "confirm_button").firstMatch
        guard alert.waitForExistence(timeout: timeout), alert.buttons["Check now"].exists else { return }
        alert.buttons["Cancel"].tap()
        _ = waitUntil(timeout: 10, { app.alerts.count == 0 })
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
    func unpairAgent(_ app: XCUIApplication, pin: String, password: String) {
        let label = "iOS staging test agent"
        // A check that falls due while the app opens covers every page: it is passed first.
        if waitUntil(timeout: 3, { shown(app)["owner_check_pin"] != nil }) { _ = ownerCheck(app, pin: pin, password: password) }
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
        if !remove.waitForExistence(timeout: 10), shown(app)["owner_check_pin"] != nil {
            _ = ownerCheck(app, pin: pin, password: password)
        }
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

/// How ``StagingTests/testStagingOwedCheck()`` judges the passed check: the seconds the asks wait under it, how many
/// asks were sent, and whether the replay should give in-app banners (notifications off) or system banners.
struct CheckPlan {
    let under: TimeInterval
    let asks: Int
    let inApp: Bool
}

/// What ``StagingTests/pickInterval(_:pin:password:label:longest:)`` did: the label selected before, the one chosen, and
/// whether the check the app offered for a shorter interval was passed.
struct IntervalPick {
    let before: String
    let chosen: String
    let passed: Bool
}
