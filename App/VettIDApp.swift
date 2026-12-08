import Combine
import SwiftUI
import UIKit
import VettIDAltChan
import VettIDCalls
import VettIDCallsUI
import VettIDCallsWebRTC
import VettIDConnections
import VettIDData
import VettIDOnboarding
import VettIDOnboardingUI
import VettIDSettings
import VettIDSettingsUI
import VettIDShell
import VettIDShellUI
import VettIDUI

@main
struct VettIDApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    /// Settings → App → Theme: stored on this phone, applied everywhere at once.
    @State private var theme = ThemeSetting(launchOverride: Self.launchTheme)
    /// "Allow screenshots" (ID10): on from the start only in the development builds, whose screens are screenshotted.
    @State private var screenshots = ScreenshotAllowance(onByDefault: AppEnvironment.current.kind.screenshotsByDefault)

    /// Debug builds: `-vettid.theme dark|light` at launch (screenshots), shown but not stored.
    private static var launchTheme: ThemePreference? {
        #if DEBUG
        UserDefaults.standard.string(forKey: "vettid.theme").flatMap(ThemePreference.init(rawValue:))
        #else
        nil
        #endif
    }

    var body: some Scene {
        WindowGroup {
            RootView(environment: .current, composition: .shared, themeMode: themeMode)
                .vettIDTheme(theme.theme.mode)
                .environment(screenshots)
                .environment(theme)
                .environment(AppComposition.shared.notifications.previews)
                .privacyShield()
        }
    }

    /// The debug gallery's theme chips change what is shown, never the member's stored choice.
    private var themeMode: Binding<ThemeMode> {
        let theme = theme
        return Binding(get: { theme.theme.mode }, set: { theme.show(ThemePreference($0)) })
    }
}

/// vettid-android `MainActivity`'s `toMode` and `toPreference`: the stored choice and the theme it applies.
extension ThemePreference {
    var mode: ThemeMode {
        switch self {
        case .system: .system
        case .light: .light
        case .dark: .dark
        }
    }

    init(_ mode: ThemeMode) {
        switch mode {
        case .system: self = .system
        case .light: self = .light
        case .dark: self = .dark
        }
    }
}

/// The root: onboarding while nothing is set up or setup is under way (IOS-PLAN §8 I1.6), the unlock, the owner check and
/// the stuck screens (I1.7), the app's shell (I1.8), all under the app lock (ID17). Debug builds can open the debug catalog
/// from it.
struct RootView: View {
    let environment: AppEnvironment
    let composition: AppComposition
    @Binding var themeMode: ThemeMode
    @Environment(\.scenePhase) private var scenePhase
    @Environment(ScreenshotAllowance.self) private var screenshots

    var body: some View {
        AppLockGate(lock: composition.appLock, themeMode: themeMode) {
            #if DEBUG
            DebugCatalog(themeMode: $themeMode) { appRoot }
            #else
            appRoot
            #endif
        }
        // The calls' own window: the call screen and the microphone dialogs over everything but the app lock (IOS-PLAN §6.6).
        .callsWindow(
            composition.calls, themeMode: themeMode,
            hiddenFromAccessibility: composition.appLock.state == .locked || composition.appLock.state == .pending,
            videoView: { CallVideoView.make() }, screenshots: screenshots
        )
        // The app lock's settings could not be read at launch (the iPhone not unlocked since it started): read again.
        .onChange(of: scenePhase) { _, now in if now == .active { composition.startAppLock() } }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
            composition.startAppLock()
        }
    }

    private var appRoot: some View {
        AppRoot(
            environment: environment, vault: composition.vault, inbox: composition.inbox, canaryInbox: composition.canaryInbox,
            appLock: composition.appLock, releaseNotes: composition.releaseNotes, releaseInbox: composition.releaseInbox,
            inviteInbox: composition.inviteInbox, notifications: composition.notifications, calls: composition.calls,
            networkRestores: composition.network?.restoreCount
        )
    }
}

