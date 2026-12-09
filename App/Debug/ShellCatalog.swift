#if DEBUG
import SwiftUI
import VettIDAttestation
import VettIDData
import VettIDKeys
import VettIDOnboarding
import VettIDSettings
import VettIDSettingsUI
import VettIDShell
import VettIDShellUI
import VettIDUI

/// Debug only: the app's shell (the drawer, the owner check's banners, the avatar sheet, a destination still to come) and
/// Settings with Vault status, Attestation, the name change, the shared profile, the PIN change and the Credential screen, in each of their
/// states with sample data, for the screen catalog and the previews. Fixed states with actions that do nothing. The release check refuses its strings.
enum ShellCatalog {
    struct Entry: Identifiable, Sendable {
        let id: String
        let title: String
        let screen: Screen
    }

    enum Screen: Sendable {
        case drawer
        case comingLater(TopLevelDestination)
        case help
        case banners(OwnerCheckGate)
        case accountSheet(AccountInfo?)
        case settings(SettingsState, OwnerCheckSettingsState)
        case advancedSecurity(SettingsState, OwnerCheckSettingsState)
        case vaultStatus(LoadState<VaultOverview>, InstalledFrom)
        case attestation(LoadState<AttestationInfo>, EnclaveRecord?)
        /// Attestation on a canary phone (VAULT-RELEASES §10.1 step 9): the installed test release manifest.
        case attestationCanary(LoadState<AttestationInfo>, CanaryManifestView)
        /// The canary manifest dialog over the shell.
        case canaryDialog(CanaryManifestPrompt)
        case changeName(ChangeNameState)
        case changePin(ChangePinState)
        case credential(CredentialState)
        case changePassword(ChangePasswordState)
        case newPhoneSecret(NewPhoneSecretState)
        case deleteVault(DeleteVaultState)
        case rotate(RotateState)
        case alarm(AlarmState)
        case newCredential(NewCredentialState)
        /// Settings with Allow screenshots' confirmation shown.
        case advancedSecurityAskScreenshots(SettingsState)
        /// The shared profile and the profile photo's camera (VAULT-MESSAGING §10.8).
        case sharedProfile(SharedProfileState)
        case photoCapture(PhotoCaptureState)
    }

    static let now = Date(timeIntervalSince1970: 1_791_384_000)

    static let member = AccountInfo(
        emailHint: "a***@example.com", state: "member", accountStatus: "active",
        subscription: SubscriptionInfo(
            typeName: "Annual", status: "active", paid: true, expiresAt: now.addingTimeInterval(86_400 * 200)
        ),
        votingRights: true, firstName: "Ada", lastName: "Lovelace", email: "ada@example.com"
    )

    static let overview = VaultOverview(
        vaultID: "0123456789abcdef0123456789abcdef", state: "unlocked",
        release: ReleaseInfoView(number: 3, status: "active", endsAt: nil, newestActive: 4, notice: "update_available"),
        lastRelease: 3, recoveryState: nil, provisional: false, devices: 2, connections: 5,
        recovery: RecoveryStatusView(state: "armed", used: 0, counterUnavailable: false)
    )

    static let ownerCheck = OwnerCheckView(state: .ok, deadline: now.addingTimeInterval(20 * 3_600), intervalSeconds: 86_400)

    static let entries: [Entry] = shellEntries + settingsEntries + canaryEntries + flowEntries

    /// A canary manifest of serial 2 signed by production key A, listing release 1 deprecated and release 2 active.
    static let canary = CanaryManifestView(
        serial: 2, keyID: "4353463f85c4012f", sha256: String(repeating: "ab", count: 32),
        releases: [release(1, "deprecated"), release(2, "active")]
    )

    private static func release(_ n: UInt64, _ status: String) -> ReleaseView {
        ReleaseView(
            number: n, pcr0: String(repeating: n < 10 ? "0\(n)" : String(n % 100), count: 48), status: status, endsAt: nil,
            notes: "https://vettid.org/security/releases/\(n)/"
        )
    }

    private static var canaryEntries: [Entry] {
        let production = AttestationInfo.iPhone(
            environment: "PRODUCTION", appAttest: AppAttestInfo(accepted: true), lastRelease: 1,
            lastReleaseFingerprint: "0101 0101 0101 0101"
        )
        return [
            Entry(
                id: "attestation_canary", title: "Attestation: test release manifest",
                screen: .attestationCanary(LoadState(loading: false, value: production), canary)
            ),
            Entry(id: "canary_confirm", title: "Test release manifest: confirm", screen: .canaryDialog(.confirm(canary))),
            Entry(
                id: "canary_refused", title: "Test release manifest: refused",
                screen: .canaryDialog(.refused(code: CanaryManifestCodes.signature))
            ),
            Entry(id: "canary_installed", title: "Test release manifest: installed", screen: .canaryDialog(.installed(canary))),
        ]
    }

