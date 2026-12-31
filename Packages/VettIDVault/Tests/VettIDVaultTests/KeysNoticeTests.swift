import Foundation
import Testing
import VettIDCrypto
import VettIDRelay
@testable import VettIDVault

// swiftlint:disable line_length

/// The warning of new keys this phone cannot confirm (VAULT-MESSAGING §3.4.1 rule C): judged after a day of refused rekeys and a
/// collect that read the mailbox to its end, stored when judged true, held off by a waiting answer for a day, and for a phone that
/// streams, judged by a `wait=0` probe on its own bound (chosen; not in the spec).
extension VaultDeviceTests {
    /// A phone that streams, on clocks the test moves.
    struct Streaming {
        let device: VaultDevice
        let vault: FakeVault
        let clock: Box<Date>
        let uptime: Box<TimeInterval>
        let store: InMemoryDeviceStateStore
        var aged: Aged { Aged(device: device, vault: vault, clock: clock, store: store) }
    }

    func streaming() async throws -> Streaming {
        let (clock, up, store) = (Box(Date()), Box<TimeInterval>(1000), InMemoryDeviceStateStore())
        let cfg = DeviceConfig(
            name: "phone", relayURL: relay.baseURL, transport: HTTPTransport(session: relay.server.session, sleep: { _ in }),
            store: store, enrolledAttestation: .skipForTests, now: { clock.value }, collectMode: .webSocket, requestTimeout: 5, uptime: { up.value }
        )
        let (d, v) = try await pairedDevice(store: store, cfg: cfg)
        return Streaming(device: d, vault: v, clock: clock, uptime: up, store: store)
    }

    // MARK: judged after a day and a collect read to its end

    @Test func newKeysThatCannotBeConfirmedWarnOnlyAfterADayAndACollectReadToItsEnd() async throws {
        let a = try await aged()
        let d = a.device
        try await refuseOne(a)
        #expect(vault(d)?.rekeyRefusedMs != nil)
        // Not a day yet: a collect read to its end proves nothing.
        a.clock.value = a.clock.value.addingTimeInterval(23 * 3600)
        d.collectDrained(sentAt: .greatestFiniteMagnitude)
        #expect(d.vaultKeysNotice == nil)
        // A day, and no collect has read to its end since: nothing said.
        a.clock.value = a.clock.value.addingTimeInterval(2 * 3600)
        #expect(d.vaultKeysNotice == nil)
        d.collectDrained(sentAt: .greatestFiniteMagnitude)
        #expect(d.vaultKeysNotice == .unconfirmed)
        // A phone that was off for the day says nothing before such a collect.
        let fresh = try await aged()
        try await refuseOne(fresh)
        fresh.clock.value = fresh.clock.value.addingTimeInterval(25 * 3600)
        #expect(fresh.device.vaultKeysNotice == nil)
        fresh.device.collectDrained(sentAt: .greatestFiniteMagnitude)
        #expect(fresh.device.vaultKeysNotice == .unconfirmed)
    }

    /// Stored when judged: still shown at the next opening, after a resume, and until an answer to a rekey starts to wait.
    @Test func theJudgedWarningSurvivesARestartAndAResume() async throws {
        let a = try await aged()
        let (d, secrets) = (a.device, a.device.secrets)
        try await refuseOne(a)
        a.clock.value = a.clock.value.addingTimeInterval(25 * 3600)
        d.collectDrained(sentAt: .greatestFiniteMagnitude)
        #expect(d.vaultKeysNotice == .unconfirmed && vault(d)?.keysProved == true)
        d.start()
        d.stop()
        #expect(d.vaultKeysNotice == .unconfirmed)
        try await Task.sleep(nanoseconds: 300_000_000) // the save that stores the judgment
        let again = try #require(try VaultDevice.load(config(a.store, now: { a.clock.value }), secrets: secrets))
        #expect(again.vaultKeysNotice == .unconfirmed)
        again.stop()
        // An answer that starts to wait takes the proof away (judged again after a day).
        try await d.handle(a.vault.msg(try a.vault.rekey(d).envelope))
        _ = try await relay.nextDeposit()
        #expect(vault(d)?.keysProved == nil && d.vaultKeysNotice == nil)
    }

