import Foundation
import VettIDData
import VettIDNotify
import VettIDPushSnapshot
import VettIDRelay
import VettIDVault

/// The answer of one submitted add, awaited outside the section it was submitted in. An answer that arrives before the wait starts
/// is kept, and the wait resumes exactly once.
final class WakeAddResult: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Bool?
    private var waiter: CheckedContinuation<Bool, Never>?

    /// Stores [value] (the first call only) and resumes a wait already started.
    func complete(_ value: Bool) {
        let waiting: CheckedContinuation<Bool, Never>? = lock.withLock {
            guard result == nil else { return nil }
            result = value
            defer { waiter = nil }
            return waiter
        }
        waiting?.resume(returning: value)
    }

    /// Whether a wait has started and is not answered yet (for tests).
    var isWaiting: Bool { lock.withLock { waiter != nil } }

    /// The answer, awaited once. A cancellation (the wake's deadline) answers `false`, so a system that never answers does not keep
    /// the wake from ending.
    func value() async -> Bool {
        await withTaskCancellationHandler {
            await withCheckedContinuation { c in
                let ready: Bool? = lock.withLock {
                    if let result { return result }
                    precondition(waiter == nil, "awaited once")
                    waiter = c
                    return nil
                }
                if let ready { c.resume(returning: ready) }
            }
        } onCancel: {
            complete(false)
        }
    }
}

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
///
/// After the deadline (``WakeRun`` hands the fallback over and cancels the work) the work reads nothing more for showing, adds no
/// notification and records nothing: it stops before the next such step. A hand-over section that finds the fallback already handed
/// over records nothing either, not even what the extras showed, so a later wake may show a notice again (chosen; not in the spec).
/// What makes the wake safer still runs (chosen; not in the spec): a `vault.held` or `vault.locking` already collected is still invalidated and followed by the removal of the notifications
/// that carry names or text, and a failure still removes them. Where nothing was swept, the snapshot is read once more (only to
/// judge): when it no longer shows names, they are removed, as the hand-over would have done. The events not recorded, a held or
/// locking among them, are taken again on a later wake (the relay messages are not acked). A collect the cancellation interrupts
/// throws, and the wake ends with what it had: nothing of that collect is invalidated or shown.
///
/// The ledger is only read before the hand-over, not pruned (its filter and sort cost time before the banner; its answers stay the
/// same); its records, the 7-day prune of both lists and its save come after the hand-over.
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

    /// What one wake carries from step to step: the identity its events were collected under (a snapshot of another identity is
    /// not the one they belong to), and whether the invalidation could not be confirmed, which keeps the rest of the wake in the closed
    /// form whatever the files say.
    private final class Run: @unchecked Sendable {
        let keys: PushKeysPart
        var identity: String { keys.identity }
        private let lock = NSLock()
        private var closed = false

        init(keys: PushKeysPart) { self.keys = keys }

        var forcedClosed: Bool { lock.withLock { closed } }
        func forceClosed() { lock.withLock { closed = true } }
    }

    private struct First: Sendable {
        var keys: PushKeysPart?
        var open: PushOpenPart?
        var handled: Set<String>
    }

    /// The deadline passed (the work was cancelled): the wake's own content was handed over.
    private static var stopped: Bool { Task.isCancelled }

    private func process(_ out: any WakeHandOver) async throws {
        guard !Self.stopped else { return }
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
        let run = Run(keys: keys)
        var swept = false
        if first.open == nil || coverPassed(first.open?.cover) {
            await sweep()
            swept = true
        }
        guard !Self.stopped else { return }

        // 2. Collect, without acking, and open in memory.
        let events = try await collect(keys)

        // 3. Invalidate for every held and locking not handled before (after the deadline too: it only erases and removes).
        let (handledNow, afterSweep) = try await invalidating(events, keys: keys, first: first, swept: swept, run: run)
        guard !Self.stopped else { return await sweepIfClosed(swept: afterSweep, run: run) }
        try await showing(out, events: events, handled: handledNow, swept: afterSweep, run: run)
    }

    /// Steps 4 and 5: the extras, then the hand-over of the main content; [swept]: whether the named notifications were swept.
    private func showing(_ out: any WakeHandOver, events: WakeEvents, handled handledNow: [Pending], swept: Bool, run: Run) async throws {
        var swept = swept
        // 4. The extras are added, one by one and each waited for, before the hand-over of the main content.
        let planned = try plan(events: events, handled: handledNow, run: run)
        var shown = Shown()
        for extra in planned.outputs.dropFirst() {
            // No section is entered after the deadline.
            guard !Self.stopped, !out.isDone else { break }
            // In one section (IOS-PLAN §6.9: what may carry names is handed over inside the file coordination): nothing was handed
            // over, the snapshot still allows what the extra was built for (the same identity and mode, read afresh), and still nothing
            // was handed over after that read; then the add is submitted, still inside it, so an erase by the app cannot land between
            // the check and the submit. (The system may still apply the add after a removal the app makes through its own connection
            // right after an erase; that window is the system's. So are the few instructions between the last check and the submit.)
            // The hand-over is what tells the deadline here: the section's body runs on the coordination's own thread, outside the
            // task, so the task's cancellation is not seen in it, and the deadline hands the fallback over before it cancels. The
            // submit returns at once; the system's answer is awaited after the section (the section would otherwise be held for as
            // long as the system takes).
            let pending = WakeAddResult()
            let submitted =
                (try? store.section { s -> Bool in
                    guard !out.isDone, try read(s, run: run, now: clock.now()).mode == planned.mode, !out.isDone else { return false }
                    center.submit(extra.notification) { pending.complete($0) }
                    return true
                }) ?? false
            guard submitted else { break }
            // Submitted: it may show whatever the answer says (a deadline answers false for an add the system may still take), so the
            // sweep is owed again if the hand-over cannot name anyone. The answer only decides what is recorded.
            swept = false
            if await pending.value() {
                shown.items.append(contentsOf: extra.items)
                shown.macs.append(contentsOf: extra.macs)
            }
        }

        // After the deadline what the extras showed is not recorded either (a later wake may show them again); an extra added after an
        // erase is removed when the snapshot no longer shows names.
        guard !Self.stopped else { return await sweepIfClosed(swept: swept, run: run) }

        // 5. Hand over, in one section that reads the keys and the open part again; what was shown is recorded in it. Where that
        // section fails, what the extras showed is recorded in a short one of its own.
        let sweepAfter = try await handingOver(out, events: events, handled: handledNow, shown: shown, swept: swept, run: run)
        if sweepAfter { await sweep() }
    }

    // swiftlint:disable function_parameter_count
    /// ``handOver(_:events:handled:shown:swept:run:)``; where it fails, the sweep owed for the extras is made (an extra submitted after
    /// the sweep may name someone, and the content was not handed over), then the fallback is handed over, and what the extras showed
    /// is recorded only if that claimed it.
    private func handingOver(
        _ out: any WakeHandOver, events: WakeEvents, handled: [Pending], shown: Shown, swept: Bool, run: Run
    ) async throws -> Bool {
        do {
            return try handOver(out, events: events, handled: handled, shown: shown, swept: swept, run: run)
        } catch {
            if !swept { await sweep() }
            // The fallback is handed over first; the extras are recorded only if this claimed it (not after the deadline, nor once
            // something was handed over): a later wake may show them again. A ledger save that failed after the content was handed over
            // is therefore not tried again.
            if out.handOver(nil), !shown.items.isEmpty || !shown.macs.isEmpty {
                try? store.section { s in try recordShown(s, shown, run: run) }
            }
            throw error
        }
    }

    // swiftlint:enable function_parameter_count

    /// What the extras showed: their items (notified) and the events whose notices they were (handled).
    private struct Shown: Sendable {
        var items: [FeedItem] = []
        var macs: [String] = []
    }

    /// After the deadline, where nothing was swept: the snapshot is read (in a section, only to judge) and, when it does not show names
    /// now or cannot be read, the notifications that carry names or text are removed. Its section can wait up to the coordination's
    /// timeout, past the system's end of the extension: then the app's own removal after its erase is what removes them.
    private func sweepIfClosed(swept: Bool, run: Run) async {
        guard !swept else { return }
        let mode = try? store.section { s in try read(s, run: run, now: clock.now()).mode }
        if case .open = mode {} else { await sweep() }
    }

    /// Records what the extras [shown] showed, inside a section already held. Only for the identity the events were collected under: with another
    /// one in the files, what was shown is not recorded and the current ledger stays as it is.
    private func recordShown(_ s: SnapshotSection, _ shown: Shown, run: Run) throws {
        guard !shown.items.isEmpty || !shown.macs.isEmpty else { return }
        guard case .part(let current) = try s.keys(), current.identity == run.identity else { return }
        let keys = run.keys
        let now = clock.now()
        var ledger = try s.ledger(identity: keys.identity, now: now)
        for item in shown.items {
            if let mac = HandledLedger.mac(.notified, item.itemID, key: keys.hmacKey) { ledger.record(.notified, mac, now: now) }
        }
        for mac in shown.macs { ledger.record(.handled, mac, now: now) }
        try s.save(ledger.pruned(now: now))
    }

    /// An event of the vault's state and the HMAC it is recorded as handled by.
    private typealias Pending = (event: WakeStateEvent, mac: String)

    /// The generation is raised and the open part erased for the events not handled before (durably, before anything is shown); returns
    /// them when that went through (they are recorded as handled only once their notice shows, or when they have none), and whether the
    /// named notifications were swept.
    private func invalidating(
        _ events: WakeEvents, keys: PushKeysPart, first: First, swept: Bool, run: Run
    ) async throws -> (handled: [Pending], swept: Bool) {
        let pending = events.state.compactMap { e -> Pending? in
            guard let mac = HandledLedger.mac(.handled, e.msgID, key: keys.hmacKey), !first.handled.contains(mac) else { return nil }
            return (e, mac)
        }
        guard !pending.isEmpty else { return ([], swept) }
        let raised: Bool
        do {
            raised = try invalidate(run)
        } catch {
            // The section was not obtained: what names someone is still removed (a held or locking was collected), then the wake's own
            // content.
            await sweep()
            throw error
        }
        // Owed again whatever was swept before the collection: a notification that names may have been posted since (the app
        // reopening during the relay await, another wake's hand-over), and IOS-PLAN §6.9 has the erase first, then the same removal.
        await sweep()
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
            let ledger = try s.ledger(identity: keys.identity, now: now, pruning: false)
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
    private func invalidate(_ run: Run) throws -> Bool {
        try store.section { s in
            do {
                // Defensive: the plan refuses in both cases (no generation file, or one that cannot be raised).
                let raised = try s.invalidate(identity: run.identity)
                if !raised { run.forceClosed() }
                return raised
            } catch {
                // The generation could not be raised or read (the part is erased all the same, but nothing may be recorded): the rest
                // of this wake is in the closed form whatever the files say, and the event is taken again next time.
                run.forceClosed()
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
    private func plan(events: WakeEvents, handled: [Pending], run: Run) throws -> Planned {
        try store.section { s in try plan(s, events: events, handled: handled, run: run) }
    }

    /// The keys part and the mode now, read in the section: the closed form after an invalidation that could not be confirmed, and a
    /// keys part of another identity than the events were collected under is refused (the wake then shows its own content).
    private func read(_ s: SnapshotSection, run: Run, now: Date) throws -> (keys: PushKeysPart, mode: WakeMode) {
        guard case .part(let keys) = try s.keys() else {
            _ = try s.open(now: now, erasing: true)
            throw PushSnapshotError.unreadable
        }
        var open: PushOpenPart?
        if case .part(let p) = try s.open(now: now, erasing: true) { open = p }
        guard keys.identity == run.identity else { throw PushSnapshotError.unreadable }
        if run.forcedClosed { open = nil }
        return (keys, WakeContent.mode(setting: keys.previews, open: open, coverPassed: open.map { coverPassed($0.cover) } ?? false))
    }

    private func plan(_ s: SnapshotSection, events: WakeEvents, handled: [Pending], run: Run) throws -> Planned {
        let now = clock.now()
        let (keys, mode) = try read(s, run: run, now: now)
        let ledger = try s.ledger(identity: keys.identity, now: now, pruning: false)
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

    // swiftlint:disable function_parameter_count
    /// The hand-over of the main content, in one section that reads the keys and the open part again (the app may have erased the part
    /// since): the content is built from what the section reads. Recorded in it, only where this call handed the content over (where
    /// the deadline's fallback won, nothing is recorded and nothing is saved): what the extras [shown], the main content's own items and
    /// event, and the events that have no notice. Returns whether a sweep follows (the content could not
    /// name anyone and nothing was swept before).
    private func handOver(
        _ out: any WakeHandOver, events: WakeEvents, handled: [Pending], shown: Shown, swept: Bool, run: Run
    ) throws -> Bool {
        try store.section { s -> Bool in
            let now = clock.now()
            let planned: Planned
            do {
                planned = try plan(s, events: events, handled: handled, run: run)
            } catch {
                // The wake's own content is handed over; what the extras showed is recorded here too only when this call is the one that
                // handed over (after the deadline nothing is recorded), and not for another identity's snapshot: see ``recordShown``.
                if out.handOver(nil) { try? recordShown(s, shown, run: run) }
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
            // Something that was not swept before this read, and cannot show names now, is swept after.
            var sweepAfter = false
            if case .open = planned.mode {} else if !swept { sweepAfter = true }
            // The content first: the records (each prunes the 7 days) and the save come after it, out of the time before the banner.
            let claimed = out.handOver(planned.outputs.first?.notification)
            // The deadline's fallback won: nothing is recorded and nothing is saved (a later wake takes the events again).
            guard claimed else { return sweepAfter }
            record(items: shown.items, handled: shown.macs)
            // An event with no notice has nothing to show: it is handled once the generation is raised.
            let withNotice = Set(planned.outputs.flatMap(\.macs))
            record(handled: handled.map(\.mac).filter { !withNotice.contains($0) })
            if let main = planned.outputs.first { record(items: main.items, handled: main.macs) }
            // Both lists pruned: a record prunes only its own, and the ledger was read without pruning.
            if recorded { try s.save(ledger.pruned(now: now)) }
            return sweepAfter
        }
    }

    // swiftlint:enable function_parameter_count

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
