import Foundation
import UIKit
import VettIDAltChan
import VettIDCalls
import VettIDCallsWebRTC
import VettIDData
import VettIDKeys
import VettIDPushSnapshot
import VettIDRelay
import VettIDSettings
import VettIDUI
import VettIDVault

/// The app's dependency wiring (vettid-android's Hilt `AppModule`): the build's environment (IOS-PLAN §5), the keys
/// behind their protocols, the first-run cleanup (§6.1) and the vault manager the screens use. One per process.
@MainActor
final class AppComposition {
    #if VETTID_DEVSTACK_APP
    /// The VettIDDevStack app (DevStack configuration, simulator): the TEST attester, software keys and the dev stack's
    /// addresses (AppDevStack/DevStackWiring.swift, compiled into that target only).
    static let shared = AppComposition(environment: DevStackWiring.environment, wiring: DevStackWiring.wiring())
    #else
    static let shared = AppComposition(environment: .current)
    #endif

    let environment: AppEnvironment
    let protectedData = ProtectedDataMonitor()
    let inbox = SetupLinkInbox()
    /// An invitation link the app was opened with (VAULT-MESSAGING §6.4), waiting for the open app's accept screen.
    let inviteInbox = InviteLinkInbox()
    /// A canary manifest opened with VettID or picked in Settings → Attestation, waiting for the root's dialog.
    let canaryInbox = CanaryManifestInbox()
    let firstRun: FirstRunGate
    /// The app lock's start is under way (``startAppLock()``).
    private var startingAppLock = false
    private var startAppLockAgain = false
    let vault: VaultManager
    /// The app lock (ANDROID-PLAN D6, IOS-PLAN ID17): its key in the Secure Enclave; off where there is none
    /// (``NoAppLockKeys``).
    let appLock: AppLock
    /// The Secure Enclave keys and App Attest, or the refusing placeholder without them.
    let hardware: HardwareKeys
    /// What's new from the release log of the build's channel (RELEASE-UPDATES §5): only the pinned manifest's host.
    let releaseNotes: any ReleaseNotesRepository
    /// A request to open the update screen (fed by the "Vault updates" notification with phase P, IOS-PLAN §6.7).
    let releaseInbox = ReleaseUpdateInbox()
    /// The feed's notifications (IOS-PLAN §6.7): the notifier, the taps, "Show in notifications".
    let notifications = AppNotifications()
    /// Apple push (PUSH-GATEWAY §5, §11.2): this phone's token registered with its vault, at every open of the vault, once the
    /// iPhone allows notifications. Memory only.
    let push: PushRegistrar
    /// The push snapshot for the notification service extension (IOS-PLAN §6.9, 0.1.98): written while Apple push is on, erased as the
    /// vault stops being open.
    let pushSnapshot: AppPushSnapshot
    /// Calls over the open vault (CALLS-PLAN C1), in every configuration: the call logic is built when the vault opens and
    /// stopped when it does not, with the WebRTC media engine, CallKit and the microphone gate.
    let calls: CallsHost
    /// What the phone's network path says (IOS-PLAN §6.6); nil where a build wires its own transport.
    let network: NetworkMonitor?

    /// The app's own wiring: the Secure Enclave and App Attest (or ``NoSecureHardware``), and the build's pinned trust.
    convenience init(environment: AppEnvironment) {
        let trust: AltTrust
        do {
            trust = try environment.trust()
        } catch {
            preconditionFailure("the build's manifest keys do not parse")
        }
        let network = NetworkMonitor()
        self.init(environment: environment, wiring: AppWiring(
            hardware: HardwareKeys.current(protectedData:startOver:),
            transport: HTTPTransport(session: URLSession(configuration: .ephemeral), gate: network.gate),
            trust: trust,
            network: network
        ))
    }

    /// The vault manager's services that the environment and the system provide.
    private static func configureServices(_ config: inout VaultManagerConfig, _ environment: AppEnvironment) {
        config.releaseTagPrefix = environment.releaseTagPrefix
        // IOS-PLAN §6.6: while the app is open the relay WebSocket collects (RELAY-PROTOCOL §6.4); the long-poll is its
        // fallback, and the collection stops when the app leaves the foreground.
        config.collectMode = .webSocket
        // The public votes site (IOS-PLAN §4.16): its own ephemeral session, no cookies, no cache, no redirects.
        config.votesSite = URLSessionVoteSite(base: environment.votesURL)
        // An expensive or constrained path counts as metered (VAULT-MESSAGING 0.83.6 §10.19.6, owner decision a): the download
        // cap of a `gave_up` vote's rows.json.
        config.networkMeter = PathNetworkMeter()
        config.backgroundTasks = SystemBackgroundTasks()
    }

