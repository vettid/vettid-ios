import Foundation
import Testing
import VettIDCrypto
@testable import VettIDData
import VettIDVault

// Fixtures stay on one line each.
// swiftlint:disable line_length

/// `relay_held: {since}` of a `<connection>` (VAULT-MESSAGING 0.90.0 §3.4.2 RK14, §10.4 `connection.list`).
@Suite struct RelayHeldTests {
    func info(_ extra: String) throws -> ConnectionInfo {
        let o = try StrictJson.parseObject(#"{"id":"c1","kind":"connection","state":"active","name":"Ada","ik":"","version":2\#(extra)}"#)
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

    @Test func aRelayHeldOfAnotherShapeIsIgnored() throws {
        for extra in [#","relay_held":null"#, #","relay_held":true"#, #","relay_held":{}"#, #","relay_held":{"since":7}"#, #","relay_held":"2026-11-12T10:00:00Z""#, #","relay_held":{"since":"yesterday"}"#] {
            #expect(try !info(extra).relayHeld, "\(extra)")
        }
    }
}