/// Follows the vault manager's phase (vettid-android `VettIdApp`'s root): the phase is read at start; a setup link the
/// app was opened with goes to the onboarding flow, which redeems it only while nothing is set up.
struct AppRoot: View {
    let environment: AppEnvironment
    let vault: VaultManager
    let inbox: SetupLinkInbox
    let canaryInbox: CanaryManifestInbox
    let appLock: AppLock
    /// What's new from the channel's release log (RELEASE-UPDATES §5).
    let releaseNotes: any ReleaseNotesRepository
    let releaseInbox: ReleaseUpdateInbox
    /// An invitation link the app was opened with (VAULT-MESSAGING §6.4): the open app's accept screen takes it.
    let inviteInbox: InviteLinkInbox
    /// The feed's notifications: the screen in front, a tap waiting for the shell, the permission.
    let notifications: AppNotifications?
    /// Calls over the open vault: the Call button of a connection's page; nil in the debug catalog's previews.
    let calls: CallsHost?
    /// How many times a network came back (nil without a network monitor): each time, a phase that could not be read for want
    /// of one is read again.
    let networkRestores: Int?
    /// Where the member is in the open app, kept while the check past the deadline covers it.
    @State private var shell: ShellModel
    /// The last phase shown before "Finish the move" began (``RootHold``).
    @State private var held: AppPhase
    /// The banner areas (the move notices, the shell's banners) share a third of the screen.
    @State private var banners = BannerBudget()
    /// A setup link was opened on a phone that already has a vault: said once.
    @State private var setupLinkIgnored = false
    /// The one read of the phase at a time, whoever asks.
    @State private var reader: PhaseReader
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    /// "Allow screenshots" (IOS-PLAN §4): it ends when the vault is no longer open, and after its hour.
    @Environment(ScreenshotAllowance.self) private var screenshots

    init(
        environment: AppEnvironment, vault: VaultManager, inbox: SetupLinkInbox, canaryInbox: CanaryManifestInbox, appLock: AppLock,
        releaseNotes: any ReleaseNotesRepository, releaseInbox: ReleaseUpdateInbox, inviteInbox: InviteLinkInbox,
        notifications: AppNotifications? = nil, calls: CallsHost? = nil, networkRestores: Int? = nil
    ) {
        self.networkRestores = networkRestores
        self.environment = environment
        self.vault = vault
        self.inbox = inbox
        self.canaryInbox = canaryInbox
        self.appLock = appLock
        self.releaseNotes = releaseNotes
        self.releaseInbox = releaseInbox
        self.inviteInbox = inviteInbox
        self.notifications = notifications
        self.calls = calls
        _held = State(initialValue: vault.phase)
        _reader = State(initialValue: PhaseReader(phase: { vault.phase }, refresh: { try? await vault.refresh() }))
        _shell = State(initialValue: ShellModel(account: vault, vault: vault, ownerChecks: vault.ownerChecks))
    }

