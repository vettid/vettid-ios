import Foundation
import Testing
@testable import VettIDData
import VettIDDataTesting
@testable import VettIDVault

/// The push snapshot's capture is taken, and awaited, before the request that tells the app the vault's state goes out
/// (IOS-PLAN §6.9, 0.1.98), and a status read says when it has finished. (A read of an unlocked vault sends nothing the fake counts, so the order against a request
/// is held by the awaiting call itself: the read does not start before the hook returns.)
@MainActor
@Suite(.serialized) struct PushSnapshotHookOrderTests {
    let service: FakeVaultService
    let phone: TestVaultPhone
    let pin = "402817"

    init() throws {
        service = try FakeVaultService()
        phone = try TestVaultPhone(service: service)
    }

    @MainActor final class Log {
        var events: [String] = []
    }

    @Test func aStatusReadWaitsForTheCaptureAndThenSaysItIsLearnt() async throws {
        defer { phone.close() }
        let m = phone.manager
        _ = try await m.redeemSetupCode(.secret(service.secret))
        try await m.enroll(pin: pin) { _ in }
        try await m.createCredential(password: "correct horse battery", backup: true, pin: pin) { _ in }
        try await m.finishSetup()
        // The opening's own reads have finished (waited for, not guessed: a loaded machine takes seconds).
        await m.listsRead?.value
        try await Task.sleep(for: .milliseconds(800))
        let log = Log()
        let service = service
        m.pushHooks.beforeLearning = { [log] in
            let seen = service.requestsSeen.count
            log.events.append("capture-begins")
            try? await Task.sleep(for: .milliseconds(150))
            // No request went out while the capture was being taken.
            log.events.append(service.requestsSeen.count == seen ? "capture-before-request" : "request-raced-the-capture")
            return .none
        }
        m.pushHooks.learnt = { [log] in log.events.append("learnt") }
        try await m.refresh()
        #expect(log.events == ["capture-begins", "capture-before-request", "learnt"])
    }

    /// Every unlock request awaits the capture first: the unlock screen's path, "Finish the move"'s and the release update's (both of
    /// its unlocks) all go through `unlockOutcome`, which holds the await before anything is sent. Pinned in the source (a run of the
    /// whole flow here made the release-vote tests, which run beside it, time out).
    @Test func everyUnlockPathAwaitsTheCaptureInUnlockOutcome() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let vault = root.appendingPathComponent("Sources/VettIDData/Vault")
        func text(_ name: String) throws -> String { try String(contentsOf: vault.appendingPathComponent(name), encoding: .utf8) }
        let unlock = try text("VaultManager+Unlock.swift")
        let start = try #require(unlock.range(of: "func unlockOutcome("))
        let body = String(unlock[start.lowerBound...])
        let hook = try #require(body.range(of: "await pushHooks.beforeLearning?()"))
        let once = try #require(body.range(of: "await unlockOnce("))
        #expect(hook.lowerBound < once.lowerBound, "the capture is awaited before the unlock is sent")
        // The callers of the unlock request all reach it through `unlockOutcome` and send nothing themselves.
        for name in ["VaultManager+Keep.swift", "VaultManager+ReleaseUpdate.swift"] {
            let source = try text(name)
            #expect(!source.contains("unlockOnce("), "\(name) goes through unlockOutcome")
            #expect(source.contains("unlockOutcome("))
        }
    }
}
