// swiftlint:disable line_length
import CryptoKit
import Foundation
import VettIDCrypto
import VettIDNotify
import VettIDPushSnapshot
import VettIDRelay
import Testing
@testable import VettIDPushWake

/// A fixed state files' key.
struct FixedKey: SnapshotKeyProvider {
    func key() throws -> SymmetricKey { SymmetricKey(data: Array(repeating: 7, count: 32)) }
}

/// Stands in for the Secure Enclave wrap: the "wrapped" seed is the seed itself (tests only).
final class PlainWrapper: SeedCopyWrapper, @unchecked Sendable {
    func wrap(_ seed: [UInt8]) throws -> [UInt8] { seed }
    func unwrap(_ blob: [UInt8]) throws -> [UInt8] { blob }
    func deleteKey() throws {}
}

/// A coordination that never gets the section (the extension then falls back).
struct NeverCoordination: SnapshotCoordination {
    func run<T>(creating: Bool, _ body: () throws -> T) throws -> T { throw PushSnapshotError.coordinationTimeout }
}

final class FakeClock: WakeClock, @unchecked Sendable {
    private let lock = NSLock()
    private var wall = Date()
    private var bootName = "boot-1"
    private var uptime = 1000.0
    func now() -> Date { lock.withLock { wall } }
    func boot() -> String { lock.withLock { bootName } }
    func continuous() -> Double { lock.withLock { uptime } }
    func set(wall: Date? = nil, boot: String? = nil, continuous: Double? = nil) {
        lock.withLock {
            if let wall { self.wall = wall }
            if let boot { bootName = boot }
            if let continuous { uptime = continuous }
        }
    }
}

final class FakeCenter: WakeNotificationCenter, @unchecked Sendable {
    private let lock = NSLock()
    private var shown: [String]
    private(set) var removed: [[String]] = []
    private(set) var added: [WakeNotification] = []
    private var onRemove: (@Sendable () -> Void)?

    init(delivered: [String] = []) { shown = delivered }

    func setOnRemove(_ f: @escaping @Sendable () -> Void) { lock.withLock { onRemove = f } }
    var sweeps: Int { lock.withLock { removed.count } }
    /// Shows a notification that names someone, as the app does while the wake runs.
    func show(_ identifier: String) { lock.withLock { shown.append(identifier) } }
    func deliveredWithNames() async -> [String] { lock.withLock { shown } }
    func removeDelivered(_ identifiers: [String]) {
        let f: (@Sendable () -> Void)? = lock.withLock {
            removed.append(identifiers)
            return onRemove
        }
        f?()
    }

    /// Adds that fail (the center refuses them): nothing is shown, and nothing may be recorded for them.
    var failAdds = false
    /// Told at each add, before it answers (a test's hook: the hand-over has not happened yet, or the app acts).
    private var onAdd: (@Sendable () -> Void)?
    func setOnAdd(_ f: @escaping @Sendable () -> Void) { lock.withLock { onAdd = f } }

    /// Asked at each submit whether a coordinated section is held then (a test's probe, see ``HeldCoordination``).
    private var heldProbe: (@Sendable () -> Bool)?
    private(set) var submittedHeld: [Bool] = []
    /// Whether the answer comes before ``submit(_:completion:)`` returns (an early completion) or after it, on another thread.
    var completesEarly = true
    func setHeldProbe(_ f: @escaping @Sendable () -> Bool) { lock.withLock { heldProbe = f } }

    func submit(_ notification: WakeNotification, completion: @escaping @Sendable (Bool) -> Void) {
        let (hook, fail, probe, early) = lock.withLock { (onAdd, failAdds, heldProbe, completesEarly) }
        if let probe { let held = probe(); lock.withLock { submittedHeld.append(held) } }
        hook?()
        if !fail { lock.withLock { added.append(notification) } }
        if early {
            completion(!fail)
        } else {
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { completion(!fail) }
        }
    }
}

