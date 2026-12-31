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

/// The send time of the probe's round when it was a short batch handled and acked.
final class SentBox: @unchecked Sendable { var sent: TimeInterval? }

extension VaultDevice {
    /// How long from now the probe may be made, or nil when it is not due at all: only for a WebSocket collection, with the
    /// unconfirmed clock running and nothing marking the mailbox as read to its end yet. The later of the day since the first
    /// refusal and ``drainAfter`` since the stream opened (or was last cut or failed).
    func keysProbeDelay() -> TimeInterval? {
        let nowT = now().timeIntervalSince1970
        let up = cfg.uptime()
        return mem.withLock {
            guard cfg.collectMode == .webSocket, !collectLongPoll, !collectedAll,
                  let since = st.vault?.rekeyRefusedMs else { return nil }
            let day = Double(since) / 1000 + Self.keysUnconfirmedAfter - nowT
            return max(day, collectUnsure + drainAfter - up, 0)
        }
    }

    /// Schedules the one check, when the unconfirmed clock's day is up (not every few minutes); one that did not count (a stream
    /// message still unacked) is tried again a day later.
    func scheduleKeysProbe(after override: TimeInterval? = nil) {
        guard let due = keysProbeDelay(), mem.withLock({ !stopped && collector != nil }) else { return }
        let delay = max(due, override ?? 0)
        _ = keysProbe.schedule { [weak self] in
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(delay * 1e9))
                guard !Task.isCancelled, let self else { return }
                let counted = await probeKeysDrained()
                keysProbe.done()
                if !counted { scheduleKeysProbe(after: Self.keysUnconfirmedAfter) }
            }
        }
    }

    /// The probe: one long-poll collect with `wait=0`, its messages handled and acked; a short batch with every message handled and
    /// acked counts as read to its end. Made only in the state ``keysProbeDelay()`` describes, once it is due, and only while
    /// no stream message is unhandled or unacked. Says whether it counted.
    @discardableResult
    func probeKeysDrained() async -> Bool {
        guard let wait = keysProbeDelay(), wait <= 0, keysProbe.idle else { return false }
        let short = SentBox()
        let collector = MailboxCollector(
            source: RelayMailbox(client: own, transport: cfg.transport), wait: 0, uptime: cfg.uptime, onDrained: { short.sent = $0 }
        )
        do { _ = try await collector.pollOnce { m in try await self.handle(m) } } catch { return false }
        // A message of the stream may have arrived while the probe ran: it is leased, and the batch proves nothing then.
        guard let sentAt = short.sent, keysProbe.idle else { return false }
        collectDrained(sentAt: sentAt)
        return mem.withLock { collectedAll }
    }
}
