#if os(iOS)
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import VettIDData
import VettIDSettings
import VettIDUI

extension EnvironmentValues {
    /// The environment's account site's deletion page (``AccountDeletion/url(origin:)``); nil hides "Delete your VettID account".
    @Entry public var accountDeletionURL: URL?
}

/// What Settings needs from the app shell. Mirrors vettid-android `SettingsHost`.
public struct SettingsHost {
    public var onBack: @MainActor () -> Void = {}
    /// Opens the avatar sheet.
    public var onAccount: @MainActor () -> Void = {}
    public var onOpenAccountSite: @MainActor () -> Void = {}
    public var onVaultStatus: @MainActor () -> Void = {}
    /// Settings → Vault → "Update available": the update screen.
    public var onReleaseUpdate: @MainActor () -> Void = {}
    public var onAttestation: @MainActor () -> Void = {}
    /// Settings → Security → Advanced security.
    public var onAdvancedSecurity: @MainActor () -> Void = {}
    public var onChangePin: @MainActor () -> Void = {}
    /// Settings → Security → Credential.
    public var onCredential: @MainActor () -> Void = {}
    /// Settings → Security → New phone secret (release R).
    public var onNewPhoneSecret: @MainActor () -> Void = {}
    /// Settings → Security → Move to a new phone; nil hides the row.
    public var onTransferOut: (@MainActor () -> Void)?
    /// Settings → Account → Delete vault.
    public var onDeleteVault: @MainActor () -> Void = {}
    /// Settings → Privacy → Shared profile.
    public var onSharedProfile: @MainActor () -> Void = {}
    /// Opens the owner check (VAULT-MESSAGING §3.6.5): [holdOff] true turns the hold off with it (VAULT-MESSAGING §3.6.7).
    public var onOwnerCheck: @MainActor (_ holdOff: Bool) -> Void = { _ in }

    public init() {}
}

/// Settings with its view models, made when it first appears and released (their work cancelled) when the screen goes.
/// Mirrors vettid-android's `SettingsRoute` destination.
public struct SettingsRoute: View {
    private let account: any AccountRepository
    private let vault: any VaultRepository
    private let ownerChecks: any OwnerCheckRepository
    private let appLock: any AppLockSettings
    private let updates: (any ReleaseUpdateRepository)?
    private let promptReason: String
    private let host: SettingsHost
    /// The account site's deletion page, set at the app's root (``AccountDeletion``); nil hides "Delete your VettID account".
    @Environment(\.accountDeletionURL) private var accountDeletionURL
    /// The member's own profile photo on the account card (decoded by the shell, which shows it in the top bar too).
    private let accountPhoto: UIImage?
    /// The app's "Allow screenshots" (IOS-PLAN §4), from the environment; absent in a preview or a test.
    @Environment(ScreenshotAllowance.self) private var screenshots: ScreenshotAllowance?
    /// The app's theme choice (Settings → App → Theme), from the environment; absent in a preview or a test.
    @Environment(ThemeSetting.self) private var theme: ThemeSetting?
    /// What notifications show (Settings → App → "Show in notifications"), from the environment; absent in a preview.
    @Environment(NotificationPreviewsSetting.self) private var previews: NotificationPreviewsSetting?
    /// How the owner is confirmed before the app lock is turned off.
    @Environment(\.vettIDUserPresence) private var presence
    @State private var model: SettingsViewModel?
    @State private var ownerCheck: OwnerCheckSettingsViewModel?

    /// [promptReason]: what the Face ID, Touch ID or passcode prompt says when the app lock is turned on. [updates]: the
    /// release update ("Update available").
    public init(
        account: any AccountRepository,
        vault: any VaultRepository,
        ownerChecks: any OwnerCheckRepository,
        appLock: any AppLockSettings,
        updates: (any ReleaseUpdateRepository)? = nil,
        promptReason: String,
        host: SettingsHost,
        accountPhoto: UIImage? = nil
    ) {
        self.accountPhoto = accountPhoto
        self.account = account
        self.vault = vault
        self.ownerChecks = ownerChecks
        self.appLock = appLock
        self.updates = updates
        self.promptReason = promptReason
        self.host = host
    }

