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

    private func pinned(_ path: String, _ lines: [String]) throws {
        let text = try source(path)
        for line in lines { #expect(text.contains(line), "\(path) lost: \(line)") }
    }

    @Test(.enabled(if: NotificationWiringSourceTests.onSimulator, "the sources are not on a phone"))
    func theLockIsReadFromTheAppLock() throws {
        try pinned("App/Composition/AppComposition.swift", [
            "notifications.lockUp = { lock.state == .locked || lock.state == .pending }",
        ])
    }

    @Test(.enabled(if: NotificationWiringSourceTests.onSimulator, "the sources are not on a phone"))
    func theTapsDecisionIsAppliedWithTheCoverAndTheMark() throws {
        try pinned("App/Composition/AppNotifications.swift", [
            "coverUp: !model.inFront(appLocked: notifications.lockUp())",
            "model.openNotified(opening.item, settling: opening.settling)",
            "Self.coverCameUp(locked, taps: notifications.taps)",
            "Self.coverCameUp(asked != nil, taps: notifications.taps)",
            ".modifier(ShellMounted(taps: notifications.taps))",
        ])
    }

    @Test(.enabled(if: NotificationWiringSourceTests.onSimulator, "the sources are not on a phone"))
    func theReleaseGateMarksTheShellsPath() throws {
        try pinned("App/VettIDApp.swift", [
            "GateCoversShell(notifications: notifications) { shell.markApprovalsCovered() }",
        ])
    }
}