    var body: some View {
        // A canary manifest handed to the app is asked about over whatever is shown (VAULT-RELEASES §10.1 step 9).
        CanaryManifestHost(inbox: canaryInbox, repo: vault.canary, ready: shownPhase == .unlocked) {
            // IOS-PLAN §4.4 (1): the vault does not count this phone as its credential's holder; over whatever sent the
            // request, which stays. Nothing is erased.
            // The notices of a move are the root's, above every phase (vettid-android `VettIdApp`).
            MoveHoldScope(vault: vault, phase: vault.phase, setupLinkIgnored: $setupLinkIgnored) {
                content.credentialRequiredCover(
                    vault.credentialRequired, onRetry: { vault.credentialRequiredTryAgain() },
                    onLock: { Task { try? await vault.lock() } }
                )
            }
            // The whole screen, so that the banner budget measures the window and not what the content leaves.
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .bannerBudgetRoot(banners)
        }
            // The vault's time scale for every failure text below (STAGING-TIME-SCALE §5.2).
            .environment(\.vettIDTimeScale, vault.timeScale)
            // The daily check covering the shell closes the root's own presentations too (the move's sheet, the canary alert).
            // The same for the credential-required cover: the root's presentations (the move's sheet, the canary alert) are
            // outside the subtree it covers, so they close for it here.
            .environment(\.vettIDCovered, (shownPhase == .unlocked && shell.checkCovers) || vault.credentialRequired)
            // The launch read goes through the same guard as "Try again" and the foreground: one read at a time.
            .task { await reader.ask() }
            // A network that comes back reads a phase that could not be read for want of one (IOS-PLAN §6.6): through the same
            // reader, so it never runs beside another read.
            .onChange(of: networkRestores) { Task { await reader.ask() } }
            // A start before the first unlock (or while the iPhone was locked) read nothing: read again once the app is
            // active and protected data is available (IOS-PLAN §6.1, §6.3).
            .onChange(of: scenePhase) { _, now in
                switch now {
                case .active:
                    // An allowance whose hour ended while the iPhone slept ends now.
                    screenshots.check()
                    vault.onForeground()
                    retryRefresh()
                case .background:
                    leaveForeground()
                default:
                    break
                }
            }
            .onReceive(Self.protectedDataAvailable) { _ in
                // What could not be read before the first unlock (the owner check kept on the phone) is read now.
                vault.reloadLocalState()
                retryRefresh()
            }
            // A lock (or anything that leaves the open app) starts the next open afresh, as vettid-android's new shell does.
            .onChange(of: vault.phase) { _, now in
                // "Finish the move" locks and unlocks the vault under the screen that asked: the root stays as it was until the
                // outcome (vettid-android `holdsRoot`).
                if !vault.finishingMove { held = now }
                if Self.dropSetupLink(phase: now, inbox: inbox) { setupLinkIgnored = true }
                closeIfNotOpen()
            }
            .onChange(of: vault.finishingMove) { _, finishing in
                if !finishing { held = vault.phase; closeIfNotOpen() }
            }
            // SwiftUI hands Universal Links (`applinks:`) here too, as well as the `vettid` scheme and opened files.
            .onOpenURL { url in
                // An invitation is kept until the vault is open (``OpenedLink``).
                switch OpenedLink.route(url) {
                case .invite(let link): inviteInbox.offer(link)
                case .setup(let link):
                    // A phone with a vault has no use for a setup link: said, not kept for a later setup.
                    inbox.offer(link)
                    if Self.dropSetupLink(phase: vault.phase, inbox: inbox) { setupLinkIgnored = true }
                case .other: openFile(url)
                }
            }
    }

    /// The phase the root shows: the vault's, or while the move finishes the one before it.
    private var shownPhase: AppPhase {
        RootHold.shown(phase: vault.phase, held: held, finishingMove: vault.finishingMove)
    }

    /// A lock (or anything that leaves the open app) starts the next open afresh and ends the screenshot allowance, unless
    /// the root is held.
    private func closeIfNotOpen() {
        // A secret item value copied while open does not outlive the vault's lock (IOS-PLAN §6.5, §6.9).
        if vault.phase != .unlocked {
            SecurePasteboard.clearIfOwn()
            // The profile photos decoded for the lists are vault data: none outlives the lock.
            ProfilePhotoCache.shared.clear()
        }
        guard vault.phase != .unlocked, !RootHold.holds(phase: vault.phase, finishingMove: vault.finishingMove) else { return }
        shell.reset()
        AcceptedScans.reset()
        // A wait the vault asked for outlives a screen and a lock; it ends at a wipe, `.signedOut` (chosen; not in the spec).
        if Self.waitsEnd(with: vault.phase) { WaitRegistry.shared.clearAll() }
        // The vault is no longer open (locked, signed out, unreachable): the allowance ends.
        screenshots.vaultClosed()
    }

    private func openFile(_ url: URL) {
        if let doc = CanaryManifestFiles.receive(url) {
            // A file opened with VettID: only verified and shown; nothing is installed before the member confirms.
            canaryInbox.offer(doc)
        } else if url.isFileURL {
            // A file that cannot be read is said so, as Settings' "Load a manifest" does ("It could not be checked").
            canaryInbox.offerUnreadable()
        }
    }