    public var body: some View {
        Group {
            if let model, let ownerCheck {
                SettingsContent(
                    state: model.state, ownerCheck: ownerCheck.state, actions: Self.actions(model, host: host),
                    ownerCheckActions: Self.ownerCheckActions(ownerCheck, host: host), accountPhoto: accountPhoto,
                    accountDeletionURL: accountDeletionURL
                )
            } else {
                // Until the view models are made (the first appearance): the same screen from the repositories, no blank frame.
                SettingsContent(
                    state: SettingsState(
                        account: account.account, appLockOn: appLock.state.isOn, appLockMethod: appLock.method,
                        appLockTimeout: appLock.timeout, screenshotsAllowed: screenshots?.allowed ?? false,
                        screenshotsStayOn: screenshots?.staysOn ?? false, phoneSecret: vault.usesPhoneSecret, update: updates?.offer,
                        theme: theme?.theme ?? .system, notificationPreviews: previews?.previews
                    ),
                    ownerCheck: OwnerCheckSettingsState(view: ownerChecks.ownerCheck), accountPhoto: accountPhoto,
                    accountDeletionURL: accountDeletionURL
                )
            }
        }
        .onAppear {
            if model == nil {
                model = SettingsViewModel(
                    account: account, vault: vault, appLock: appLock, promptReason: promptReason, screenshots: screenshots,
                    updates: updates, theme: theme, previews: previews,
                    confirmPresence: { [presence] reason in await presence(reason) }
                )
                ownerCheck = OwnerCheckSettingsViewModel(repo: ownerChecks)
            }
        }
    }

    static func actions(_ m: SettingsViewModel, host: SettingsHost) -> SettingsActions {
        var a = SettingsActions()
        a.back = host.onBack
        a.account = host.onAccount
        a.vaultStatus = host.onVaultStatus
        a.releaseUpdate = host.onReleaseUpdate
        a.attestation = host.onAttestation
        a.advancedSecurity = host.onAdvancedSecurity
        a.changePin = host.onChangePin
        a.credential = host.onCredential
        a.newPhoneSecret = host.onNewPhoneSecret
        a.transfer = host.onTransferOut
        a.deleteVault = host.onDeleteVault
        a.sharedProfile = host.onSharedProfile
        a.setScreenshotsAllowed = { m.setScreenshotsAllowed($0) }
        a.accountSite = host.onOpenAccountSite
        a.lockVault = { m.lockVault() }
        a.setAppLock = { m.setAppLock($0) }
        a.setAppLockMethod = { m.setAppLockMethod($0) }
        a.setTimeout = { m.setAppLockTimeout($0) }
        a.setTheme = { m.setTheme($0) }
        a.setNotificationPreviews = { m.setNotificationPreviews($0) }
        a.acknowledgeInvalidated = { m.acknowledgeInvalidated() }
        a.dismissAppLockUnavailable = { m.dismissAppLockUnavailable() }
        a.dismissError = { m.dismissError() }
        return a
    }

    static func ownerCheckActions(_ m: OwnerCheckSettingsViewModel, host: SettingsHost) -> OwnerCheckSettingsActions {
        var a = OwnerCheckSettingsActions()
        a.setIntervalHours = { m.setIntervalHours($0) }
        // Off is a check with the hold change (VAULT-MESSAGING §3.6.7); on is a plain setting.
        a.setHold = { on in if on { m.turnHoldOn() } else { host.onOwnerCheck(true) } }
        a.checkNow = { host.onOwnerCheck(false) }
        a.dismissOffer = { m.dismissOffer() }
        a.dismissError = { m.dismissError() }
        a.setIdleLock = { m.setIdleLock($0) }
        a.dismissIdleNote = { m.dismissIdleNote() }
        return a
    }
}