    /// A waiting answer under the current ik holds the warning off for a day at most (the desktop's `repairing`), and an answer that
    /// starts to wait takes the proof away: it is judged again after a day.
    @Test func aWaitingAnswerHoldsTheWarningOffForADayAndTakesTheProofAway() async throws {
        let a = try await aged()
        let d = a.device
        try await refuseOne(a)
        a.clock.value = a.clock.value.addingTimeInterval(25 * 3600)
        d.collectDrained(sentAt: .greatestFiniteMagnitude)
        #expect(d.vaultKeysNotice == .unconfirmed)
        // The vault's next rekey is answered (under the current ik) and waits for its hs.fin.
        try await d.handle(a.vault.msg(try a.vault.rekey(d).envelope))
        _ = try await relay.nextDeposit()
        #expect(vault(d)?.keysProved == nil && d.vaultKeysNotice == nil)
        func answerMade(hoursAgo: Double) {
            d.mem.withLock {
                let old = d.awaiting[0]
                let at = Self.msOf(a.clock.value.addingTimeInterval(-hoursAgo * 3600))
                d.awaiting[0] = VaultDevice.Awaiting(resp: old.resp, createdMs: at, initID: old.initID, respBytes: old.respBytes)
            }
        }
        answerMade(hoursAgo: 1)
        d.collectDrained(sentAt: .greatestFiniteMagnitude)
        #expect(d.vaultKeysNotice == nil)
        answerMade(hoursAgo: 23)
        d.collectDrained(sentAt: .greatestFiniteMagnitude)
        #expect(d.vaultKeysNotice == nil)
        // An answer a day old and still waiting no longer holds it off.
        answerMade(hoursAgo: 25)
        d.collectDrained(sentAt: .greatestFiniteMagnitude)
        #expect(d.vaultKeysNotice == .unconfirmed)
    }

    // MARK: read to its end (a long poll)

    /// A short batch counts only when its round was sent at least `drainAfter` after the collection started and after the last
    /// failed or cut collect (RELAY-PROTOCOL §6.3 "A short batch"); a resume starts the window again; what was judged stays.
    @Test func aShortBatchCountsOnlyAfterTheWindowAndAResumeStartsTheWindowAgain() async throws {
        let up = Box<TimeInterval>(1000)
        let clock = Box(Date())
        let store = InMemoryDeviceStateStore()
        let (d, v) = try await pairedDevice(store: store, cfg: config(store, now: { clock.value }, uptime: { up.value }))
        try await refuseOne(Aged(device: d, vault: v, clock: clock, store: store))
        clock.value = clock.value.addingTimeInterval(25 * 3600)
        let window = d.drainAfter
        #expect(window == 300 + 60 + d.collectorWait + 5)
        d.start()
        d.stop()
        d.collectDrained(sentAt: up.value + window - 1)
        #expect(d.vaultKeysNotice == nil)
        // A resume: the window counts from it.
        up.value += 5000
        d.start()
        d.stop()
        d.collectDrained(sentAt: up.value + window - 1)
        #expect(d.vaultKeysNotice == nil)
        // A collect that failed starts it again.
        up.value += 5000
        d.collectorFailed(RelayError(status: 503, code: RelayError.internalError), of: d.mem.withLock { d.collectRound })
        d.collectDrained(sentAt: up.value + 100)
        #expect(d.vaultKeysNotice == nil)
        d.collectDrained(sentAt: up.value + window)
        #expect(d.vaultKeysNotice == .unconfirmed)
        // A later resume does not take the judgment back.
        up.value += 5000
        d.start()
        d.stop()
        #expect(d.vaultKeysNotice == .unconfirmed)
    }

    // MARK: the WebSocket probe