final class FakeRelay: WakeRelaySource, @unchecked Sendable {
    private let lock = NSLock()
    var messages: [RelayMessage] = []
    var failure: (any Error)?
    private(set) var collects = 0
    private(set) var seeds: [[UInt8]] = []
    private(set) var finishes = 0
    func finish() { lock.withLock { finishes += 1 } }

    /// Told at each collect, before it answers (a test's hook: the app acts while the wake collects).
    var onCollect: (@Sendable () -> Void)?

    func collect(relayURL: String, relaySeed: [UInt8]) async throws -> [RelayMessage] {
        onCollect?()
        return try lock.withLock {
            collects += 1
            seeds.append(relaySeed)
            if let failure { throw failure }
            return messages
        }
    }
}

final class Handed: WakeHandOver, @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false
    private(set) var content: WakeNotification?
    private(set) var calls = 0

    /// Whether anything was handed over (the wake's own content included).
    var done: Bool { lock.withLock { claimed } }
    var isDone: Bool { done }

    func handOver(_ notification: WakeNotification?) -> Bool {
        lock.withLock {
            calls += 1
            guard !claimed else { return false }
            claimed = true
            content = notification
            return true
        }
    }
}

/// A phone and a vault with a session between them, a snapshot, and the fakes.
final class WakeFixture: @unchecked Sendable {
    let directory: URL
    let store: PushSnapshotStore
    let relay = FakeRelay()
    let center = FakeCenter()
    let clock = FakeClock()
    let wrapper = PlainWrapper()
    let vaultEpoch: Epoch
    let vaultRelay = Ed25519PrivateKey.generate()
    let sessions: String
    let seed = Array(repeating: UInt8(9), count: 32)
    var capture: SnapshotCapture
    private var counter = 0

    init(
        previews: PushPreviews = .names, unlockID: String? = "unlock-1", coordination: any SnapshotCoordination = NoCoordination()
    ) throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("vettid-wake-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent(PushSnapshotStore.directoryName, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        store = PushSnapshotStore(directory: directory, keys: FixedKey(), wrapper: wrapper, coordination: coordination)
        // A session between a phone (the initiator) and a vault (the responder).
        let phone = Ed25519PrivateKey.generate()
        let phoneKem = try KemPrivateKey.generate()
        let phoneRelay = Ed25519PrivateKey.generate()
        let vaultIk = Ed25519PrivateKey.generate()
        let vaultKem = try KemPrivateKey.generate()
        let now = Date()
        let i = try Initiator.create(
            InitiatorConfig(
                purpose: .app, ctx: "vault-0001", identity: phone, staticKem: phoneKem.publicKey,
                relay: RelayAddr(url: "https://relay.example", mailbox: Mailbox.id(phoneRelay.publicKey), pk: phoneRelay.publicKey),
                token: "v4.public." + "dGVzdA", apiKey: nil, responderIk: vaultIk.publicKey, responderEk: vaultKem.publicKey,
                responderRelayKey: vaultRelay.publicKey, policy: .vaultToDevice, now: now
            )
        )
        let pending = try PendingInit.open(i.envelope, lookup: { $0 == vaultKem.publicKey.kid ? vaultKem : nil }, now: now)
        let (responder, resp) = try pending.respond(
            ResponderConfig(
                identity: vaultIk, token: "v4.public." + "dGVzdA", policy: .vaultToDevice, collectSender: phoneRelay.publicKey, now: now
            )
        )
        let result = try i.handleResp(resp, collectSender: vaultRelay.publicKey, now: now)
        let fin = try responder.handleFin(result.fin, collectSender: phoneRelay.publicKey, now: now)
        vaultEpoch = fin.epoch
        let keyring = Keyring()
        keyring.activate(result.epoch, now: now)
        sessions = Base64s.encodeStd(try keyring.exportReceiveOnly())
        capture = try store.storeKeys(
            PushKeysInput(
                sessions: sessions, relayURL: "https://relay.example", vaultRelayKey: Base64s.encodeStd(vaultRelay.publicKey),
                relaySeed: seed, previews: previews, unlockID: unlockID
            )
        )
        clock.set(wall: now)
    }