/// Settings → Security → Advanced security with its own view models (the same repositories as Settings; each screen's
/// errors and offers its own), made when it first appears and released when it goes. [onBack]: back to Settings.
/// Mirrors vettid-android's `AdvancedSecurityRoute` destination.
public struct AdvancedSecurityRoute: View {
    private let account: any AccountRepository
    private let vault: any VaultRepository
    private let ownerChecks: any OwnerCheckRepository
    private let appLock: any AppLockSettings
    private let promptReason: String
    private let host: SettingsHost
    private let onBack: @MainActor () -> Void
    @Environment(ScreenshotAllowance.self) private var screenshots: ScreenshotAllowance?
    @Environment(ThemeSetting.self) private var theme: ThemeSetting?
    @Environment(NotificationPreviewsSetting.self) private var previews: NotificationPreviewsSetting?
    @Environment(\.vettIDUserPresence) private var presence
    @State private var model: SettingsViewModel?
    @State private var ownerCheck: OwnerCheckSettingsViewModel?

    public init(
        account: any AccountRepository,
        vault: any VaultRepository,
        ownerChecks: any OwnerCheckRepository,
        appLock: any AppLockSettings,
        promptReason: String,
        host: SettingsHost,
        onBack: @escaping @MainActor () -> Void
    ) {
        self.account = account
        self.vault = vault
        self.ownerChecks = ownerChecks
        self.appLock = appLock
        self.promptReason = promptReason
        self.host = host
        self.onBack = onBack
    }

    public var body: some View {
        Group {
            if let model, let ownerCheck {
                AdvancedSecurityContent(
                    state: model.state, ownerCheck: ownerCheck.state, actions: withBack(SettingsRoute.actions(model, host: host)),
                    ownerCheckActions: SettingsRoute.ownerCheckActions(ownerCheck, host: host)
                )
            } else {
                // Until the view models are made: the same rows from the repositories, no blank frame.
                AdvancedSecurityContent(
                    state: SettingsState(
                        account: account.account, appLockOn: appLock.state.isOn, appLockMethod: appLock.method,
                        appLockTimeout: appLock.timeout, screenshotsAllowed: screenshots?.allowed ?? false,
                        screenshotsStayOn: screenshots?.staysOn ?? false, phoneSecret: vault.usesPhoneSecret
                    ),
                    ownerCheck: OwnerCheckSettingsState(view: ownerChecks.ownerCheck), actions: withBack(SettingsActions())
                )
            }
        }
        .onAppear {
            if model == nil {
                model = SettingsViewModel(
                    account: account, vault: vault, appLock: appLock, promptReason: promptReason, screenshots: screenshots,
                    theme: theme, previews: previews, confirmPresence: { [presence] reason in await presence(reason) }
                )
                ownerCheck = OwnerCheckSettingsViewModel(repo: ownerChecks)
            }
        }
    }

    /// [actions] whose back arrow returns to Settings (Settings' own goes to the start destination).
    private func withBack(_ actions: SettingsActions) -> SettingsActions {
        var a = actions
        a.back = onBack
        return a
    }
}

/// Whether the app came back from the background: an `.active` after a `.background`, never after an `.inactive` alone
/// (Control Center, a notification pulled down, the Face ID sheet), so a fingerprint being read out does not flicker.
struct ForegroundReturn {
    private var wasBackground = false

    /// Notes [phase]; true once per return to `.active` from the background.
    mutating func returned(_ phase: ScenePhase) -> Bool {
        switch phase {
        case .background:
            wasBackground = true
            return false
        case .active:
            defer { wasBackground = false }
            return wasBackground
        default:
            return false
        }
    }
}

/// Vault status with its view model. Mirrors vettid-android's `VaultStatusRoute` destination.
public struct VaultStatusRoute: View {
    private let vault: any VaultRepository
    private let installedFrom: InstalledFrom
    private let onBack: @MainActor () -> Void
    @State private var model: VaultStatusViewModel?
    @Environment(\.scenePhase) private var scenePhase
    @State private var foreground = ForegroundReturn()

    public init(vault: any VaultRepository, installedFrom: InstalledFrom, onBack: @escaping @MainActor () -> Void) {
        self.vault = vault
        self.installedFrom = installedFrom
        self.onBack = onBack
    }

    public var body: some View {
        VaultStatusContent(
            state: model?.state ?? LoadState(), installedFrom: installedFrom, retry: { model?.load() }, onBack: onBack,
            credentialKey: model?.credentialKey ?? .loading, retryCredentialKey: { model?.loadCredentialKey() }
        )
        .onAppear { if model == nil { model = VaultStatusViewModel(vault: vault) } }
        .onChange(of: scenePhase) { _, now in if foreground.returned(now) { model?.sceneBecameActive() } }
    }
}

