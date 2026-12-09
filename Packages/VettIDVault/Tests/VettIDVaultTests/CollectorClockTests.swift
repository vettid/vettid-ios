import Foundation
import Testing
@testable import VettIDRelay
@testable import VettIDVault

/// The device's collector reads its pauses on the device's uptime, not on the phone's date: a date set back by an hour
/// changes nothing for it.
@Suite struct CollectorClockTests {
    @Test func theCollectorReadsTheUptimeNotThePhonesDate() async throws {
        let t = LostAnswerTests()
        let up = LostAnswerTests.Uptime()
        let clock = LostAnswerTests.PhoneClock()
        let (d, _) = try await t.ops.base.pairedDevice(cfg: t.config(timeout: 5, uptime: up, clock: clock))
        let c = d.collector(of: 0)
        let before = c.uptime()
        #expect(before == up.now)
        clock.advance(-3600)
        #expect(c.uptime() == before, "the phone's date set back is not the collector's clock")
        up.advance(7)
        #expect(c.uptime() == before + 7)
    }
}
