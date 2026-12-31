import Foundation
import VettIDCrypto
import VettIDRelay

// (Chosen; not in the spec; lead's decision.) A phone that collects by WebSocket never gets a short batch, so it would never
// judge the vault's keys (``VaultKeysNotice/unconfirmed``). Once the unconfirmed clock has reached a day and nothing has marked the
// mailbox as read to its end, one long-poll collect with `wait=0` is made, when the stream has been open for ``drainAfter`` with
// nothing cut or failed since, and no stream message is still unhandled or unacked (it is leased, hidden from the probe). A short
// batch from it counts as read to its end. A quiet stream does not count by itself.

/// The stream messages leased and not yet acked, and the probe's scheduled task.
final class KeysProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var open: Set<String> = []
    private var task: Task<Void, Never>?

    func leased(_ id: String, _ isOpen: Bool) {
        lock.withLock { if isOpen { open.insert(id) } else { open.remove(id) } }
    }

    var idle: Bool { lock.withLock { open.isEmpty } }

    /// A collection begun: nothing of an earlier one is outstanding.
    func reset() { lock.withLock { open.removeAll() } }

    func cancel() {
        lock.withLock {
            task?.cancel()
            task = nil
        }
    }

    /// Keeps [t] as the scheduled task unless one is; says whether it was kept.
    func schedule(_ make: () -> Task<Void, Never>) -> Bool {
        lock.withLock {
            guard task == nil else { return false }
            task = make()
            return true
        }
    }

    func done() { lock.withLock { task = nil } }
}

/// A mark of the conflict a replacement was asked for: the conflict, the request's time and the links seen then.
struct ReplaceMark {
    let conflict: KeyConflict?
    let ms: Int64?
    let seen: [String]?
    let ok: Bool?
}

/// The marks that stood before each `credential.rotate` request that is out, to put back at its refusal (memory only).
final class ReplaceUndo: @unchecked Sendable {
    private let lock = NSLock()
    private var marks: [String: ReplaceMark] = [:]

    func set(_ id: String, _ mark: ReplaceMark) { lock.withLock { marks[id] = mark } }
    func take(_ id: String) -> ReplaceMark? { lock.withLock { marks.removeValue(forKey: id) } }
}

/// The send time of the probe's round when it was a short batch handled and acked.
final class SentBox: @unchecked Sendable { var sent: TimeInterval? }

extension VaultDevice {
    /// A stream session ended, however it did (a normal close, an error, an ack that threw): what it leased and did not ack may stay
    /// hidden at the relay, so nothing counts as read to its end for the bound again, and the leases it had open are forgotten.
    func streamEnded() {
        keysProbe.reset()
        let up = cfg.uptime()
        mem.withLock { collectUnsure = up }
    }

    /// How long from now the probe may be made, or nil when it is not due at all: only for a WebSocket collection, with the
    /// unconfirmed clock running and the warning not yet proved. The latest of the day since the first refusal, the end of the
    /// waiver of a waiting answer and ``keysProbeBound`` since the stream opened or was last cut or failed (the long poll judges by
    /// its own short batches, ``collectDrained(sentAt:)``).
    func keysProbeDelay() -> TimeInterval? {
        let nowT = now().timeIntervalSince1970
        let up = cfg.uptime()
        return mem.withLock {
            guard cfg.collectMode == .webSocket, !collectLongPoll, st.vault?.keysProved != true,
                  let since = st.vault?.rekeyRefusedMs else { return nil }
            let day = Double(since) / 1000 + Self.keysUnconfirmedAfter - nowT
            let waiver = keysWaiverEndsMs().map { Double($0) / 1000 - nowT } ?? 0
            return max(day, waiver, collectUnsure + keysProbeBound - up, 0)
        }
    }

    /// Schedules the looks, when due (the day is up and the bound since the stream opened or was cut is over; not before, not every
    /// few minutes): see ``runKeysProbeLoop(sleep:)``.
    func scheduleKeysProbe() {
        guard keysProbeDelay() != nil, mem.withLock({ !stopped && collector != nil }) else { return }
        _ = keysProbe.schedule { [weak self] in
            Task { [weak self] in
                await self?.runKeysProbeLoop { try? await Task.sleep(nanoseconds: UInt64($0 * 1e9)) }
                self?.keysProbe.done()
            }
        }
    }

    /// Waits until the look is due, makes it, and goes on until it proves or none is due. Woken with some time left (a cut in the
    /// first 90 s moved the bound), it waits the rest, not a full bound again; a look that proved nothing (failed, a full batch, a
    /// lease open) is tried again when the bound from now is over, not a day later. [sleep] is the wait, a seam for the tests.
    func runKeysProbeLoop(sleep: (TimeInterval) async -> Void) async {
        guard var wait = keysProbeDelay() else { return }
        while true {
            await sleep(wait)
            guard !Task.isCancelled, let due = keysProbeDelay() else { return }
            if due > 0 {
                wait = due
                continue
            }
            if await probeKeysDrained() { return }
            wait = keysProbeBound
        }
    }

    /// The probe: one long-poll collect with `wait=0`, its messages handled and acked; a short batch with every message handled and
    /// acked, when no stream message is unhandled or unacked (it is leased and hidden), judges the warning. Made only in the state
    /// ``keysProbeDelay()`` describes, once it is due. A failed probe sets the bound's start again. Says whether it proved.
    @discardableResult
    func probeKeysDrained() async -> Bool {
        guard let wait = keysProbeDelay(), wait <= 0, keysProbe.idle else { return false }
        let short = SentBox()
        let collector = MailboxCollector(
            source: RelayMailbox(client: own, transport: cfg.transport), wait: 0, uptime: cfg.uptime, onDrained: { short.sent = $0 }
        )
        do { _ = try await collector.pollOnce { m in try await self.handle(m) } } catch {
            let up = cfg.uptime()
            mem.withLock { collectUnsure = up }
            return false
        }
        // A message of the stream may have arrived while the probe ran: it is leased, and the batch proves nothing then.
        guard let sentAt = short.sent, keysProbe.idle else { return false }
        keysJudged(sentAt: sentAt, bound: keysProbeBound)
        return mem.withLock { st.vault?.keysProved == true }
    }
}