    private static var protectedDataAvailable: NotificationCenter.Publisher {
        NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)
    }

    private func retryRefresh() {
        Task { await reader.ask() }
    }

    /// IOS-PLAN §6.6: what is in flight (a lock's first attempt, the outbox, a vote window's lock) is finished in a
    /// background task, within the time iOS gives it, then the collection stops (not when the app came back meanwhile). At the task's expiration the
    /// collection stops at once, the work is cancelled and the task ended. Nothing assumes it ran longer.
    private func leaveForeground() {
        let app = UIApplication.shared
        let background = BackgroundTask()
        let remaining = app.backgroundTimeRemaining
        // A margin before iOS's own end, and never more than half a minute (chosen; not in the spec).
        let seconds = remaining.isFinite ? min(max(remaining - 5, 1), 25) : 25
        // This leaving, by the returns counted so far: a later leaving's expiration is its own.
        let began = vault.foregroundReturns
        let work = Task { @MainActor in
            await vault.onBackground(budget: .seconds(seconds), began: began)
            background.end(app)
        }
        background.id = app.beginBackgroundTask(withName: "vault-background") {
            MainActor.assumeIsolated {
                // The collection stops before the app is suspended, not in the cancelled work's own time.
                vault.backgroundExpired(began: began)
                work.cancel()
                background.end(app)
            }
        }
    }

    private func openPortal() {
        if let url = URL(string: environment.apiOrigin) { openURL(url) }
    }

    @ViewBuilder private var content: some View {
        // A release update under way, or its outcome, is shown over every phase until it is left (ANDROID-PLAN "Vault
        // update").
        if vault.phase == .deleting {
            // IOS-PLAN §4.2: a vault being deleted is shown over everything else (no update, no unlock).
            VaultDeletingFlow(account: vault) { openPortal() }
        } else if vault.releaseUpdate.progress != nil {
            ReleaseUpdateFlowRoute(updates: vault.releaseUpdate)
        } else {
            phaseContent
        }
    }

    /// The move's repository, once `VaultManager` adopts ``MoveRepository`` (IOS-PLAN §8 I3.3a): until then none, and the
    /// transfer is not offered. Read through the protocol, so that this compiles before and after.
    private var move: (any MoveRepository)? { (vault as any VaultRepository) as? any MoveRepository }

    /// The onboarding flow's later screens: the recovery, the transfer from the old phone and the move's last screen when the
    /// move repository is there.
    private var onboardingRoutes: OnboardingRoutes {
        move.map { OnboardingRoutes.moves(move: $0, vault: vault, account: vault) } ?? .pending
    }

    @ViewBuilder private var phaseContent: some View {
        switch shownPhase {
        case .signedOut, .setup:
            OnboardingFlow(account: vault, vault: vault, inbox: inbox, routes: onboardingRoutes) { openPortal() }
        case .starting:
            StartingScreen(reread: Self.tryAgain(reader))
        case .unreachable:
            UnreachableFlow(account: vault, timeScale: vault.timeScale, reread: Self.tryAgain(reader)) { openPortal() }
        case .locked:
            UnlockFlow(vault: vault, account: vault, ownerCheck: vault.ownerChecks, releaseNotes: releaseNotes) { openPortal() }
        case .deleting:
            VaultDeletingFlow(account: vault) { openPortal() }
        case .unlocked:
            // The check past the deadline closes whatever the shell had open (the drawer, the sheet, an asked check), so
            // that nothing of it comes back for a moment afterwards.
            OwnerCheckGateView(
                vault: vault, path: shell.path, onGated: { shell.shown() }, onCovered: { shell.checkCovers = $0 }
            ) { gate, now in
                let screen = OpenAppScreen.of(behind: vault.releaseUpdate.behind, checking: vault.releaseUpdate.checking)
                switch screen {
                case .releaseGate, .releaseCheck:
                    // Until the vault is on the current release (owner decision 2026-11-17), only its update and the ways to
                    // leave it. Inside the owner check's gate: the update asks for the check first when it is due. What the
                    // notifications said is taken away, as when the app is covered.
                    ReleaseRequiredGate(
                        updates: vault.releaseUpdate, ownerCheck: vault.ownerChecks, notes: releaseNotes, vault: vault,
                        account: vault, credential: vault, checking: screen == .releaseCheck,
                        checkFailure: vault.releaseUpdate.checkFailure,
                        onTryAgain: { Task { await vault.releaseUpdate.refreshOffer() } }
                    ) { openPortal() }
                    .environment(\.accountDeletionURL, AccountDeletion.url(origin: environment.apiOrigin))
                    .modifier(GateCoversShell(notifications: notifications) { shell.markApprovalsCovered() })
                case .shell:
                    AppShell(
                        account: vault, vault: vault, ownerChecks: vault.ownerChecks, credential: vault, profiles: vault.profiles,
                        appLock: appLock, model: shell, gate: gate, now: now,
                        version: .of(Bundle.main.infoDictionary ?? [:]), installedFrom: InstalledFromBuild.current,
                        promptReason: AppLockTexts.reason, canary: vault.canary, canaryInbox: canaryInbox,
                        releaseUpdates: vault.releaseUpdate, releaseNotes: releaseNotes, releaseInbox: releaseInbox,
                        connections: vault.connections, connectionRequests: vault.connections, inviteInbox: inviteInbox,
                        messages: vault.messages, attachments: vault.attachments, feed: vault.feed, approvals: vault.approvals,
                        history: vault.history, historyExport: vault.historyExport, items: vault.items, sharing: vault.sharing,
                        votes: vault.votes, devices: vault.devices, itemWays: vault.itemWays, pairing: vault.pairing, move: move,
                        calls: calls.map { ShellCalls($0) }, arrivals: notifications?.arrivals
                    ) { openPortal() }
                    .environment(\.accountDeletionURL, AccountDeletion.url(origin: environment.apiOrigin))
                    .modifier(OptionalNotificationsHook(
                        notifications: notifications, model: shell, feed: vault.feed, checks: vault.ownerChecks
                    ))
                }
            }
        }
    }
}

