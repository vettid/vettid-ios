import UserNotifications
import XCTest

/// Owed in-app banners for time-critical asks on a real phone (IOS-PLAN 0.1.96 §4.12, one banner per request), driven by
/// `scripts/staging-arrival-test.sh --test testStagingOwedBanner --item <item>`, which starts the member-site sign-ins
/// after `ARRIVAL_READY`. `VETTID_STAGING_OWED_ITEM` picks the scenario:
///
/// - `settings`: notifications switched off in Settings and back on, with no sign-in (the Settings steps alone);
/// - `view_return` (notifications off, two starts): on Messages the first banner, View, the request, back, and a second
///   banner on return;
/// - `view_return_on`: the same with notifications on; `view_one_off`: notifications off, one start, View only;
///   each also reports the banner's text, the indicator before and after View, and the Approvals rows after View;
/// - `view_observe` (notifications off, two starts): View on the first armed banner, then every 5 s for 30 s the screens
///   in front, the indicator and the banner, then the Approvals rows; the banner's and View's times as epoch seconds;
/// - `list` (notifications off, one start): on Approvals the row comes and no banner shows; on Messages the banner shows;
/// - `sheet_off` (notifications off, one start): no banner under the account sheet; it shows once the sheet is swiped down;
/// - `two` (notifications on, two starts): the banners in turn, sampled, with SpringBoard looks for a system banner;
/// - `sheet_on` (notifications on, two starts): nothing under the account sheet; the banner after it closes;
/// - `system_look`: no sign-in; the look at SpringBoard's banner checked against the screen, with a notification the test
///   runner posts over the app (its positive control: the runner's name holds "VettID" too; the runner may ask once to
///   send notifications);
/// - `system_look_ts`: the same with a time-sensitive notification (iOS might mark it before the app name);
/// - `open`: no sign-in; the vault is unlocked and left open;
/// - `pair`: a test agent paired through Devices & agents (the link handed to the script, the six-digit codes compared
///   before the approval, no access session granted);
/// - `agent_view_return`, `agent_two`, `agent_sheet_on`: as `view_return`, `two` and `sheet_on`, with the two asks from two
///   connections (a sign-in and the paired agent's access request, started by the script).
///
/// Each prints `OWED_<NAME>: <state>` lines, then waits for the requests to expire (the indicator clears), so that the
/// next run starts clean. With notifications off, they are switched back on at the end however the test ends. The vault
/// is left unlocked.
extension StagingTests {
    @MainActor
    func testStagingOwedBanner() throws {
        let item = try Self.input("VETTID_STAGING_OWED_ITEM")
        let notificationsOff = Self.offItems.contains(item)
        guard notificationsOff || Self.onItems.contains(item) else { throw XCTSkip("unknown VETTID_STAGING_OWED_ITEM") }
        if item == "settings" {
            let off = setNotifications(false)
            print("OWED_NOTIFICATIONS_OFF: \(off)")
            let on = setNotifications(true)
            print("OWED_NOTIFICATIONS_ON: \(on)")
            XCTAssertEqual(off, "off", "Notifications could not be switched off in Settings.")
            XCTAssertEqual(on, "on", "Notifications could not be switched back on in Settings.")
            return
        }
        let pin = try Self.pin()
        let password = try Self.input("VETTID_STAGING_PASSWORD")
        if Self.unsignedItems.contains(item) { return unsignedItem(item, pin: pin, password: password) }

        // The setting first, with the app not running: the app reads it at launch.
        XCUIApplication().terminate()
        let setting = setNotifications(!notificationsOff)
        print("OWED_NOTIFICATIONS: \(setting)")
        if notificationsOff {
            addTeardownBlock { @MainActor in
                print("OWED_NOTIFICATIONS_RESTORED: \(self.setNotifications(true))")
            }
        }
        guard setting == (notificationsOff ? "off" : "on") else {
            XCTFail("The notification setting could not be made \(notificationsOff ? "off" : "on") in Settings: \(setting).")
            return
        }

        let app = launch()
        guard openAtStart(app, pin: pin, password: password) else { return }
        continueAfterFailure = true
        _ = openFromDrawer(app, item: "drawer_messages", screen: "messages_screen", what: "Messages")
        print("OWED_PENDING_BEFORE: \(pendingShown(app) ? "yes" : "no")")
        guard earlierAskCleared(app) else { return }
        let banner = app.descendants(matching: .any).matching(identifier: "arrival_banner").firstMatch

        scenario(item, app: app, banner: banner)

        // Left undecided: they expire; the next run starts with none.
        _ = openFromDrawer(app, item: "drawer_messages", screen: "messages_screen", what: "Messages")
        let gone = waitUntil(timeout: 330) { !pendingShown(app) }
        print("OWED_AFTER_EXPIRY: \(gone ? "cleared" : "still_shown")")
    }