    /// When the probe is due: never for a long-poll phone, a phone with no refused rekey or one already judged; for a streaming phone
    /// not before the day is up and the bound (60 s + wait + 5 s) since the stream opened or was last cut or failed.
    @Test func theProbeIsDueOnlyAfterTheDayAndTheBoundSinceTheStreamOpenedOrWasCut() async throws {
        let s = try await streaming()
        let (d, up, clock) = (s.device, s.uptime, s.clock)
        #expect(d.keysProbeBound == 60 + 25 + 5)
        #expect(d.keysProbeDelay() == nil) // no refused rekey
        try await refuseOne(s.aged)
        let early = try #require(d.keysProbeDelay())
        #expect(early > 23.9 * 3600 && early <= 24 * 3600)
        clock.value = clock.value.addingTimeInterval(25 * 3600)
        #expect(d.keysProbeDelay() == 0)
        // The stream was just cut: the rest of the bound is waited out, not a day.
        d.streamEnded()
        #expect(d.keysProbeDelay() == 90)
        up.value += 40
        #expect(d.keysProbeDelay() == 50)
        up.value += 50
        #expect(d.keysProbeDelay() == 0)
        // A long-poll phone is never probed.
        let poller = try await aged()
        try await refuseOne(poller)
        poller.clock.value = poller.clock.value.addingTimeInterval(25 * 3600)
        #expect(poller.device.keysProbeDelay() == nil)
    }

    @Test func aFailedProbeSetsTheBoundAgainAndAnOpenLeaseOrAStreamsEndForgetsNothingProved() async throws {
        let s = try await streaming()
        let (d, up, clock) = (s.device, s.uptime, s.clock)
        try await refuseOne(s.aged)
        clock.value = clock.value.addingTimeInterval(25 * 3600)
        // The relay does not answer the collect (no mailbox is served): the probe fails and the bound starts again.
        #expect(await d.probeKeysDrained() == false)
        #expect(d.keysProbeDelay() == 90 && d.vaultKeysNotice == nil)
        up.value += 90
        // A stream message still unacked: nothing is proved, the lease stays open.
        d.keysProbe.leased("01A", true)
        #expect(await d.probeKeysDrained() == false && d.vaultKeysNotice == nil)
        // The stream ends: its leases are forgotten, and the bound starts again.
        d.streamEnded()
        #expect(d.keysProbe.idle && d.keysProbeDelay() == 90)
        up.value += 90
        // Quiet and drained: its short batch judges, and it is stored.
        relay.serveMailbox = true
        #expect(await d.probeKeysDrained() == true)
        #expect(d.vaultKeysNotice == .unconfirmed && vault(d)?.keysProved == true && d.keysProbeDelay() == nil)
    }

    /// A waiting answer's waiver ends on a quiet stream: the probe becomes due when it does, and judges.
    @Test func theWaiversEndOnAQuietStreamMakesTheProbeDue() async throws {
        let s = try await streaming()
        let (d, clock) = (s.device, s.clock)
        try await refuseOne(s.aged)
        clock.value = clock.value.addingTimeInterval(25 * 3600)
        try await d.handle(s.vault.msg(try s.vault.rekey(d).envelope))
        _ = try await relay.nextDeposit()
        let wait = try #require(d.keysProbeDelay())
        #expect(wait > 23.9 * 3600 && wait <= 24 * 3600)
        #expect(await d.probeKeysDrained() == false)
        clock.value = clock.value.addingTimeInterval(24 * 3600 + 1)
        #expect(d.keysProbeDelay() == 0)
        relay.serveMailbox = true
        #expect(await d.probeKeysDrained() == true)
        #expect(d.vaultKeysNotice == .unconfirmed)
    }

    /// The look's loop: woken early by a cut in the first 90 s, it waits the rest and not a full bound again, then looks and
    /// proves; a look that proved nothing is tried again when the bound is over.
    @Test func theProbeLoopWaitsTheRestAfterACutAndTriesAgainAfterTheBound() async throws {
        let s = try await streaming()
        let (d, up, clock) = (s.device, s.uptime, s.clock)
        try await refuseOne(s.aged)
        clock.value = clock.value.addingTimeInterval(25 * 3600)
        d.streamEnded() // a cut: the look is 90 s away
        let slept = Box<[TimeInterval]>([])
        var woken = 0
        await d.runKeysProbeLoop { wait in
            slept.value.append(wait)
            woken += 1
            switch woken {
            case 1:
                up.value += 40 // woken with 50 s left: the rest, not 90 again
                self.relay.serveMailbox = false
            case 2:
                up.value += 50 // the look fails (no mailbox): the bound starts again
            default:
                up.value += wait
                self.relay.serveMailbox = true // the next look proves
            }
        }
        #expect(slept.value == [90, 50, 90])
        #expect(d.vaultKeysNotice == .unconfirmed)
    }
}

// swiftlint:enable line_length
