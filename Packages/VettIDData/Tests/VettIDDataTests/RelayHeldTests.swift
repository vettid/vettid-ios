import Foundation
import Testing
import VettIDCrypto
@testable import VettIDData
import VettIDVault

/// `relay_held: {since}` of a `<connection>` (VAULT-MESSAGING 0.90.0 §3.4.2 RK14, §10.4 `connection.list`).
@Suite struct RelayHeldTests {
    func info(_ extra: String) throws -> ConnectionInfo {
        let head = #"{"id":"c1","kind":"connection","state":"active","name":"Ada","ik":"","version":2"#
        let o = try StrictJson.parseObject(head + extra + "}")
        return ConnectionParser.connection(try #require(Connection.of(o)))
    }

    @Test func aListRowWithRelayHeldIsHeld() throws {
        let c = try info(#","relay_held":{"since":"2026-11-12T10:00:00Z"}"#)
        #expect(c.relayHeld)
        #expect(c.relayHeldSince == ConnectionParser.instant("2026-11-12T10:00:00Z"))
    }

    @Test func aRowWithoutRelayHeldIsNotHeld() throws {
        #expect(try !info("").relayHeld)
    }

    /// Only the presence counts: any value but null is held, whatever its type, and never fails the row.
    @Test func anOddRelayHeldIsStillHeldAndTheRowStillReads() throws {
        let odd = [
            #","relay_held":true"#, #","relay_held":{}"#, #","relay_held":{"since":7}"#,
            #","relay_held":"2026-11-12T10:00:00Z""#, #","relay_held":{"since":"yesterday"}"#, #","relay_held":[1]"#,
        ]
        for extra in odd {
            let c = try info(extra)
            #expect(c.relayHeld && c.id == "c1" && c.state == .active, "\(extra)")
        }
        #expect(try info(#","relay_held":{"since":7}"#).relayHeldSince == nil)
    }

    @Test func aNullRelayHeldIsNotHeld() throws {
        #expect(try !info(#","relay_held":null"#).relayHeld)
    }
}
