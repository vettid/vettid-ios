import Foundation
import VettIDData
import VettIDNotify
import VettIDPushSnapshot
import VettIDRelay
import VettIDVault

/// The notification service extension's work for one wake (PUSH-GATEWAY §11.2 steps 1 to 5, IOS-PLAN §6.9, 0.1.98), in the order
/// the spec gives:
///
/// 1. **Read** the keys part and the open part (the part erased when it is missing its marks: expired, unreadable, of another
///    generation or identity) and the ledger, in one coordinated section. No usable open part, or the cover's time passed: the
///    delivered notifications that carry names or text are removed. Neither part: only the wake's own fallback.
/// 2. **Collect** without acking and open in memory (no coordination is held across it).
/// 3. **Invalidate** for every `vault.held` and `vault.locking` not handled before: raise the generation and erase the open part
///    (even with no part), durably, then record the message as handled, in one section; then remove the delivered notifications that
///    carry names or text.
/// 4. **Hand over**, in one section that reads the keys and the open part again: the content by the Content rules, one summary for
///    several new items, the sound, the interruption level and the thread by category; then the items are recorded as notified.
///
/// Whatever fails (a timeout, no network, before the first unlock, a coordination not obtained in time, any error) hands over the
/// wake's own fallback. A wake that finds nothing new also shows the fallback, since there is no filtering entitlement. Nothing is
/// logged.
public final class WakeProcessor: Sendable {
    private let store: PushSnapshotStore
    private let wrapper: any SeedCopyWrapper
    private let relay: any WakeRelaySource
    private let center: any WakeNotificationCenter
    private let clock: any WakeClock

    public init(
        store: PushSnapshotStore, wrapper: any SeedCopyWrapper, relay: any WakeRelaySource, center: any WakeNotificationCenter,
        clock: any WakeClock = SystemWakeClock()
    ) {
        self.store = store
        self.wrapper = wrapper
        self.relay = relay
        self.center = center
        self.clock = clock
    }

    public func run(_ out: any WakeHandOver) async {
        do {
            try await process(out)
        } catch {
            // Any error, a timeout of the coordination included: the wake's own content.
            _ = out.handOver(nil)
        }
    }

    // MARK: Steps

    private struct First: Sendable {
        var keys: PushKeysPart?
        var open: PushOpenPart?
        var handled: Set<String>
    }

    private func process(_ out: any WakeHandOver) async throws {
        // 1. Read.
        guard store.exists else {
            // Nothing the app made: there is no part to erase, but a notification that names may still be showing.
            await sweep()
            _ = out.handOver(nil)
            return
        }
        let first = try store.section { s -> First in
            let now = clock.now()
            guard case .part(let keys) = try s.keys() else {
                // The keys part is missing or does not open: nothing to collect with, and no open part is usable (it is erased).
                _ = try s.open(now: now, erasing: true)
                return First(keys: nil, open: nil, handled: [])
            }
            var open: PushOpenPart?
            if case .part(let p) = try s.open(now: now, erasing: true) { open = p }
            let ledger = try s.ledger(identity: keys.identity, now: now)
            return First(keys: keys, open: open, handled: ledger.macs(.handled, now: now))
        }
        guard let keys = first.keys else {
            await sweep()
            _ = out.handOver(nil)
            return
        }
        var swept = false
        if first.open == nil || coverPassed(first.open?.cover) {
            await sweep()
            swept = true
        }

        // 2. Collect, without acking, and open in memory.
        let events = try await collect(keys)

        // 3. Invalidate for every held and locking not handled before.
        let pending = events.state.compactMap { e -> (WakeStateEvent, String)? in
            guard let mac = HandledLedger.mac(.handled, e.msgID, key: keys.hmacKey), !first.handled.contains(mac) else { return nil }
            return (e, mac)
        }
        if !pending.isEmpty {
            try invalidate(keys, pending.map(\.1))
            if !swept {
                await sweep()
                swept = true
            }
        }

        // 4. Hand over.
        let result = try handOver(out, events: events, pending: pending.map(\.0), swept: swept)
        for extra in result.extras { await center.add(extra) }
        if result.sweepAfter { await sweep() }
    }

    private func collect(_ keys: PushKeysPart) async throws -> WakeEvents {
        guard let wrapped = Data(base64Encoded: keys.wrappedRelaySeed) else { throw PushSnapshotError.unreadable }
        var seed = try wrapper.unwrap(Array(wrapped))
        defer { for i in seed.indices { seed[i] = 0 } }
        let messages = try await relay.collect(relayURL: keys.relayURL, relaySeed: seed)
        return try WakeCollector.open(messages, sessions: keys.sessions, vaultRelayKey: keys.vaultRelayKey, now: clock.now())
    }