/// Attestation with its view model. [canary] and [canaryInbox]: the canary manifest, shown when one is installed, and
/// the file importer that hands a picked file to the root's dialog (``CanaryManifestHost``), which asks before anything
/// is installed. The importer's row is shown to every member (chosen; not in the spec: vettid-android has no picker, only
/// the share intent). Mirrors vettid-android's `AttestationRoute` destination.
public struct AttestationRoute: View {
    private let vault: any VaultRepository
    private let canary: (any CanaryManifestRepository)?
    private let canaryInbox: CanaryManifestInbox?
    private let onBack: @MainActor () -> Void
    @State private var model: AttestationViewModel?
    @State private var importing = false
    @Environment(\.vettIDCovered) private var covered

    public init(
        vault: any VaultRepository,
        canary: (any CanaryManifestRepository)? = nil,
        canaryInbox: CanaryManifestInbox? = nil,
        onBack: @escaping @MainActor () -> Void
    ) {
        self.vault = vault
        self.canary = canary
        self.canaryInbox = canaryInbox
        self.onBack = onBack
    }

    public var body: some View {
        AttestationContent(
            state: model?.state ?? LoadState(), onBack: onBack, canary: model?.canary, onRemoveCanary: { model?.removeCanary() },
            onLoadCanary: canaryInbox == nil ? nil : { importing = true }, onRetry: { model?.retry() }, record: model?.record
        )
        .onAppear { if model == nil { model = AttestationViewModel(vault: vault, canary: canary) } }
        .closesWhenCovered { importing = false }
        .fileImporter(isPresented: uncovered($importing, covered: covered), allowedContentTypes: [.json]) { result in
            guard let inbox = canaryInbox else { return }
            let url = try? result.get()
            Task { @MainActor in
                // Read off the main actor, bounded; a file that cannot be read is said so ("It could not be checked").
                let doc = await Task.detached { url.flatMap { try? CanaryManifestInbox.readBounded($0) } }.value
                if let doc { inbox.offer(doc) } else if url != nil { inbox.offerUnreadable() }
            }
        }
    }
}
#endif

#if os(iOS)
/// The name change with its view model, made when it first appears. [onClose] leaves the flow. Mirrors vettid-android's
/// `ChangeNameRoute` destination: back from the PIN and password returns to the names; from the names (or the result) it
/// leaves.
public struct ChangeNameRoute: View {
    private let accounts: any AccountRepository
    private let profiles: any ProfileRepository
    private let onClose: @MainActor () -> Void
    @State private var model: ChangeNameViewModel?

    public init(accounts: any AccountRepository, profiles: any ProfileRepository, onClose: @escaping @MainActor () -> Void) {
        self.accounts = accounts
        self.profiles = profiles
        self.onClose = onClose
    }

    public var body: some View {
        ChangeNameContent(state: model?.state ?? ChangeNameState(account: accounts.account), actions: actions)
            .onAppear { if model == nil { model = ChangeNameViewModel(accounts: accounts, profiles: profiles) } }
    }

    private var actions: ChangeNameActions {
        var a = ChangeNameActions()
        let m = model
        let onClose = onClose
        a.onFirst = { m?.setFirst($0) }
        a.onLast = { m?.setLast($0) }
        a.onNext = { m?.next() }
        a.onPassword = { m?.setPassword($0) }
        a.onSubmit = { pin in
            m?.setPin(pin)
            m?.submit()
        }
        a.onBackToNames = { m?.back() }
        a.onForgetSecrets = { m?.cancel() }
        a.onClose = {
            m?.cancel()
            onClose()
        }
        return a
    }
}

/// Settings → Vault → Change vault PIN with its view model. [fromAttempts]: opened from a notice about recovery
/// attempts (the warning first). Mirrors vettid-android's `ChangePinRoute` destination.
public struct ChangePinRoute: View {
    private let vault: any VaultRepository
    private let fromAttempts: Bool
    private let onClose: @MainActor () -> Void
    private let onReplaceKeys: @MainActor () -> Void
    @State private var model: ChangePinViewModel?