    init(environment: AppEnvironment, wiring: AppWiring) {
        self.environment = environment
        network = wiring.network
        let directory = Self.dataDirectory()
        // Whether a damaged App Attest key record may start over: the vault manager keeps it current.
        let startOver = AttestStartOver()
        let hardware = wiring.hardware(protectedData, startOver)
        self.hardware = hardware
        // The state files' key lives in the push-only keychain access group shared with the notification service extension (IOS-PLAN
        // §6.9, 0.1.98); an install that has it in the app's own group is migrated at its first read.
        let fileKey = KeychainFileKeyHolder(protectedData: protectedData, groups: PushSnapshotGroups.current()?.keychain)
        let snapshot = AppPushSnapshot(groups: PushSnapshotGroups.current(), fileKey: fileKey, protectedData: protectedData)
        pushSnapshot = snapshot
        let keys = VaultKeys(
            appKeys: hardware.appKeys, seedWrap: hardware.seedWrap, wrapped: KeychainWrappedKeyStore(protectedData: protectedData),
            phone: hardware.phone, files: fileKey
        )
        // §6.1: the push snapshot's files first (while the state files' key still exists), then every VettID keychain item, the
        // push-only group's included, then each key source through its protocol; refused while the vault manager's files exist.
        firstRun = FirstRunGate(FirstRunCleanup(
            directory: directory, protectedData: protectedData, erasers: [snapshot.eraser, KeychainEraser()] + hardware.erasers,
            dataFiles: VaultFiles.all(in: directory)
        ))
        let trust = wiring.trust
        let gate = firstRun
        var config = VaultManagerConfig(
            apiOrigin: environment.apiOrigin,
            manifestURL: environment.manifestURL,
            relayURL: environment.relayURL,
            trust: trust,
            transport: wiring.transport,
            directory: directory,
            keys: keys,
            attester: hardware.attester,
            protectedData: protectedData,
            enrolledAttestation: .nitro(roots: trust.nitroRoots),
            deviceName: UIDevice.current.model,
            prepare: { try gate.ensure() },
            wipeTargets: AppWipeTargets(data: directory, hardware: hardware.erasers, snapshot: snapshot.eraser),
            // Settings → Attestation names the environment this build talks to as vettid-android does (`PRODUCTION`, …).
            environment: environment.kind.rawValue.uppercased()
        )
        config.attestStartOver = startOver
        Self.configureServices(&config, environment)
        vault = VaultManager(config: config)
        calls = CallsHost(vault: vault, audio: { RtcCallAudioSession() }, engines: { WebRtcMediaEngineFactory(audioSession: $0) })
        releaseNotes = ReleaseNotesClient(manifestURL: environment.manifestURL)
        let lockStore = FileAppLockStore(directory: directory, keys: fileKey, protectedData: protectedData)
        appLock = AppLock(store: lockStore, keys: hardware.appLock)
        push = Self.pushRegistrar(vault, notifications)
        // Apple push is allowed: the registrar asks for its token, and the snapshot is written (turned on is a state learned).
        notifications.allowedChanged = { [push] in
            push.setAllowed($0)
            snapshot.allowedChanged($0)
        }
        // The photos decoded for the lists are vault content: dropped with the connections (lock, hold) and at a wipe.
        vault.connections.onForgetAll = { ProfilePhotoCache.shared.clear() }
        resetOnWipe()
    }

    /// The push registrar over [vault], for this app's bundle id and APNs environment (``PushEnvironment``), told when the vault opens
    /// and what the iPhone allows ([notifications]).
    private static func pushRegistrar(_ vault: VaultManager, _ notifications: AppNotifications) -> PushRegistrar {
        let push = PushRegistrar(
            vault: vault.pushVaultOps(), appID: Bundle.main.bundleIdentifier ?? "", environment: PushEnvironment.current(),
            // The OS answers in the app delegate (``AppDelegate``): with the token, or not at all.
            requestToken: { UIApplication.shared.registerForRemoteNotifications() },
            // A wipe gives the token back to the OS (PUSH-GATEWAY §11.1 item 4); the vault is sent no `push.unregister`.
            dropToken: { UIApplication.shared.unregisterForRemoteNotifications() }
        )
        vault.push = push
        notifications.allowedChanged = { push.setAllowed($0) }
        return push
    }