/// ``ShellNotificationsHook`` when the app has notifications (not in the debug catalog's previews).
struct OptionalNotificationsHook: ViewModifier {
    let notifications: AppNotifications?
    let model: ShellModel
    let feed: FeedManager
    let checks: OwnerCheckManager

    func body(content: Content) -> some View {
        if let notifications {
            content.modifier(ShellNotificationsHook(notifications: notifications, model: model, feed: feed, checks: checks))
        } else {
            content
        }
    }
}

/// The daily owner check before any other use of the open app (VAULT-MESSAGING §3.6.5): past the deadline (re-read as
/// time passes, so that the deadline gates on its own) or after an unlock that cancelled a recovery whose check did not
/// pass, the check screen covers the shell (so that nothing of the vault under it is visible or reachable, and the
/// shell's sheets and dialogs close; the shell and its screens' state are kept, ``CoveredByCheck``), never dismissible; otherwise [content], with the owner check at that moment for the
/// shell's banners (the early warning, the hold-off indicator, the notices, the presence notice). Where the member was
/// is kept above it (``ShellModel``). Mirrors vettid-android `OwnerCheckGate`.
struct OwnerCheckGateView<Content: View>: View {
    let vault: VaultManager
    /// The screens pushed over the destination (``ShellModel/path``): a change means the member left the screen they were
    /// on, which opens a check that waited (``OwnerCheckDeferral``).
    var path: [ShellRoute] = []
    /// The check covers the shell.
    var onGated: @MainActor () -> Void = {}
    /// Whether the check covers the shell now (for the root's own presentations, which sit beside the gate).
    var onCovered: @MainActor (Bool) -> Void = { _ in }
    @ViewBuilder let content: (OwnerCheckGate, Date) -> Content
    /// The check screen was opened and is not done yet: it stays until the member goes on, so that a check that passed
    /// with the presence not recorded shows its notice (VAULT-MESSAGING §11.14.5), as vettid-android's route does until `onDone`.
    @State private var checking = false
    @State private var deferral = OwnerCheckDeferral()
    /// The check covered the shell: nothing under it (a screen registering input) takes it away until it is passed or no
    /// longer due.
    @State private var latch = OwnerCheckLatch()
    /// Bumped to decide again outside the timeline's tick.
    @State private var refresh = 0
    /// The screens holding input, which a due check waits on (``OwnerCheckDeferral``).
    @State private var input = InputInProgress()
    @Environment(\.scenePhase) private var scenePhase