    /// [onReplaceKeys]: "Replace keys" of the question after the change (it opens the replacement of the vault's keys).
    public init(
        vault: any VaultRepository, fromAttempts: Bool = false, onClose: @escaping @MainActor () -> Void,
        onReplaceKeys: @escaping @MainActor () -> Void = {}
    ) {
        self.vault = vault
        self.fromAttempts = fromAttempts
        self.onClose = onClose
        self.onReplaceKeys = onReplaceKeys
    }

    public var body: some View {
        ChangePinContent(
            state: model?.state ?? ChangePinState(withPassword: vault.usesPhoneSecret, fromAttempts: fromAttempts), actions: actions
        )
        .onAppear { if model == nil { model = ChangePinViewModel(vault: vault, fromAttempts: fromAttempts, waits: .shared) } }
    }

    private var actions: ChangePinActions {
        var a = ChangePinActions()
        let m = model
        a.onCurrent = { m?.setCurrent($0) }
        a.onPin = { m?.setPin($0) }
        a.onConfirm = { m?.setConfirm($0) }
        a.onPassword = { m?.setPassword($0) }
        a.onNext = { m?.next() }
        a.onStepBack = { m?.back() }
        a.onForgetSecrets = { m?.forgetSecrets() }
        a.onClose = onClose
        a.onReplaceKeys = { [onReplaceKeys] in
            m?.putAwayReplaceKeys()
            onReplaceKeys()
        }
        a.onNotNow = { m?.putAwayReplaceKeys() }
        a.onLockAndUnlock = { m?.lockAndUnlock() }
        a.offersLockAndUnlock = m?.offersLockAndUnlock ?? false
        return a
    }
}

/// Settings → Security → Credential with its view model. [onOwnerCheck]: turning the backup on asks for the PIN and the
/// password at once (the owner check), so that the sealed copy exists (VAULT-MESSAGING §3.5.6). Mirrors vettid-android's
/// `CredentialRoute` destination.
public struct CredentialRoute: View {
    private let repo: any CredentialRepository
    private let onBack: @MainActor () -> Void
    private let onChangePassword: @MainActor () -> Void
    private let onOwnerCheck: @MainActor () -> Void
    private let more: CredentialRouteLinks
    @State private var model: CredentialViewModel?

    /// [more]: the rotation, the clone alarm and a new credential.
    public init(
        repo: any CredentialRepository,
        onBack: @escaping @MainActor () -> Void,
        onChangePassword: @escaping @MainActor () -> Void,
        onOwnerCheck: @escaping @MainActor () -> Void,
        more: CredentialRouteLinks = CredentialRouteLinks()
    ) {
        self.repo = repo
        self.onBack = onBack
        self.onChangePassword = onChangePassword
        self.onOwnerCheck = onOwnerCheck
        self.more = more
    }

    public var body: some View {
        CredentialContent(state: model?.state ?? CredentialState(), actions: actions)
            .onAppear {
                // Read again on the way back from a screen pushed over it (the rotation and a new credential change the
                // version and the key; chosen, not in the spec).
                if let model { model.refresh() } else { model = CredentialViewModel(repo: repo, waits: .shared) }
            }
            .onChange(of: model?.state.notice) { _, notice in if notice == .backupOn { onOwnerCheck() } }
    }

    private var actions: CredentialActions {
        var a = CredentialActions()
        let m = model
        a.back = onBack
        a.retry = { m?.refresh() }
        a.showWindowDialog = { m?.showWindowDialog($0) }
        a.setWindowPassword = { m?.setWindowPassword($0) }
        a.openWindow = { m?.openWindow() }
        a.closeWindow = { m?.closeWindow() }
        a.setTtl = { m?.setTtl($0) }
        a.setBackup = { m?.setBackup($0) }
        a.dismissNotice = { m?.dismissNotice() }
        a.changePassword = onChangePassword
        a.rotate = more.onRotate
        a.reviewAlarm = more.onReviewAlarm
        a.newCredential = more.onNewCredential
        return a
    }
}