    /// A wipe resets what lives in memory: the app lock, a setup link waiting for the welcome screen, a canary manifest
    /// waiting for its dialog or shown in it, "Show in notifications" and a notification's tap waiting for the shell.
    private func resetOnWipe() {
        let lock = appLock
        let inbox = inbox
        let canaryInbox = canaryInbox
        let notifications = notifications
        let push = push
        let snapshot = pushSnapshot
        vault.onWipe {
            snapshot.wiped()
            lock.reset()
            inbox.consume()
            canaryInbox.reset()
            notifications.reset()
            push.reset()
            ProfilePhotoCache.shared.clear()
        }
    }

    /// At launch, before anything else touches a key: protected data is followed, and the first-run cleanup runs
    /// (deferred, and run again before the first key is touched, while the iPhone has not been unlocked since it
    /// started).
    func launch() {
        protectedData.start()
        CanaryManifestFiles.sweepInbox()
        _ = try? firstRun.ensure()
        // The snapshot's hooks first, so that the launch erase below removes the notifications that carry names after it erases.
        pushSnapshot.start(vault: vault, appLock: appLock, previews: notifications.previews, notifications: notifications)
        // A wipe a crash interrupted is finished before anything reads a local file (the app lock's included).
        if firstRun.isOpen {
            vault.resumePendingWipe()
            pushSnapshot.launchErase()
        }
        startAppLock()
        let lock = appLock
        // Covered too while the return's check has not run: a tap decided from UIKit's "became active" can come before it.
        notifications.appCovered = { lock.state == .locked || lock.state == .pending || lock.foregroundCheckPending }
        notifications.lockUp = { lock.state == .locked || lock.state == .pending }
        notifications.start(vault: vault)
        // A change refused later with a wait keeps that wait whichever screen is open, so none sends during it.
        WaitRegistry.shared.follow(vault)
        // The calls follow the vault: built at an open, stopped at a lock or a sign-out; a lock waits for a live call's hang-up.
        calls.start()
    }

    /// Reads the app lock's preferences once the first-run cleanup ran (before it, nothing is read); tried again when the
    /// app becomes active while it is still pending. The lock stays pending only while the iPhone has not been unlocked
    /// since it started: any other failure of the cleanup gives way to the root's screen that says so.
    func startAppLock() {
        guard appLock.state == .pending else { return }
        // A request that comes while a start is under way (the iPhone was unlocked meanwhile) is run again once it ended.
        if startingAppLock {
            startAppLockAgain = true
            return
        }
        startingAppLock = true
        let gate = firstRun
        let lock = appLock
        let vault = vault
        // The cleanup and the reads run off the main actor (the keychain and the files); the lock stays pending until they
        // are done, and the screen shows no lock screen before (chosen; not in the spec).
        Task { [weak self] in
            defer {
                self?.startingAppLock = false
                if self?.startAppLockAgain == true {
                    self?.startAppLockAgain = false
                    self?.startAppLock()
                }
            }
            let cleaned = await Task.detached { Result { try gate.ensure() } }.value
            switch cleaned {
            case .success:
                break
            case .failure(KeysError.unavailable):
                return
            case .failure:
                lock.startFailed()
                return
            }
            vault.resumePendingWipe()
            self?.pushSnapshot.launchErase()
            await lock.startOffMain()
        }
    }

    /// `Application Support/VettID` (IOS-PLAN §6.1), excluded from backups when the files are written.
    private static func dataDirectory() -> URL {
        if let dir = try? AppDirectories.data() { return dir }
        return URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Library/Application Support/\(AppDirectories.dataFolder)")
    }
}

/// What a build composes besides its environment: its keys and attester, its transport and the trust anchors it pins.
struct AppWiring {
    /// The keys and attester, from the protected-data monitor and the App Attest start-over flag.
    let hardware: @MainActor (any ProtectedData, AttestStartOver) -> HardwareKeys
    let transport: HTTPTransport
    let trust: AltTrust
    /// The monitor behind the transport's gate, if the build has one.
    var network: NetworkMonitor?
}

/// ``BackgroundTasks`` over the system's background tasks (as `leaveForeground` asks for them).
struct SystemBackgroundTasks: BackgroundTasks {
    @MainActor func begin(name: String, expiration: @escaping @MainActor () -> Void) -> Int? {
        let id = UIApplication.shared.beginBackgroundTask(withName: name) {
            MainActor.assumeIsolated { expiration() }
        }
        return id == .invalid ? nil : id.rawValue
    }

    @MainActor func end(_ token: Int) {
        UIApplication.shared.endBackgroundTask(UIBackgroundTaskIdentifier(rawValue: token))
    }
}
