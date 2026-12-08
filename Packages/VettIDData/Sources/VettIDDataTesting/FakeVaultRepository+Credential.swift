import Foundation
import VettIDData

// TEST ONLY. ``FakeVaultRepository`` as the credential.

extension FakeVaultRepository: CredentialRepository {
    public func status() async throws -> CredentialStatus {
        try call("status")
        var c = credential
        c.alarm = alarm
        return c
    }

    public func openUnlockWindow(password: String) async throws {
        try call("openUnlockWindow")
        lastPassword = password
        unlockWindow = Self.date("2026-10-04T12:05:00Z")
    }

    public func closeUnlockWindow() async throws {
        try call("closeUnlockWindow")
        unlockWindow = nil
    }

    public func changePassword(_ password: String, newPassword: String) async throws {
        try call("changePassword")
        lastPassword = newPassword
    }

    public func changePassword(_ password: String, newPassword: String, pin: String?) async throws {
        lastPasswordChangePin = phoneSecret ? pin : nil
        try await changePassword(password, newPassword: newPassword)
        if phoneSecret { rotateOffered = true } // as the real one (ANDROID-PLAN "Transfer")
    }

    public func rotate(password: String) async throws {
        try call("rotate")
        lastPassword = password
        alarm = nil
        rotateOffered = false
        unlockWindow = nil
    }

    public func newCredential(pin: String, password: String, newPassword: String) async throws {
        try call("newCredential")
        lastPin = pin
        lastPassword = password
        lastNewPassword = newPassword
    }

    public func setBackup(_ on: Bool) async throws {
        try call("setBackup")
        lastBackup = on
        credential.backup = on
    }

    public func setUnlockTtl(seconds: Int) async throws {
        try call("setUnlockTtl")
        credential.unlockTtlSeconds = seconds
    }

    public func confirmAlarm(mine: Bool) async throws {
        try call("confirmAlarm")
        lastAlarmMine = mine
        guard alarm != nil else { throw VaultFailure(.notFound) }
        alarm?.state = CredentialAlarm.stateRotationRequired
    }
}

extension FakeVaultRepository: EnclaveRecordSource {}