/// Credential → Change password with its view model. Mirrors vettid-android's `CredentialPasswordRoute` destination.
public struct ChangePasswordRoute: View {
    private let repo: any CredentialRepository
    private let vault: any VaultRepository
    private let onBack: @MainActor () -> Void
    private let onReplaceKeys: @MainActor () -> Void
    @State private var model: ChangePasswordViewModel?

    /// [onReplaceKeys]: "Replace keys" of the question after the change (it opens the replacement of the vault's keys).
    public init(
        repo: any CredentialRepository, vault: any VaultRepository, onBack: @escaping @MainActor () -> Void,
        onReplaceKeys: @escaping @MainActor () -> Void = {}
    ) {
        self.repo = repo
        self.vault = vault
        self.onBack = onBack
        self.onReplaceKeys = onReplaceKeys
    }

    public var body: some View {
        ChangePasswordContent(state: model?.state ?? ChangePasswordState(askPin: vault.usesPhoneSecret), actions: actions)
            .onAppear { if model == nil { model = ChangePasswordViewModel(repo: repo, vault: vault, waits: .shared) } }
    }

    private var actions: ChangePasswordActions {
        var a = ChangePasswordActions()
        let m = model
        a.onCurrent = { m?.setCurrent($0) }
        a.onPassword = { m?.setPassword($0) }
        a.onConfirm = { m?.setConfirm($0) }
        a.onSubmit = { pin in
            if let pin { m?.setPin(pin) }
            m?.submit()
        }
        a.onForgetSecrets = { m?.forgetSecrets() }
        a.onBack = onBack
        a.onReplaceKeys = { [onReplaceKeys] in
            m?.putAwayReplaceKeys()
            onReplaceKeys()
        }
        a.onNotNow = { m?.putAwayReplaceKeys() }
        return a
    }
}
#endif

#if os(iOS)
/// Settings → Security → New phone secret with its view model. Mirrors vettid-android's `NewPhoneSecretRoute`
/// destination.
public struct NewPhoneSecretRoute: View {
    private let vault: any VaultRepository
    private let onBack: @MainActor () -> Void
    @State private var model: NewPhoneSecretViewModel?

    public init(vault: any VaultRepository, onBack: @escaping @MainActor () -> Void) {
        self.vault = vault
        self.onBack = onBack
    }

    public var body: some View {
        NewPhoneSecretContent(state: model?.state ?? NewPhoneSecretState(), actions: actions)
            .onAppear { if model == nil { model = NewPhoneSecretViewModel(vault: vault, waits: .shared) } }
    }

    private var actions: NewPhoneSecretActions {
        var a = NewPhoneSecretActions()
        let m = model
        a.onPassword = { m?.setPassword($0) }
        a.onSubmit = { pin in
            m?.setPin(pin)
            m?.submit()
        }
        a.onForgetSecrets = { m?.forgetSecrets() }
        a.onBack = onBack
        return a
    }
}

/// Settings → Account → Delete vault with its view model. After the deletion the root shows the welcome screen (the
/// phase). Mirrors vettid-android's `DeleteVaultRoute` destination.
public struct DeleteVaultRoute: View {
    private let vault: any VaultRepository
    private let onBack: @MainActor () -> Void
    @State private var model: DeleteVaultViewModel?

    public init(vault: any VaultRepository, onBack: @escaping @MainActor () -> Void) {
        self.vault = vault
        self.onBack = onBack
    }

    public var body: some View {
        DeleteVaultContent(state: model?.state ?? DeleteVaultState(), actions: actions)
            .onAppear { if model == nil { model = DeleteVaultViewModel(vault: vault, waits: .shared) } }
    }

    private var actions: DeleteVaultActions {
        var a = DeleteVaultActions()
        let m = model
        a.setPhrase = { m?.setPhrase($0) }
        a.setPassword = { m?.setPassword($0) }
        a.setAcknowledged = { m?.setAcknowledged($0) }
        a.submit = { pin in
            if let pin { m?.setPin(pin) }
            m?.submit()
        }
        a.cancelConfirm = { m?.cancelConfirm() }
        a.confirm = { m?.confirm() }
        a.checkAgain = { m?.checkAgain() }
        a.forgetSecrets = { m?.forgetSecrets() }
        a.back = onBack
        return a
    }
}
#endif