    /// The generation is raised and the open part erased, durably, and only then are the messages recorded as handled; all in one
    /// section. With no generation file (only the app creates it) nothing is recorded, so the event is taken again on a later wake.
    private func invalidate(_ keys: PushKeysPart, _ macs: [String]) throws {
        try store.section { s in
            let raised: Bool
            do {
                raised = try s.invalidate()
            } catch {
                // The generation could not be raised (the part is deleted all the same, but nothing may be recorded): this wake
                // goes on in the closed form, and the event is taken again next time.
                return
            }
            guard raised else { return }
            let now = clock.now()
            var ledger = try s.ledger(identity: keys.identity, now: now)
            for mac in macs { ledger.record(.handled, mac, now: now) }
            try s.save(ledger)
        }
    }

    private struct Handed: Sendable {
        var extras: [WakeNotification] = []
        var sweepAfter = false
    }

    private func handOver(_ out: any WakeHandOver, events: WakeEvents, pending: [WakeStateEvent], swept: Bool) throws -> Handed {
        try store.section { s -> Handed in
            let now = clock.now()
            // The keys and the open part, read again inside the section the notification is handed over in.
            guard case .part(let keys) = try s.keys() else {
                _ = try s.open(now: now, erasing: true)
                _ = out.handOver(nil)
                return Handed(sweepAfter: !swept)
            }
            var open: PushOpenPart?
            if case .part(let p) = try s.open(now: now, erasing: true) { open = p }
            var ledger = try s.ledger(identity: keys.identity, now: now)
            let mode = WakeContent.mode(
                setting: keys.previews, open: open, coverPassed: open.map { coverPassed($0.cover) } ?? false
            )
            // Something that was not swept before this read, and cannot show names now, is swept after.
            var sweepAfter = false
            if case .open = mode {} else if !swept { sweepAfter = true }

            var outputs = Self.notices(pending, keys: keys, now: now)

            let fresh = events.items.filter { item in
                guard let mac = HandledLedger.mac(.notified, item.itemID, key: keys.hmacKey) else { return false }
                return !ledger.contains(.notified, mac, now: now)
            }
            let built = WakeContent.items(fresh, texts: events.texts, mode: mode, setting: keys.previews)
            outputs.append(contentsOf: built.notifications)

            let ordered = outputs.enumerated().sorted { a, b in
                let ra = Self.rank(a.element.category), rb = Self.rank(b.element.category)
                return ra == rb ? a.offset < b.offset : ra < rb
            }.map(\.element)
            let claimed = out.handOver(ordered.first)
            if claimed, ordered.first != nil {
                for item in built.notified {
                    if let mac = HandledLedger.mac(.notified, item.itemID, key: keys.hmacKey) { ledger.record(.notified, mac, now: now) }
                }
                try s.save(ledger)
            }
            return Handed(extras: claimed ? Array(ordered.dropFirst()) : [], sweepAfter: sweepAfter)
        }
    }

    /// The vault's own notices for the events handled now: the lock notice, only for a `vault.locking` whose `unlock_id` is the keys
    /// part's and while its `exp` holds (VAULT-MESSAGING §10.2; with no `exp` it is not shown: chosen; not in the spec), and one
    /// "Daily check due" with the counts of the newest `vault.held` ("a device keeps the newest by ts").
    private static func notices(_ pending: [WakeStateEvent], keys: PushKeysPart, now: Date) -> [WakeNotification] {
        var outputs: [WakeNotification] = []
        for e in pending {
            guard case .locking(let unlockID, let idle, let expires) = e.kind else { continue }
            guard let unlockID, unlockID == keys.unlockID, let expires, now <= expires else { continue }
            outputs.append(WakeContent.lockNotice(idle: idle, setting: keys.previews))
        }
        let held = pending.filter { if case .held = $0.kind { true } else { false } }.max { $0.sent < $1.sent }
        if let held, case .held(let waiting) = held.kind { outputs.append(WakeContent.checkDue(waiting, setting: keys.previews)) }
        return outputs
    }

    private static func rank(_ c: NotifyCategory) -> Int {
        switch c {
        case .security: 0
        case .ownerCheck: 1
        case .requests: 2
        case .messages: 3
        case .missedCalls: 4
        case .activity: 5
        }
    }

    /// The cover's time has passed, or cannot be judged: it belongs to another boot, or the boot cannot be read. No cover (the app
    /// lock off) has not passed.
    private func coverPassed(_ cover: PushCover?) -> Bool {
        guard let cover else { return false }
        let boot = clock.boot()
        guard !boot.isEmpty, boot == cover.boot else { return true }
        return clock.continuous() >= cover.at
    }

    /// Removes the delivered notifications that carry names or message text.
    private func sweep() async {
        let ids = await center.deliveredWithNames()
        if !ids.isEmpty { center.removeDelivered(ids) }
    }
}
