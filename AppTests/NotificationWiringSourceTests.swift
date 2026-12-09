import Foundation
import Testing

/// The lines that wire the notification taps to the settling second, pinned by their text: a line that goes (or is changed to
/// open live) fails here, though the code around it still compiles and every behavior test passes. The sources are reached
/// through `#filePath`: that works on the simulator and on the Mac, not on a phone.
struct NotificationWiringSourceTests {
    private static var onSimulator: Bool {
        #if targetEnvironment(simulator)
        true
        #else
        false
        #endif
    }

    private func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    /// The code lines of [path]: trimmed, with the comment lines left out.
    private func codeLines(_ path: String) throws -> [String] {
        try source(path).split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.hasPrefix("//") }
    }

    /// Each of [lines] is a whole code line of [path] (a comment that quotes it does not count).
    private func pinned(_ path: String, _ lines: [String]) throws {
        let code = try codeLines(path)
        for line in lines { #expect(code.contains(line), "\(path) lost the line: \(line)") }
    }

    @Test(.enabled(if: NotificationWiringSourceTests.onSimulator, "the sources are not on a phone"))
    func theLockIsReadFromTheAppLock() throws {
        try pinned("App/Composition/AppComposition.swift", [
            "notifications.lockUp = { lock.state == .locked || lock.state == .pending }",
        ])
        // Only that one assignment, in the App's sources: no other one can take its place.
        var assignments = 0
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("App")
        let files = FileManager.default.enumerator(at: app, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? []
        for url in files where url.pathExtension == "swift" {
            let code = try String(contentsOf: url, encoding: .utf8).split(separator: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.hasPrefix("//") }
            assignments += code.filter { $0.hasPrefix("notifications.lockUp =") || $0.contains(".lockUp = {") }.count
        }
        #expect(assignments == 1, "the lock is read from one place: \(assignments)")
    }

    @Test(.enabled(if: NotificationWiringSourceTests.onSimulator, "the sources are not on a phone"))
    func theTapsDecisionIsAppliedWithTheCoverAndTheMark() throws {
        try pinned("App/Composition/AppNotifications.swift", [
            "d, taps: taps, item: item, coverUp: !model.inFront(appLocked: notifications.lockUp()),",
            "model.openNotified(opening.item, settling: opening.settling, approvalKey: opening.approvalKey)",
            "Self.coverCameUp(locked, taps: notifications.taps)",
            "Self.coverCameUp(asked != nil, taps: notifications.taps)",
            "Self.moveHoldChanged(finishing, taps: notifications.taps, update: update)",
            "Self.coverCameUp(notifications.finishingMove(), taps: taps)",
            "finishingMove = { [weak vault] in vault?.finishingMove ?? true }",
            ".modifier(ShellMounted(taps: notifications.taps))",
        ])
    }

    /// The banner's View carries the announced request's key through the tap's decision to the shell.
    @Test(.enabled(if: NotificationWiringSourceTests.onSimulator, "the sources are not on a phone"))
    func theBannersKeyIsHandedFromTheInboxToTheShell() throws {
        try pinned("App/Composition/AppNotifications.swift", [
            "let key = taps.approvalKey",
            "return Opening(item: item, settling: settling, approvalKey: key)",
        ])
        try pinned("Packages/VettIDApprovals/Sources/VettIDApprovals/ArrivalBanner.swift", [
            "taps.offer(c.arrival.itemID, approvalKey: c.arrival.key)",
        ])
    }

    /// The banner's speech depends on three lines: the real announcement, the notifier's answer for an alert, and the live
    /// banner setting behind it. Without them the banner would be silent or speak twice.
    @Test(.enabled(if: NotificationWiringSourceTests.onSimulator, "the sources are not on a phone"))
    func theBannersAnnouncementAndTheNotifiersAnswerAreWired() throws {
        try pinned("App/Composition/AppNotifications.swift", [
            "announce: { Announcer.announce($0, .polite) },",
            "alerted: { [weak self] in await self?.notifier?.takeAlerted($0) ?? false },",
            "return Self.alerts(s.alertSetting, style: s.alertStyle)",
            "let s = await center.notificationSettings()",
        ])
    }

    /// A notification shown while the app is open is presented as `SystemNotificationPoster` says, whatever the in-app banner
    /// shows: the presentation is that call alone, and no banner state is read in `willPresent`.
    @Test(.enabled(if: NotificationWiringSourceTests.onSimulator, "the sources are not on a phone"))
    func willPresentIsThePostersPresentationAlone() throws {
        let code = try codeLines("App/Composition/AppNotifications.swift")
        let start = try #require(code.firstIndex { $0.contains("willPresent notification: UNNotification") })
        let body = Array(code[start...].prefix(5))
        #expect(body.contains("SystemNotificationPoster.presentation(notification.request.content.interruptionLevel)"))
        #expect(!body.contains { $0.contains("arrivals") || $0.contains("bannerShow") || $0.contains("[.list]") })
    }

    @Test(.enabled(if: NotificationWiringSourceTests.onSimulator, "the sources are not on a phone"))
    func theRevealCountsAndTheirBaseAreHandedToTheRequestScreen() throws {
        try pinned("Packages/VettIDShell/Sources/VettIDShellUI/AppShell+Activity.swift", [
            "h.revealed = { model.revealed[key, default: 0] }",
            "h.revealedBase = { model.revealedBase[key, default: 0] }",
        ])
    }

    @Test(.enabled(if: NotificationWiringSourceTests.onSimulator, "the sources are not on a phone"))
    func theReleaseGateMarksTheShellsPath() throws {
        try pinned("App/VettIDApp.swift", [
            ".modifier(GateCoversShell(notifications: notifications) { shell.markApprovalsCovered() })",
            "content.modifier(ShellNotificationsHook(notifications: notifications, model: model, feed: feed, checks: checks))",
            "MoveHoldScope(vault: vault, phase: vault.phase, setupLinkIgnored: $setupLinkIgnored) {",
        ])
    }

    /// A network that comes back asks the one phase reader (IOS-PLAN §6.6), never the vault directly: the only
    /// `vault.refresh()` of the App's sources is the reader's own.
    @Test(.enabled(if: NotificationWiringSourceTests.onSimulator, "the sources are not on a phone"))
    func aNetworkThatComesBackAsksTheOneReader() throws {
        try pinned("App/VettIDApp.swift", [
            "networkRestores: composition.network?.restoreCount",
            ".onChange(of: networkRestores) { Task { await reader.ask() } }",
            "_reader = State(initialValue: PhaseReader(phase: { vault.phase }, refresh: { try? await vault.refresh() }))",
        ])
        var refreshes: [String] = []
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("App")
        let files = FileManager.default.enumerator(at: app, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? []
        for url in files where url.pathExtension == "swift" {
            let code = try String(contentsOf: url, encoding: .utf8).split(separator: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.hasPrefix("//") }
            refreshes += code.filter { $0.contains("vault.refresh()") || $0.contains("vault?.refresh()") }
        }
        #expect(refreshes == [
            "_reader = State(initialValue: PhaseReader(phase: { vault.phase }, refresh: { try? await vault.refresh() }))",
        ], "the phase is read only through the reader: \(refreshes)")
    }

    /// A change of PIN or password refused later with a wait is kept in the app's wait registry from launch, whichever screen
    /// is open.
    @Test(.enabled(if: NotificationWiringSourceTests.onSimulator, "the sources are not on a phone"))
    func decidedRefusalsKeepTheirWaitFromLaunch() throws {
        try pinned("App/Composition/AppComposition.swift", ["WaitRegistry.shared.follow(vault)"])
    }
}
