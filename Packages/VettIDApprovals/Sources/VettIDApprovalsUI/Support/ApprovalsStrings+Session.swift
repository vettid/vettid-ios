import Foundation

extension ApprovalsStrings {
    // An access-session request (ANDROID-PLAN 0.1.116 §4 "Approvals for devices and agents", AA5): vettid-android's
    // `approvals_session_*` texts.

    /// A session request's title: [device] starts the sentence.
    static func sessionTitle(_ device: String) -> String {
        String(localized: "approvals_session_title", defaultValue: "\(device) asks for access", bundle: .module)
    }

    /// A session request's row line: [kind] ("Agent"), then the length it asked for ("for 1 hour").
    static func sessionFor(_ kind: String, _ length: String) -> String {
        String(localized: "approvals_session_for", defaultValue: "\(kind) · for \(length)", bundle: .module)
    }

    static func sessionAllowFor(_ device: String) -> String {
        String(localized: "approvals_session_allow_for", defaultValue: "Allow \(device) to act for you for:", bundle: .module)
    }

    static var sessionAgentNote: String {
        String(localized: "approvals_session_agent_note", defaultValue: "It can use only the permissions you gave it.", bundle: .module)
    }

    /// A length under a minute (vettid-android `approvals_duration_seconds`).
    static func durationSeconds(_ count: Int) -> String {
        String(localized: "approvals_duration_seconds", defaultValue: "\(count) seconds", bundle: .module)
    }

    static var sessionAllow: String { String(localized: "approvals_session_allow", defaultValue: "Allow", bundle: .module) }

    static func sessionAllowed(_ until: String) -> String {
        String(localized: "approvals_session_allowed", defaultValue: "Access allowed until \(until)", bundle: .module)
    }

    static var sessionAllowedPlain: String {
        String(localized: "approvals_session_allowed_plain", defaultValue: "Access allowed", bundle: .module)
    }
}