    /// The items that start no sign-in and leave the notification setting as it is.
    private static let unsignedItems = ["pair", "unpair", "system_look", "system_look_ts", "open"]

    /// One of ``unsignedItems``, after the vault is opened at launch.
    @MainActor
    private func unsignedItem(_ item: String, pin: String, password: String) {
        let app = launch()
        let open = openAtStart(app, pin: pin, password: password)
        switch item {
        // The vault opened and left open (a staging vault stays unlocked after the tests).
        case "open": print("OWED_OPEN: \(open ? "unlocked" : "failed")")
        case "pair" where open: pairAgent(app)
        case "unpair" where open: unpairAgent(app, pin: pin, password: password)
        case "system_look" where open, "system_look_ts" where open: systemLook(app)
        default: break
        }
    }

    // MARK: - Scenarios

    /// The items run with notifications off, and those run with them on (or with no sign-in).
    private static let offItems = ["settings", "view_return", "view_one_off", "view_observe", "list", "sheet_off", "agent_view_return"]
    private static let onItems = [
        "two", "sheet_on", "open", "view_return_on", "pair", "unpair", "agent_two", "agent_sheet_on", "system_look",
        "system_look_ts",
    ]

    @MainActor
    private func scenario(_ item: String, app: XCUIApplication, banner: XCUIElement) {
        switch item {
        case "view_return", "view_return_on", "agent_view_return": owedViewReturn(app, banner: banner, second: true)
        case "agent_two": owedTwo(app, banner: banner)
        case "agent_sheet_on": owedSheet(app, banner: banner, two: true)
        case "view_one_off": owedViewReturn(app, banner: banner, second: false)
        case "view_observe": owedViewObserve(app, banner: banner)
        case "list": owedList(app, banner: banner)
        case "sheet_off", "sheet_on": owedSheet(app, banner: banner, two: item == "sheet_on")
        default: owedTwo(app, banner: banner)
        }
    }