    private static var shellEntries: [Entry] {
        let notice = OwnerCheckNotice(itemID: "1", kind: "owner_check.failed", ref: "pin", at: now, urgent: true)
        return [
            Entry(id: "drawer", title: "Drawer open", screen: .drawer),
            Entry(id: "messages", title: "Messages: coming later", screen: .comingLater(.messages)),
            Entry(id: "help", title: "Help", screen: .help),
            Entry(id: "banners", title: "Banners: warning, hold off, presence", screen: .banners(OwnerCheckGate(
                gated: false, warning: true, holdOff: true, deadline: now.addingTimeInterval(1_800),
                holdOffUntil: now.addingTimeInterval(86_400 * 3), presenceUnrecorded: true
            ))),
            Entry(id: "banner_notice", title: "Banners: a failed check, and more", screen: .banners(OwnerCheckGate(
                gated: false, warning: false, holdOff: false, notices: [notice, notice]
            ))),
            Entry(id: "sheet_member", title: "Avatar sheet: a member", screen: .accountSheet(member)),
            Entry(
                id: "sheet_waiting", title: "Avatar sheet: no snapshot yet",
                screen: .accountSheet(AccountInfo(emailHint: "a***@example.com"))
            ),
        ]
    }

    private static var settingsEntries: [Entry] {
        var lockOn = SettingsState(account: member, appLockOn: true, appLockMethod: .passcode, appLockTimeout: .oneMinute)
        lockOn.appLockInvalidated = true
        var holdOff = OwnerCheckSettingsState(view: ownerCheck)
        holdOff.view?.hold = false
        holdOff.view?.holdOffUntil = now.addingTimeInterval(86_400 * 7)
        holdOff.view?.intervalSeconds = 4 * 3_600
        let failure = SettingsState(account: member, error: .network, appLockUnavailable: true)
        let iPhone = AttestationInfo.iPhone(
            environment: "debug", appAttest: AppAttestInfo(accepted: true), lastRelease: 3,
            lastReleaseFingerprint: "a3a3 a3a3 a3a3 a3a3"
        )
        let loaded = LoadState(loading: false, value: overview)
        return [
            Entry(id: "settings", title: "Settings", screen: .settings(SettingsState(account: member), .init(view: ownerCheck))),
            Entry(id: "settings_lock_on", title: "Settings: app lock on, hold off", screen: .settings(lockOn, holdOff)),
            Entry(id: "settings_failures", title: "Settings: failures", screen: .settings(failure, OwnerCheckSettingsState())),
            Entry(id: "settings_release_r", title: "Settings: phone secret, dark theme", screen: .settings(
                SettingsState(account: member, phoneSecret: true, theme: .dark), OwnerCheckSettingsState()
            )),
            Entry(
                id: "advanced_security", title: "Advanced security",
                screen: .advancedSecurity(
                    SettingsState(account: member), .init(view: ownerCheck, idleLock: IdleLockSetting(seconds: 604_800))
                )
            ),
            Entry(
                id: "advanced_security_all", title: "Advanced security: app lock on, hold off, phone secret",
                screen: .advancedSecurity(
                    SettingsState(account: member, appLockOn: true, appLockTimeout: .oneMinute, phoneSecret: true), holdOff
                )
            ),
            Entry(
                id: "advanced_security_no_check", title: "Advanced security: no owner check yet",
                screen: .advancedSecurity(SettingsState(account: member), OwnerCheckSettingsState())
            ),
            Entry(id: "status", title: "Vault status", screen: .vaultStatus(loaded, InstalledFromBuild.current)),
            Entry(id: "status_apple", title: "Vault status: from Apple", screen: .vaultStatus(loaded, .apple)),
            Entry(id: "status_loading", title: "Vault status: loading", screen: .vaultStatus(LoadState(), .apple)),
            Entry(id: "status_failed", title: "Vault status: failed", screen: .vaultStatus(.init(loading: false, error: .network), .apple)),
        ] + attestationEntries(iPhone)
    }

    /// The screen for [entry], with actions that do nothing.
    @MainActor @ViewBuilder
    static func screen(_ entry: Entry) -> some View {
        let chrome = ShellChrome(accountName: "Ada Lovelace", onMenu: {}, onAvatar: {})
        switch entry.screen {
        case .drawer:
            DrawerContainer(isOpen: .constant(true)) {
                VettIDDrawerSheet(
                    sections: TopLevelDestination.drawerSections(), selectedKey: "messages", versionLabel: "VettID 2.0.0 (1)"
                ) { _ in }
            } content: {
                ComingLaterScreen(destination: .messages, chrome: chrome)
            }
        case .comingLater(let d):
            ComingLaterScreen(destination: d, chrome: chrome)
        case .banners(let gate):
            VStack(spacing: 0) {
                OwnerCheckBanners(gate: gate, now: now, onCheckNow: {}, onHoldOn: {}, onDismissNotices: {})
                ComingLaterScreen(destination: .messages, chrome: chrome)
            }
        case .accountSheet(let account):
            AccountSheet(account: account, now: now, onLockVault: {}, onOpenPortal: {})
        case .settings(let state, let ownerCheck):
            SettingsContent(state: state, ownerCheck: ownerCheck, now: now)
        case .vaultStatus(let state, let installedFrom):
            VaultStatusContent(state: state, installedFrom: installedFrom)
        case .attestation(let state, let record):
            AttestationContent(state: state, onLoadCanary: {}, record: record, copy: { _ in })
        case .attestationCanary(let state, let canary):
            AttestationContent(state: state, canary: canary, onLoadCanary: {})
        case .canaryDialog(let prompt):
            ComingLaterScreen(destination: .messages, chrome: chrome)
                .canaryManifestDialog(prompt, ready: true, onConfirm: {}, onDismiss: {})
        case .changeName, .changePin, .credential, .changePassword, .newPhoneSecret, .deleteVault, .advancedSecurityAskScreenshots, .rotate,
             .alarm, .newCredential, .help, .sharedProfile, .photoCapture, .advancedSecurity:
            flowScreen(entry.screen)
        }
    }
}

