import Foundation
import Testing

/// The lines that wire Apple push into the app, pinned by their text: one that goes fails here, though the code around it
/// still compiles and every behavior test passes. The sources are reached through `#filePath`: that works on the simulator and
/// on the Mac, not on a phone.
struct PushWiringSourceTests {
    private static var onSimulator: Bool {
        #if targetEnvironment(simulator)
        true
        #else
        false
        #endif
    }

    /// Each of [lines] is a whole code line of [path] (a comment that quotes it does not count).
    private func pinned(_ path: String, _ lines: [String]) throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let code = try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.hasPrefix("//") }
        for line in lines { #expect(code.contains(line), "\(path) lost the line: \(line)") }
    }

    @Test(.enabled(if: PushWiringSourceTests.onSimulator, "the sources are not on a phone"))
    func theCompositionWiresTheRegistrarToTheVaultThePermissionAndTheWipe() throws {
        try pinned("App/Composition/AppComposition.swift", [
            "vault.push = push",
            "notifications.allowedChanged = { push.setAllowed($0) }",
            "push.reset()",
            "requestToken: { UIApplication.shared.registerForRemoteNotifications() },",
            "dropToken: { UIApplication.shared.unregisterForRemoteNotifications() }",
        ])
    }

    @Test(.enabled(if: PushWiringSourceTests.onSimulator, "the sources are not on a phone"))
    func theDelegateGivesTheTokenAndTheChallengeToTheRegistrar() throws {
        try pinned("App/AppDelegate.swift", [
            "AppComposition.shared.push.tokenReceived(Self.hex(deviceToken))",
            "guard case .challenge(let code) = PushPayload.classify(userInfo) else { return .noData }",
            "taken.value = await push.challenge(code)",
        ])
    }

    @Test(.enabled(if: PushWiringSourceTests.onSimulator, "the sources are not on a phone"))
    func theNotificationsTellThePermissionAndHideTheWakeInFront() throws {
        try pinned("App/Composition/AppNotifications.swift", [
            "self?.allowedChanged(Self.allows(s.authorizationStatus))",
            "if PushPayload.suppressedInFront(content.userInfo) { return [] }",
        ])
    }

    /// The notifier asks the extension's ledger before it posts an item (PUSH-GATEWAY §11.2 step 5), and the snapshot answers it.
    @Test(.enabled(if: PushWiringSourceTests.onSimulator, "the sources are not on a phone"))
    func theNotifierAsksTheExtensionsLedgerBeforePosting() throws {
        try pinned("App/Composition/AppNotifications.swift", [
            "alreadyNotified: { [weak self] in await self?.alreadyNotified($0) ?? false }",
            "if PushPayload.isExtensions(content.userInfo) {",
            "let hidden = await notifier?.hides(itemID: id, kind: kind, ref: ref, connectionID: connection) ?? false",
            "if hidden { return [] }",
            "return await present(request, id: id, level: level, posting: nil, extern: notification.request.identifier)",
            "itemID: id, laterAsk: mark.laterAsk, postedAt: postedAt, posting: current, fromExtension: extern != nil",
            "extern != nil ? self?.notifier?.leftUnread(id) != true : (current != nil && self?.posting(id) == current)",
        ])
        try pinned("App/Composition/AppPushSnapshot.swift", [
            "notifications.alreadyNotified = { [weak self] itemID in await self?.alreadyNotified(itemID) ?? false }",
            "return await ledger.contains(itemID)",
        ])
    }
}