    /// The look at SpringBoard checked against the screen: the test runner posts a notification due in 3 s over the app,
    /// and every second for 15 s a look and a screenshot of the whole screen named `look_<n>_<shown|none>`, to be compared.
    /// A banner must be found at least once.
    @MainActor
    private func systemLook(_ app: XCUIApplication) {
        let center = UNUserNotificationCenter.current()
        let asked = expectation(description: "notifications allowed for the runner")
        center.requestAuthorization(options: [.alert]) { _, _ in asked.fulfill() }
        allowSystemAlert()
        wait(for: [asked], timeout: 20)
        let content = UNMutableNotificationContent()
        content.title = "Banner look"
        content.body = "A notification from the UI test runner."
        if ProcessInfo.processInfo.environment["VETTID_STAGING_OWED_ITEM"] == "system_look_ts" {
            content.interruptionLevel = .timeSensitive
        }
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 3, repeats: false)
        let added = expectation(description: "notification added")
        center.add(UNNotificationRequest(identifier: "system_look", content: content, trigger: trigger)) { _ in added.fulfill() }
        wait(for: [added], timeout: 10)
        let start = Date()
        var shown = 0
        var firstAt: TimeInterval?
        for n in 0..<15 {
            let found = systemBannerShown(app)
            let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            shot.name = "look_\(n)_\(found ? "shown" : "none")"
            shot.lifetime = .keepAlways
            add(shot)
            if found {
                shown += 1
                if firstAt == nil { firstAt = Date().timeIntervalSince(start) }
            }
            let next = start.addingTimeInterval(Double(n + 1))
            if next > Date() { Thread.sleep(until: next) }
        }
        print("OWED_SYSTEM_LOOKS: 15")
        print("OWED_SYSTEM_LOOKS_SHOWN: \(shown)")
        print("OWED_SYSTEM_LOOK_FIRST_AT: \(firstAt.map { String(format: "%.1f", $0) } ?? "none")")
        // Nothing left in Notification Center.
        center.removeDeliveredNotifications(withIdentifiers: ["system_look"])
        if shown == 0 { fail(app, "No system notification banner was found while one was due.") }
    }

    /// On Messages: the first banner, View (the request opens), back, and with [second] a second banner on return. The
    /// banner's text, the indicator before and after View, and the Approvals rows after View are reported either way.
    @MainActor
    private func owedViewReturn(_ app: XCUIApplication, banner: XCUIElement, second: Bool) {
        print("ARRIVAL_READY: yes")
        let first = banner.waitForExistence(timeout: 180)
        print("OWED_FIRST_BANNER: \(first ? "shown" : "none")")
        guard first else { return fail(app, "No banner within 3 minutes of the sign-ins.") }
        snap(app, "first_banner")
        let labels = (try? banner.snapshot()).map { ordered(under: $0).map(\.label) } ?? [banner.label]
        print("OWED_BANNER_TEXT: \(labels.contains { $0.contains("Sign in to ") } ? "sign_in" : "other")")
        print("OWED_INDICATOR_BEFORE_VIEW: \(indicator(app))")
        // The banner takes no tap for its first second.
        Thread.sleep(forTimeInterval: 1.5)
        let view = banner.buttons["View"].exists ? banner.buttons["View"] : app.buttons["View"].firstMatch
        print("OWED_VIEW_BUTTON: \(view.exists ? "yes" : "no")")
        if view.exists { view.tap() }
        let opened = waitForAny(app, ["approval_detail"], timeout: 15) != nil
        print("OWED_VIEW: \(opened ? "opened" : "not_opened")")
        print("OWED_BANNER_AFTER_VIEW: \(banner.exists ? "still" : "gone")")
        print("OWED_INDICATOR_AFTER_VIEW: \(indicator(app))")
        snap(app, "request")
        if !opened { fail(app, "View did not open the request.") }
        if opened && second {
            // A while on the request: the second ask is not shown over it.
            let overRequest = watch(app, banner: banner, seconds: 5)
            print("OWED_BANNER_ON_REQUEST: \(overRequest.isEmpty ? "none" : "shown")")
            if !overRequest.isEmpty { fail(app, "A banner showed over the open request.") }
            let back = app.buttons["top_bar_back"].firstMatch
            if back.exists { back.tap() }
            let returnedAt = Date()
            let again = banner.waitForExistence(timeout: 20)
            print("OWED_SECOND_BANNER: \(again ? "shown" : "none")")
            print("OWED_SECOND_BANNER_AFTER: \(again ? String(format: "%.1f", Date().timeIntervalSince(returnedAt)) : "none")")
            snap(app, "second_banner")
            if !again { fail(app, "No second banner on return from the first request.") }
            let rest = watch(app, banner: banner, seconds: 25)
            print("OWED_BANNER_INTERVALS_AFTER_RETURN: \(Self.intervals(rest))")
        }
        listLook(app)
    }

    /// View on the first armed banner, then 30 s of looks every 5 s (screenshots kept), then the Approvals rows.
    @MainActor
    private func owedViewObserve(_ app: XCUIApplication, banner: XCUIElement) {
        print("ARRIVAL_READY: yes")
        let first = banner.waitForExistence(timeout: 180)
        print("OWED_BANNER_EPOCH: \(String(format: "%.1f", Date().timeIntervalSince1970))")
        print("OWED_FIRST_BANNER: \(first ? "shown" : "none")")
        guard first else { return fail(app, "No banner within 3 minutes of the sign-ins.") }
        snap(app, "first_banner")
        let shownAt = Date()
        observe(app, "BEFORE")
        Thread.sleep(forTimeInterval: max(0, 1.5 - Date().timeIntervalSince(shownAt)))
        // View, waited for (up to 8 s): a banner swapped for another may show without it for a moment.
        let view = app.buttons["View"].firstMatch
        let found = view.waitForExistence(timeout: 8)
        print("OWED_VIEW_BUTTON: \(found ? "yes" : "no")")
        print("OWED_VIEW_FOUND_AT: \(String(format: "%.1f", Date().timeIntervalSince(shownAt)))")
        if found { Thread.sleep(forTimeInterval: 1.2) } // a swapped banner takes no tap for its first second
        if view.exists { view.tap() }
        let tapped = Date()
        print("OWED_VIEW_EPOCH: \(String(format: "%.1f", tapped.timeIntervalSince1970))")
        for step in 1...6 {
            let wait = Double(step * 5) - Date().timeIntervalSince(tapped)
            if wait > 0 { Thread.sleep(forTimeInterval: wait) }
            observe(app, "AT\(step * 5)")
            snap(app, "at_\(step * 5)")
        }
        // Back to the shell's top level before the list.
        for _ in 0..<3 where app.buttons["top_bar_back"].firstMatch.exists { app.buttons["top_bar_back"].firstMatch.tap() }
        listLook(app)
    }

    /// One look: the screens in front, the indicator and the banner, as `OWED_<tag>_SCREENS|INDICATOR|BANNER` lines.
    @MainActor
    private func observe(_ app: XCUIApplication, _ tag: String) {
        let screen = shown(app)
        let screens = ["approval_gone", "approval_detail", "notifications_screen", "notifications_archived_screen",
                       "approvals_screen", "messages_screen", "owner_check", "app_lock_screen"].filter { screen[$0] != nil }
        let pill = screen["approvals_pill_urgent"] != nil ? "pill_urgent" : screen["approvals_pill"] != nil ? "pill" : "none"
        let bannerText = screen["arrival_banner"].map { _ -> String in
            let labels = (try? app.descendants(matching: .any)["arrival_banner"].firstMatch.snapshot())
                .map { ordered(under: $0).map(\.label) } ?? []
            return labels.contains { $0.contains("Sign in to ") } ? "sign_in" : "other"
        } ?? "none"
        print("OWED_\(tag)_SCREENS: \(screens.isEmpty ? "none" : screens.joined(separator: ","))")
        print("OWED_\(tag)_INDICATOR: \(pill)")
        print("OWED_\(tag)_BANNER: \(bannerText)")
    }

    /// View on the banner, waited for (up to 8 s) and tapped 1.2 s later: whether the request opens; then back.
    @MainActor
    private func viewOpens(_ app: XCUIApplication, since: Date) {
        let view = app.buttons["View"].firstMatch
        let found = view.waitForExistence(timeout: 8)
        print("OWED_VIEW_BUTTON: \(found ? "yes" : "no")")
        guard found else { return fail(app, "The banner's View was not found.") }
        Thread.sleep(forTimeInterval: 1.2)
        let tappedAt = Date().timeIntervalSince(since)
        if view.exists { view.tap() }
        print("OWED_VIEW_TAPPED_AT: \(String(format: "%.1f", tappedAt))")
        let opened = waitForAny(app, ["approval_detail"], timeout: 15) != nil
        print("OWED_VIEW: \(opened ? "opened" : "not_opened")")
        print("OWED_INDICATOR_AFTER_VIEW: \(indicator(app))")
        snap(app, "after_view")
        if !opened { return fail(app, "View did not open the request.") }
        let back = app.buttons["top_bar_back"].firstMatch
        if back.exists { back.tap() }
    }

    /// Devices & agents → Pair an agent: the link printed for the script (`AGENT_PAIR_LINK`, which the script takes out of
    /// the output), then the phone's six-digit code compared with the connector's (copied to Documents/agent_sas.txt by the
    /// script) before "codes match", no access session, and the pairing confirmed.
    @MainActor
    private func pairAgent(_ app: XCUIApplication) {
        guard openFromDrawer(app, item: "drawer_devices", screen: "devices", what: "Devices & agents") else { return }
        let sas = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Documents/agent_sas.txt")
        try? FileManager.default.removeItem(at: sas)
        // Removed however the test ends, a copy that came late included.
        addTeardownBlock { try? FileManager.default.removeItem(at: sas) }
        tap(app.buttons["pair_new"])
        tap(app.buttons["pair_agent"])
        guard waitForAny(app, ["pair_code"], timeout: 60) != nil else { return fail(app, "No pairing code was shown.") }
        let instead = app.buttons["pair_link_instead"].firstMatch
        if instead.exists { instead.tap() }
        _ = app.descendants(matching: .any)["pair_link"].firstMatch.waitForExistence(timeout: 15)
        var link: String?
        _ = waitUntil(timeout: 10) {
            link = pairLink(app)
            return link != nil
        }
        guard let link else {
            print("AGENT_PAIR: no_link")
            // What the box holds, by size only (no text).
            let box = (try? app.snapshot()).flatMap { r in ordered(under: r).first { $0.identifier == "pair_link" } }
            let sizes = box.map { ([$0] + ordered(under: $0)).map { String($0.label.count) } } ?? []
            print("AGENT_PAIR_LINK_BOX: \(sizes.isEmpty ? "none" : sizes.joined(separator: "_"))")
            return fail(app, "The pairing link was not readable.")
        }
        print("AGENT_PAIR_LINK: \(link)")
        guard waitForAny(app, ["pair_sas", "pair_cannot_compare"], timeout: 180) == "pair_sas" else {
            print("AGENT_PAIR: no_compare")
            return fail(app, "The phone showed no code to compare.")
        }
        let phone = phoneSas(app)
        var agent = ""
        _ = waitUntil(timeout: 120) {
            agent = (try? String(contentsOf: sas, encoding: .utf8)) ?? ""
            return agent.count == 6
        }
        // Only whether they match is ever reported (never either code).
        let match = phone.count == 6 && phone == agent
        print("AGENT_SAS_MATCH: \(agent.count != 6 ? "no_agent_code" : phone.count != 6 ? "no_phone_code" : match ? "yes" : "no")")
        guard match else {
            tap(app.buttons["form_secondary"])
            return fail(app, "The six-digit codes did not match; the pairing was rejected.")
        }
        tapPrimary(app)
        guard app.descendants(matching: .any)["pair_sheet"].waitForExistence(timeout: 15) else {
            return fail(app, "The pairing sheet did not open.")
        }
        tap(app.buttons["pair_session_none"])
        tap(app.buttons["pair_confirm"])
        let done = waitForAny(app, ["pair_paired", "pair_rejected", "pair_ended"], timeout: 90)
        print("AGENT_PAIR: \(done == "pair_paired" ? "paired" : done ?? "none")")
        snap(app, "paired")
        if done != "pair_paired" { fail(app, "The pairing did not complete.") }
        if app.buttons["form_primary"].exists { tapPrimary(app) }
    }

    /// The phone's six-digit code: the first text with six digits in the `pair_sas` box (its label sits on an element
    /// inside it); never reported.
    @MainActor
    private func phoneSas(_ app: XCUIApplication) -> String {
        let box = (try? app.snapshot()).flatMap { r in ordered(under: r).first { $0.identifier == "pair_sas" } }
        return box.map { ([$0] + ordered(under: $0)).map { $0.label.filter(\.isNumber) } }?.first { $0.count == 6 } ?? ""
    }

    /// The pairing link in the `pair_link` box (its longest text); never reported but to the script.
    @MainActor
    private func pairLink(_ app: XCUIApplication) -> String? {
        guard let root = try? app.snapshot() else { return nil }
        guard let box = ordered(under: root).first(where: { $0.identifier == "pair_link" }) else { return nil }
        let texts = ([box] + ordered(under: box)).flatMap { [$0.label, ($0.value as? String) ?? ""] }
        // The longest text in the box (the connector finds the code inside surrounding text itself).
        return texts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { $0.count >= 64 }
            .max { $0.count < $1.count }
    }

    /// The Approvals list: its rows, whether a batch shows, and the rows' key prefixes (`approval_` and four characters).
    @MainActor
    private func listLook(_ app: XCUIApplication) {
        guard openFromDrawer(app, item: "drawer_approvals", screen: "approvals_screen", what: "Approvals") else { return }
        Thread.sleep(forTimeInterval: 2)
        snap(app, "list_after_view")
        guard let root = try? app.snapshot() else { return }
        let ids = ordered(under: root).map(\.identifier)
        let rows = ids.filter {
            $0.hasPrefix("approval_") && !$0.hasPrefix("approval_batch_toggle_") && !$0.hasPrefix("approval_expires")
                && $0 != "approval_detail"
        }
        let batch = ids.filter { $0.hasPrefix("approval_batch_toggle_") }
        let prefixes = rows.map { id -> String in
            let rest = id.dropFirst("approval_".count).prefix(4).lowercased().filter { $0.isLetter || $0 == "_" }
            return "approval_" + rest
        }
        print("OWED_LIST_ROWS: \(rows.count)")
        print("OWED_LIST_BATCH: \(batch.isEmpty ? "no" : "yes")")
        print("OWED_LIST_BATCH_TOGGLES: \(batch.count)")
        print("OWED_LIST_KEYS: \(prefixes.isEmpty ? "none" : prefixes.joined(separator: ","))")
    }

    /// `pill`, `pill_urgent` or `none`.
    @MainActor
    func indicator(_ app: XCUIApplication) -> String {
        let any = app.descendants(matching: .any)
        if any["approvals_pill_urgent"].firstMatch.exists { return "pill_urgent" }
        return any["approvals_pill"].firstMatch.exists ? "pill" : "none"
    }

    /// One ask with notifications off, on the Approvals list: the row comes, no banner for 15 s; on Messages the banner.
    @MainActor
    private func owedList(_ app: XCUIApplication, banner: XCUIElement) {
        guard openFromDrawer(app, item: "drawer_approvals", screen: "approvals_screen", what: "Approvals") else { return }
        let before = rowCount(app)
        print("OWED_ROWS_BEFORE: \(before)")
        print("ARRIVAL_READY: yes")
        let came = waitUntil(timeout: 180) { rowCount(app) > before }
        print("OWED_ROW: \(came ? "shown" : "none")")
        snap(app, "row")
        guard came else { return fail(app, "No new row on Approvals within 3 minutes of the sign-in.") }
        let seen = watch(app, banner: banner, seconds: 15)
        print("OWED_BANNER_ON_LIST: \(seen.isEmpty ? "none" : "shown")")
        if !seen.isEmpty { fail(app, "A banner showed on the Approvals list.") }
        _ = openFromDrawer(app, item: "drawer_messages", screen: "messages_screen", what: "Messages")
        let left = Date()
        let shown = banner.waitForExistence(timeout: 15)
        print("OWED_BANNER_AFTER_LIST: \(shown ? "shown" : "none")")
        print("OWED_BANNER_AFTER_LIST_AT: \(shown ? String(format: "%.1f", Date().timeIntervalSince(left)) : "none")")
        snap(app, "after_list")
        if !shown { return fail(app, "No banner on Messages after leaving the Approvals list.") }
        viewOpens(app, since: left)
    }

    /// One ask (two with [two]) under the account sheet: nothing under it for 30 s; the banner once it is swiped down.
    @MainActor
    private func owedSheet(_ app: XCUIApplication, banner: XCUIElement, two: Bool) {
        tap(app.buttons["top_bar_account"])
        let open = app.buttons["account_lock_vault"].waitForExistence(timeout: 10)
        print("OWED_SHEET: \(open ? "open" : "not_open")")
        guard open else { return fail(app, "The account sheet did not open.") }
        print("ARRIVAL_READY: yes")
        var looks = 0
        var system = false
        var under = false
        // Unlike the daily check, the account sheet leaves the shell visible to XCUITest (the indicator is read under it),
        // so a banner under it would be seen. SpringBoard looked at about every 2 s for the whole 40 s.
        let start = Date()
        var nextLook = start
        while Date().timeIntervalSince(start) < 40 {
            if banner.exists { under = true }
            if Date() >= nextLook {
                looks += 1
                if systemBannerShown(app) { system = true }
                nextLook = nextLook.addingTimeInterval(2)
            }
            Thread.sleep(forTimeInterval: 0.5)
        }
        print("OWED_BANNER_UNDER_SHEET: \(under ? "shown" : "none")")
        print("OWED_SYSTEM_BANNER_UNDER_SHEET: \(system ? "shown" : "none")")
        print("OWED_SYSTEM_BANNER_LOOKS: \(looks)")
        snap(app, "under_sheet")
        if under { fail(app, "The banner showed under the account sheet.") }
        if system { fail(app, "A system notification banner showed.") }
        let pending = pendingShown(app)
        print("OWED_PENDING_UNDER_SHEET: \(pending ? "yes" : "no")")
        if !pending { fail(app, "No ask was waiting under the account sheet; the sign-in did not reach the phone.") }
        closeSheet(app)
        let closed = waitUntil(timeout: 5) { !app.buttons["account_lock_vault"].exists }
        print("OWED_SHEET_CLOSED: \(closed ? "yes" : "no")")
        let closedAt = Date()
        let shown = banner.waitForExistence(timeout: 15)
        print("OWED_BANNER_AFTER_SHEET: \(shown ? "shown" : "none")")
        print("OWED_BANNER_AFTER_SHEET_AT: \(shown ? String(format: "%.1f", Date().timeIntervalSince(closedAt)) : "none")")
        snap(app, "after_sheet")
        if !shown { return fail(app, "No banner after the account sheet closed.") }
        if two {
            let rest = watch(app, banner: banner, seconds: 35)
            print("OWED_BANNER_INTERVALS_AFTER_SHEET: \(Self.intervals(rest))")
        } else {
            viewOpens(app, since: closedAt)
        }
    }

    /// Two asks with notifications on, on Messages: the banners as they come and go, sampled for 60 s from the first,
    /// with SpringBoard looks for a system banner.
    @MainActor
    private func owedTwo(_ app: XCUIApplication, banner: XCUIElement) {
        print("ARRIVAL_READY: yes")
        let first = banner.waitForExistence(timeout: 180)
        print("OWED_FIRST_BANNER: \(first ? "shown" : "none")")
        guard first else { return fail(app, "No banner within 3 minutes of the sign-ins.") }
        snap(app, "first_banner")
        var system = 0
        let seen = watch(app, banner: banner, seconds: 60, startedShown: true) { [self] in
            if systemBannerShown(app) { system += 1 }
        }
        print("OWED_BANNER_INTERVALS: \(Self.intervals(seen))")
        print("OWED_SYSTEM_BANNER: \(system > 0 ? "shown" : "none")")
        if system > 0 { fail(app, "A system notification banner showed.") }
        // Two asks: two banners of 10 s, in turn (one continuous stretch of about 20 s, or two with a gap); more is a
        // repeated banner.
        let total = seen.reduce(0) { $0 + $1.end - $1.start }
        print("OWED_BANNER_SECONDS_TOTAL: \(Int(total.rounded()))")
        if total < 16 || total > 25 { fail(app, "The banners showed for \(Int(total)) s in all, not about 20 s for two asks.") }
    }

    // MARK: - Helpers

    /// When the banner showed during [seconds], as start and end times from the watch's start; [also] runs every 2 s.
    @MainActor
    func watch(
        _ app: XCUIApplication, banner: XCUIElement, seconds: TimeInterval, startedShown: Bool = false,
        also: (() -> Void)? = nil
    ) -> [(start: TimeInterval, end: TimeInterval)] {
        let t0 = Date()
        var out: [(start: TimeInterval, end: TimeInterval)] = []
        var since: TimeInterval? = startedShown ? 0 : nil
        var lastAlso = -10.0
        while Date().timeIntervalSince(t0) < seconds {
            let now = Date().timeIntervalSince(t0)
            let shown = banner.exists
            if shown, since == nil { since = now }
            if !shown, let s = since { out.append((s, now)); since = nil }
            if let also, now - lastAlso >= 2 { lastAlso = now; also() }
            Thread.sleep(forTimeInterval: 0.2)
        }
        if let s = since { out.append((s, Date().timeIntervalSince(t0))) }
        return out
    }

    /// "s-e,s-e" in seconds, or "none".
    static func intervals(_ list: [(start: TimeInterval, end: TimeInterval)]) -> String {
        list.isEmpty ? "none" : list.map { String(format: "%.1f-%.1f", $0.start, $0.end) }.joined(separator: ",")
    }

    /// An ask left waiting by an earlier run waited out (up to its 10 minutes): a new sign-in for the same email would
    /// replace it, and the phone may then show neither. False, with the failure recorded, when it is still there.
    @MainActor
    func earlierAskCleared(_ app: XCUIApplication) -> Bool {
        guard pendingShown(app) else { return true }
        let cleared = waitUntil(timeout: 630) { !pendingShown(app) }
        print("OWED_EARLIER_ASK: \(cleared ? "cleared" : "still_waiting")")
        if !cleared { fail(app, "An earlier ask is still waiting after 10 minutes.") }
        return cleared
    }

    /// Whether the approvals indicator shows a waiting ask.
    @MainActor
    func pendingShown(_ app: XCUIApplication) -> Bool {
        let any = app.descendants(matching: .any)
        return any["approvals_pill"].firstMatch.exists || any["approvals_pill_urgent"].firstMatch.exists
    }

    /// The undecided rows on Approvals (`approval_<key>`; not a batch's toggle or countdown).
    @MainActor
    private func rowCount(_ app: XCUIApplication) -> Int {
        guard let root = try? app.snapshot() else { return 0 }
        return ordered(under: root).filter {
            $0.identifier.hasPrefix("approval_") && !$0.identifier.hasPrefix("approval_batch_toggle_")
                && !$0.identifier.hasPrefix("approval_expires") && $0.identifier != "approval_detail"
        }.count
    }

    /// The account sheet swiped down from its top edge.
    @MainActor
    private func closeSheet(_ app: XCUIApplication) {
        let anchor = ["account_names", "account_details", "account_email"].lazy
            .map { app.descendants(matching: .any)[$0].firstMatch }.first { $0.exists }
        let top = anchor.map { max($0.frame.minY - 30, 60) } ?? 120
        let height = app.frame.height
        let from = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.width / 2, dy: top))
        let to = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.width / 2, dy: height - 20))
        from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .fast, thenHoldForDuration: 0)
    }

    // MARK: - Settings

    /// Settings > Apps > VettID Staging > Notifications > Allow Notifications, set to [on]: "on" or "off" as read back,
    /// or "failed_<step>".
    @MainActor
    func setNotifications(_ on: Bool) -> String {
        let s = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
        s.terminate()
        s.launch()
        guard s.wait(for: .runningForeground, timeout: 15) else { return "failed_launch" }
        let apps = s.staticTexts["Apps"].firstMatch
        guard scrollTo(s, apps, swipes: 12) else { return "failed_apps" }
        apps.tap()
        let name = s.staticTexts["VettID Staging"].firstMatch
        if !scrollTo(s, name, swipes: 3) {
            let search = s.searchFields.firstMatch
            guard search.waitForExistence(timeout: 5) else { return "failed_app_search" }
            search.tap()
            search.typeText("VettID Staging")
            guard name.waitForExistence(timeout: 5) else { return "failed_app" }
        }
        name.tap()
        let notifications = s.staticTexts["Notifications"].firstMatch
        guard scrollTo(s, notifications, swipes: 4) else { return "failed_notifications" }
        notifications.tap()
        let toggle = s.switches["Allow Notifications"].firstMatch
        guard toggle.waitForExistence(timeout: 10) else { return "failed_switch" }
        func isOn() -> Bool { (toggle.value as? String) == "1" }
        if isOn() != on {
            toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
            _ = waitUntil(timeout: 5) { isOn() == on }
        }
        let result = isOn() ? "on" : "off"
        s.terminate()
        return result
    }

    /// Swipes [app] up until [element] is hittable, at most [swipes] times.
    @MainActor
    private func scrollTo(_ app: XCUIApplication, _ element: XCUIElement, swipes: Int) -> Bool {
        if element.waitForExistence(timeout: 5), element.isHittable { return true }
        for _ in 0..<swipes {
            app.swipeUp()
            if element.exists, element.isHittable { return true }
        }
        return false
    }
}