/// Debug-only: the shell and Settings in each of their states (``ShellCatalog``). Opened from the screen catalog, or at
/// launch with `-vettid.start shell`.
struct ShellCatalogScreen: View {
    let onBack: @MainActor () -> Void
    @State private var shown: String?

    var body: some View {
        DetailScaffold(onBack: onBack) {
            ScrollView {
                VStack(spacing: 0) {
                    LargeTitle("Shell and settings")
                    SettingsGroup {
                        ForEach(ShellCatalog.entries) { entry in
                            SettingsRow(entry.title) { shown = entry.id }
                                .accessibilityIdentifier("catalog_shell_\(entry.id)")
                        }
                    }
                }
            }
        }
        .navigationDestination(item: $shown) { id in
            if let entry = ShellCatalog.entries.first(where: { $0.id == id }) {
                ShellCatalog.screen(entry)
                    .overlay(alignment: .topTrailing) {
                        IconButton(.close, label: "Close") { shown = nil }.padding(.horizontal, Spacing.xs)
                    }
                    .toolbar(.hidden, for: .navigationBar)
            }
        }
    }
}

#Preview("Shell and settings") {
    TabView {
        ForEach(ShellCatalog.entries) { entry in
            ShellCatalog.screen(entry).tabItem { Text(verbatim: entry.title) }
        }
    }
    .tabViewStyle(.page)
    .vettIDTheme(.dark)
}
extension ShellCatalog {
    /// Attestation in detail (ANDROID-PLAN 0.1.124): no verification yet, every check passed, a failed check, and a
    /// release refused after every check passed.
    static func attestationEntries(_ iPhone: AttestationInfo) -> [Entry] {
        let at = Date(timeIntervalSince1970: 1_791_384_000)
        var info = iPhone
        info.appVersion = "1.0 (42)"
        info.osVersion = "26.1"
        info.releaseTagPrefix = "release/staging/"
        let state = LoadState(loading: false, value: info)
        let passed = record(at, passed: AttestationCheck.allCases.count)
        var refused = passed
        refused.refusal = .olderRelease
        let failed = record(at, passed: 3, failed: true)
        let logFailed = record(at, passed: 1, failed: true)
        let logNotChecked = record(at, passed: AttestationCheck.allCases.count, logged: false)
        return [
            Entry(id: "attestation", title: "Attestation: not verified yet", screen: .attestation(state, nil)),
            Entry(id: "attestation_passed", title: "Attestation: every check passed", screen: .attestation(state, passed)),
            Entry(id: "attestation_failed", title: "Attestation: the signature failed", screen: .attestation(state, failed)),
            Entry(id: "attestation_refused", title: "Attestation: refused, an older release", screen: .attestation(state, refused)),
            Entry(
                id: "attestation_log_failed", title: "Attestation: the release log failed", screen: .attestation(state, logFailed)
            ),
            Entry(
                id: "attestation_log_not_checked", title: "Attestation: the release log not checked",
                screen: .attestation(state, logNotChecked)
            ),
        ]
    }

    /// A sample record of [passed] checks passed (the next one failed when [failed]), with the values read so far; the
    /// release log entry once line 2 passed, unless the build did not check the log ([logged] false).
    private static func record(_ at: Date, passed: Int, failed: Bool = false, logged: Bool = true) -> EnclaveRecord {
        var r = EnclaveRecord(at: at, passed: passed, failed: failed)
        r.manifestKeyID = "1edbb48b6669decd"
        r.manifestSerial = 7
        if logged, passed >= 2 {
            r.loggedEntry = LoggedEntry(
                host: "rekor.sigstage.dev", logID: Array(repeating: 0xa5, count: 32), logIndex: 987_654_321,
                integratedTime: at.addingTimeInterval(-7_200)
            )
        }
        guard passed >= 4 else { return r }
        r.pcr0 = String(repeating: "03", count: 48)
        r.pcr1 = String(repeating: "11", count: 48)
        r.pcr2 = String(repeating: "22", count: 48)
        r.attestedAt = at.addingTimeInterval(-3_600)
        r.notAfter = at.addingTimeInterval(20 * 3_600)
        if passed == AttestationCheck.allCases.count {
            r.releaseNumber = 3
            r.releaseStatus = .active
        }
        return r
    }
}
#endif
