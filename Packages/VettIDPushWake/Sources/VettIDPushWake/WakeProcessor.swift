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
        // The wake's session ends with the wake, whatever happens.
        defer { relay.finish() }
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
        let first: First
        do {
            first = try readFirst()
        } catch {
            // The part could not be erased (a failed generation save, a coordination not obtained): what names someone is still
            // removed, then the wake's own content.
            await sweep()
            throw error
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
        let (handledNow, afterSweep) = try await invalidating(events, keys: keys, first: first, swept: swept)
        swept = afterSweep

        // 4. The extras are added, one by one and each waited for, before the hand-over of the main content.
        let planned = try plan(events: events, handled: handledNow)
        var shown = Shown()
        for extra in planned.outputs.dropFirst() {
            guard !out.isDone else { break }
            if await center.add(extra.notification) {
                shown.items.append(contentsOf: extra.items)
                shown.macs.append(contentsOf: extra.macs)
            }
        }

        // 5. Hand over, in one section that reads the keys and the open part again; what was shown is recorded in it. Where that
        // section fails, what the extras showed is recorded in a short one of its own.
        let sweepAfter: Bool
        do {
            sweepAfter = try handOver(out, events: events, handled: handledNow, shown: shown, swept: swept)
        } catch {
            recordShown(keys, shown)
            throw error
        }
        if sweepAfter { await sweep() }
    }

    /// What the extras showed: their items (notified) and the events whose notices they were (handled).
    private struct Shown: Sendable {
        var items: [FeedItem] = []
        var macs: [String] = []
    }

    /// Records [shown] in a section of its own (best effort: nothing more can be done where this fails too).
    private func recordShown(_ keys: PushKeysPart, _ shown: Shown) {
        guard !shown.items.isEmpty || !shown.macs.isEmpty else { return }
        try? store.section { s in
            let now = clock.now()
            var ledger = try s.ledger(identity: keys.identity, now: now)
            for item in shown.items {
                if let mac = HandledLedger.mac(.notified, item.itemID, key: keys.hmacKey) { ledger.record(.notified, mac, now: now) }
            }
            for mac in shown.macs { ledger.record(.handled, mac, now: now) }
            try s.save(ledger)
        }
    }

    /// An event of the vault's state and the HMAC it is recorded as handled by.
    private typealias Pending = (event: WakeStateEvent, mac: String)

    /// The generation is raised and the open part erased for the events not handled before (durably, before anything is shown); returns
    /// them when that went through (they are recorded as handled only once their notice shows, or when they have none), and whether the
    /// named notifications were swept.
    private func invalidating(
        _ events: WakeEvents, keys: PushKeysPart, first: First, swept: Bool
    ) async throws -> (handled: [Pending], swept: Bool) {
        let pending = events.state.compactMap { e -> Pending? in
            guard let mac = HandledLedger.mac(.handled, e.msgID, key: keys.hmacKey), !first.handled.contains(mac) else { return nil }
            return (e, mac)
        }
        guard !pending.isEmpty else { return ([], swept) }
        let raised = try invalidate()
        if !swept { await sweep() }
        return (raised ? pending : [], true)
    }

    private func readFirst() throws -> First {
        try store.section { s -> First in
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
    }

    private func collect(_ keys: PushKeysPart) async throws -> WakeEvents {
        guard let wrapped = Data(base64Encoded: keys.wrappedRelaySeed) else { throw PushSnapshotError.unreadable }
        var seed = try wrapper.unwrap(Array(wrapped))
        defer { for i in seed.indices { seed[i] = 0 } }
        let messages = try await relay.collect(relayURL: keys.relayURL, relaySeed: seed)
        return try WakeCollector.open(messages, sessions: keys.sessions, vaultRelayKey: keys.vaultRelayKey, now: clock.now())
    }

    /// The generation is raised and the open part erased, durably, in one section. Returns whether the generation was raised: with no
    /// generation file (only the app creates it), or one that could not be raised, nothing is recorded and no notice is shown, so the
    /// event is taken again on a later wake.
    private func invalidate() throws -> Bool {
        try store.section { s in
            do {
                return try s.invalidate()
            } catch {
                // The generation could not be raised (the part is deleted all the same, but nothing may be recorded): this wake
                // goes on in the closed form, and the event is taken again next time.
                return false
            }
        }
    }

    /// One notification the wake shows, and the feed items it stands for (none for the vault's own notices).
    private struct Output: Sendable {
        var notification: WakeNotification
        var items: [FeedItem] = []
        var alarm = false
        /// The HMACs of the events this is the notice of.
        var macs: [String] = []
    }

    private struct Planned: Sendable {
        var keys: PushKeysPart
        var outputs: [Output]
        var ledger: HandledLedger
        var mode: WakeMode
    }

    /// The outputs for what the snapshot holds now (read in a section), in the order they are shown: the first is the main content.
    private func plan(events: WakeEvents, handled: [Pending]) throws -> Planned {
        try store.section { s in try plan(s, events: events, handled: handled) }
    }

    private func plan(_ s: SnapshotSection, events: WakeEvents, handled: [Pending]) throws -> Planned {
        let now = clock.now()
        guard case .part(let keys) = try s.keys() else {
            _ = try s.open(now: now, erasing: true)
            throw PushSnapshotError.unreadable
        }
        var open: PushOpenPart?
        if case .part(let p) = try s.open(now: now, erasing: true) { open = p }
        let ledger = try s.ledger(identity: keys.identity, now: now)
        let mode = WakeContent.mode(setting: keys.previews, open: open, coverPassed: open.map { coverPassed($0.cover) } ?? false)
        var outputs = Self.notices(handled, keys: keys, now: now).map { Output(notification: $0.0, macs: [$0.1]) }
        let fresh = events.items.filter { item in
            guard let mac = HandledLedger.mac(.notified, item.itemID, key: keys.hmacKey) else { return false }
            return !ledger.contains(.notified, mac, now: now)
        }
        let built = WakeContent.items(fresh, texts: events.texts, mode: mode, setting: keys.previews)
        let alarm = built.notified.contains { $0.kind == WakeContent.alarmKind }
        outputs.append(contentsOf: built.notifications.map { Output(notification: $0, items: built.notified, alarm: alarm) })
        // By category, the security alarm before the lock notice, then in the order built.
        let ordered = outputs.enumerated().sorted { a, b in
            let ra = Self.rank(a.element.notification.category), rb = Self.rank(b.element.notification.category)
            if ra != rb { return ra < rb }
            if a.element.alarm != b.element.alarm { return a.element.alarm }
            return a.offset < b.offset
        }.map(\.element)
        return Planned(keys: keys, outputs: ordered, ledger: ledger, mode: mode)
    }

    /// The hand-over of the main content, in one section that reads the keys and the open part again (the app may have erased the part
    /// since): the content is built from what the section reads. Recorded in it: what the extras [shown], the main content's own items
    /// and event once it is handed over, and the events that have no notice. Returns whether a sweep follows (the content could not
    /// name anyone and nothing was swept before).
    private func handOver(
        _ out: any WakeHandOver, events: WakeEvents, handled: [Pending], shown: Shown, swept: Bool
    ) throws -> Bool {
        try store.section { s -> Bool in
            let now = clock.now()
            let planned: Planned
            do {
                planned = try plan(s, events: events, handled: handled)
            } catch {
                _ = out.handOver(nil)
                return !swept
            }
            var ledger = planned.ledger
            var recorded = false
            func record(items: [FeedItem] = [], handled macs: [String] = []) {
                for item in items {
                    if let mac = HandledLedger.mac(.notified, item.itemID, key: planned.keys.hmacKey) {
                        ledger.record(.notified, mac, now: now)
                        recorded = true
                    }
                }
                for mac in macs {
                    ledger.record(.handled, mac, now: now)
                    recorded = true
                }
            }
            record(items: shown.items, handled: shown.macs)
            // An event with no notice has nothing to show: it is handled once the generation is raised.
            let withNotice = Set(planned.outputs.flatMap(\.macs))
            record(handled: handled.map(\.mac).filter { !withNotice.contains($0) })
            // Something that was not swept before this read, and cannot show names now, is swept after.
            var sweepAfter = false
            if case .open = planned.mode {} else if !swept { sweepAfter = true }
            let claimed = out.handOver(planned.outputs.first?.notification)
            if claimed, let main = planned.outputs.first { record(items: main.items, handled: main.macs) }
            if recorded { try s.save(ledger) }
            return sweepAfter
        }
    }

    /// The vault's own notices for the events handled now: the lock notice, only for a `vault.locking` whose `unlock_id` is the keys
    /// part's and while its `exp` holds (VAULT-MESSAGING §10.2; with no `exp` it is not shown: chosen; not in the spec), and one
    /// "Daily check due" with the counts of the newest `vault.held` ("a device keeps the newest by ts").
    private static func notices(_ pending: [Pending], keys: PushKeysPart, now: Date) -> [(WakeNotification, String)] {
        var outputs: [(WakeNotification, String)] = []
        for p in pending {
            guard case .locking(let unlockID, let idle, let expires) = p.event.kind else { continue }
            guard let unlockID, unlockID == keys.unlockID, let expires, now <= expires else { continue }
            outputs.append((WakeContent.lockNotice(idle: idle, setting: keys.previews), p.mac))
        }
        let held = pending.filter { if case .held = $0.event.kind { true } else { false } }.max { $0.event.sent < $1.event.sent }
        if let held, case .held(let waiting) = held.event.kind {
            outputs.append((WakeContent.checkDue(waiting, setting: keys.previews), held.mac))
        }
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