    /// How often the deadline is compared with the clock (vettid-android: 15 s).
    static var tick: TimeInterval { 15 }

    var body: some View {
        TimelineView(.periodic(from: .now, by: Self.tick)) { context in
            let checks = vault.ownerChecks
            let _ = refresh // swiftlint:disable:this redundant_discardable_let
            let gate = OwnerCheckGate.of(
                checks.ownerCheck, now: Date(), notices: checks.notices, presenceUnrecorded: checks.presenceUnrecorded,
                timeScale: vault.timeScale
            )
            let raw = deferral.covers(
                gated: gate.gated, input: input.active, deadline: gate.deadline, now: Date(),
                opened: checking || checks.checkAfterCancel
            )
            let covered = latch.covered(raw)
            // The shell stays in the tree under the check, so that its navigation and the view models of its screens (an
            // item or rule being edited, a message being written) are kept; the cover hides it and takes its input.
            ZStack {
                content(gate, context.date)
                    .environment(\.vettIDInput, input)
                    .modifier(CoveredByCheck(covered: covered))
                if covered {
                    OwnerCheckFlow(mode: .gated, repo: checks, vault: vault) {
                        checking = false
                        latch.release()
                        checks.consumeCheckAfterCancel()
                    }
                    .onAppear {
                        checking = true
                        onGated()
                    }
                    .zIndex(1)
                }
            }
            .onChange(of: raw, initial: true) { _, now in latch.observe(now) }
            .onChange(of: gate.gated, initial: true) { _, now in
                deferral.gateChanged(gated: now, now: context.date)
                if !now { latch.release() }
            }
            .onChange(of: path) { _, _ in deferral.screenChanged(gated: gate.gated) }
            .onChange(of: scenePhase) { _, now in
                deferral.scene(now, gated: gate.gated)
                // Decided again at once on a return, whatever the timeline's tick.
                refresh += 1
            }
            .onChange(of: covered, initial: true) { _, now in onCovered(now) }
            // The gate leaves with the open app (a lock, say): nothing is covered then.
            .onDisappear { onCovered(false) }
        }
    }
}

/// When a due daily check opens (VAULT-MESSAGING §3.6.5, "the check opens when you leave this screen"; §3.6.5 also
/// forbids showing cached vault content): at once, except while a screen holds input the member has not saved or sent
/// (an item or rule being edited, a message or photos being written, a form with typed fields: ``View/holdsInput(_:)``).
/// Over such a screen it waits until the member leaves it (the input goes with it), leaves it for a deeper screen
/// (any change of the pushed screens) or returns to the app from the background, or until ``limit`` has passed since
/// the check came due, whichever is first; the input is kept under the cover. Agreed with vettid-android, which follows
/// (its `AppShell` today defers by screen with `armed`, set by a change of the back stack entry or by ON_START while the
/// check is due, and has no limit).
/// Only screens that hold input in progress defer it; any other screen is covered at once, so no cached vault content stays
/// on show while the vault is held (VAULT-MESSAGING §3.6.5). The screens declare their input (chosen; not in the spec).
struct OwnerCheckDeferral: Equatable {
    /// How long a due check waits over a screen with input in progress before it covers it anyway, the input kept
    /// (chosen; not in the spec: 5 minutes, agreed with vettid-android, which follows).
    static let limit: TimeInterval = 5 * 60