    var processor: WakeProcessor { WakeProcessor(store: store, wrapper: wrapper, relay: relay, center: center, clock: clock) }

    func names() -> PushNames {
        PushNames(
            connections: [
                PushConnectionName(id: "c1", first: "Sam", last: "Lee", display: "Sam Lee"),
                PushConnectionName(id: "c2", first: "Ana", last: "Ruiz", display: "Ana"),
            ],
            devices: [PushDeviceName(id: "d1", name: "iPad")]
        )
    }

    /// The vault opens: the open part is written (expiry in an hour, the cover far ahead on this boot).
    func openVault(previews: PushPreviews = .names, expires: TimeInterval = 3600, cover: PushCover? = PushCover(boot: "boot-1", at: 5000)) throws {
        let input = PushOpenInput(
            unlockID: "unlock-1", expiresAt: clock.now().addingTimeInterval(expires), names: names(), cover: cover, previews: previews
        )
        #expect(try store.writeOpen(input, capture: capture, mode: .create) == .written)
    }

    var generation: UInt64? { try? store.capture()?.generation }
    var hasOpen: Bool { FileManager.default.fileExists(atPath: directory.appendingPathComponent(PushSnapshotStore.openName).path) }

    // MARK: Messages from the vault

    func deliver(_ type: String, body: String, exp: Date? = nil, msgID: String = UUID().uuidString) throws {
        counter += 1
        let inner = Inner(id: Ulid.new(), type: type, ts: clock.now(), exp: exp, body: Array(body.utf8))
        let payload = try vaultEpoch.seal(inner)
        relay.messages.append(
            RelayMessage(
                msgID: msgID, depositedAt: "2026-12-22T12:00:00Z", sender: RelayAuth.encodeKey(vaultRelay.publicKey), jti: nil,
                payload: payload
            )
        )
    }

    func feed(
        _ id: String, kind: String, connection: String? = nil, ref: String? = nil, status: String = "active", priority: String = "normal",
        count: Int? = nil
    ) throws {
        var o = #"{"item_id":"\#(id)","seq":\#(counter + 1),"kind":"\#(kind)","at":"2026-12-22T12:00:00Z","status":"\#(status)","priority":"\#(priority)""#
        if let connection { o += #","connection_id":"\#(connection)""# }
        if let ref { o += #","ref":"\#(ref)""# }
        if let count { o += #","count":\#(count)"# }
        try deliver("feed.event", body: o + "}")
    }

    func message(connection: String, id: String, text: String, direction: String = "in") throws {
        try deliver(
            "message.new",
            body: #"{"connection_id":"\#(connection)","message_id":"\#(id)","direction":"\#(direction)","text":"\#(text)","sent_at":"x"}"#
        )
    }

    func held(messages: Int = 3, requests: Int = 1, msgID: String = UUID().uuidString) throws {
        try deliver(
            "vault.held",
            body: #"{"deadline":"2026-12-22T00:00:00Z","waiting":{"messages":\#(messages),"requests":\#(requests),"calls":0,"other":0}}"#,
            msgID: msgID
        )
    }

    func locking(unlockID: String, reason: String? = nil, exp: Date? = nil, msgID: String = UUID().uuidString) throws {
        let r = reason.map { #","reason":"\#($0)""# } ?? ""
        try deliver("vault.locking", body: #"{"unlock_id":"\#(unlockID)"\#(r)}"#, exp: exp ?? clock.now().addingTimeInterval(60), msgID: msgID)
    }

    @discardableResult
    func wake() async -> Handed {
        let out = Handed()
        await processor.run(out)
        return out
    }
}

// swiftlint:enable line_length