    /// Everything that arms or times the check is state of the gate view, so that a change decides again.
    private(set) var armed = false
    /// The app went to the background and has not come back to the foreground yet: `.inactive` to `.active` (Control Center,
    /// a permission prompt, the app lock's Face ID) is not a return.
    private(set) var wasBackground = false
    /// When the check was first seen due. The limit is measured from the vault's deadline, or from this when it is earlier
    /// (the vault says the check is held while the phone's clock has not reached the deadline).
    private(set) var dueSince: Date?

    /// Whether the check covers the shell: [opened] (the check screen is up and not done, or one was sent after an
    /// unlock that cancelled a recovery: at once), or due and not waiting on [input]. Waiting ends when the member leaves
    /// the screen or returns from the background (``armed``), or at the limit after the check came due. Pure: the gate
    /// latches the answer (a check that covered stays until it is passed).
    func covers(gated: Bool, input: Bool, deadline: Date?, now: Date, opened: Bool) -> Bool {
        if opened { return true }
        guard gated else { return false }
        if !input || armed { return true }
        let since = [deadline, dueSince].compactMap { $0 }.min()
        return since.map { now >= $0.addingTimeInterval(Self.limit) } ?? false
    }

    /// The member left the screen (the pushed screens changed).
    mutating func screenChanged(gated: Bool) { if gated { armed = true } }

    /// The scene's phase changed: a return to the foreground from the background arms a due check.
    mutating func scene(_ phase: ScenePhase, gated: Bool) {
        if phase == .background { wasBackground = true }
        if phase == .active, wasBackground {
            wasBackground = false
            screenChanged(gated: gated)
        }
    }

    /// The check became due or is no longer due.
    mutating func gateChanged(gated: Bool, now: Date) {
        if gated {
            if dueSince == nil { dueSince = now }
        } else {
            armed = false
            dueSince = nil
        }
    }
}

/// A check that covered the shell stays until it is passed or no longer due: nothing under it (a screen registering input
/// in the same frame, a view appearing) takes it away. State of the gate view, so that a change decides again.
struct OwnerCheckLatch: Equatable {
    private(set) var latched = false

    func covered(_ raw: Bool) -> Bool { raw || latched }

    mutating func observe(_ raw: Bool) { if raw { latched = true } }

    mutating func release() { latched = false }
}

/// What the daily owner check does to the shell under it (VAULT-MESSAGING §3.6.5; vettid-android `clearAndSetSemantics`):
/// nothing of it is seen, read by VoiceOver, touched or typed into, and its sheets and dialogs close
/// (``EnvironmentValues/vettIDCovered``), while the views and their state stay, so that what the member had entered is
/// there after the check. Secret fields keep their value in memory only, as before; nothing is stored.
struct CoveredByCheck: ViewModifier {
    let covered: Bool
    /// A cover above this one (``View/credentialRequiredCover``) stays: this only adds to it, never lifts it.
    @Environment(\.vettIDCovered) private var outer
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content
            .environment(\.vettIDCovered, covered || outer)
            // To the screens the shell is as if in the background while the check covers it: the typed secrets and the
            // revealed values go as they do there (IOS-PLAN §6.3), and nothing is announced or notified. Drafts of
            // non-secret input stay.
            .environment(\.scenePhase, covered ? .background : scenePhase)
            .disabled(covered)
            .allowsHitTesting(!covered)
            .accessibilityHidden(covered)
            .opacity(covered ? 0 : 1)
            // No field of the shell keeps the keyboard.
            .onChange(of: covered) { _, now in
                if now { UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil) }
            }
    }
}

/// One background task's identifier, ended once.
@MainActor
final class BackgroundTask {
    var id: UIBackgroundTaskIdentifier = .invalid

    func end(_ app: UIApplication) {
        guard id != .invalid else { return }
        app.endBackgroundTask(id)
        id = .invalid
    }
}
