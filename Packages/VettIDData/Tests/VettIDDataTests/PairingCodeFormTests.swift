import Foundation
import Testing
import VettIDCrypto
@testable import VettIDData
import VettIDDataTesting
@testable import VettIDVault

// Fixtures stay on one line each.
// swiftlint:disable line_length

/// The code form of pairing an agent or a desktop (VAULT-MESSAGING §6.7.2 and its 0.94.1 erratum; ANDROID-PLAN 0.1.143 §4 "Pair an
/// agent (AA2)", step 1): the 8-character code, the relay shown when it is not the app's own, the link when the vault answers with
/// one or says `claim_unavailable`, **Show a link instead**, and the asking again of a code-less answer. The phone derives nothing.
@MainActor
extension PairingManagerTests {
    private func json(_ s: String) throws -> JsonObject { try StrictJson.parseObject(Array(s.utf8)) }

    /// `{pairing_id, code, exp, r}`; a nil member is left out.
    func codeAnswer(_ id: String = "c1", code: String? = "ABCD-EFGH", r: String? = "https://relay.vettid.org", exp: Date? = nil) throws -> JsonObject {
        var members = [#""pairing_id":"\#(id)""#, #""exp":"\#(iso(exp ?? time.now().addingTimeInterval(600)))""#]
        if let code { members.append(#""code":"\#(code)""#) }
        if let r { members.append(#""r":"\#(r)""#) }
        return try json("{" + members.joined(separator: ",") + "}")
    }

    /// The vault's cached copy: no `code`.
    func codeless(_ id: String) throws -> JsonObject { try codeAnswer(id, code: nil) }

    func codeManager(_ ops: FakePairingOps, builtIn: String? = "https://relay.vettid.org") -> PairingManager {
        let base = time.now
        return PairingManager(ops: { ops }, now: { [skew] in base().addingTimeInterval(skew.value) }, sleep: time.sleep, builtInRelay: builtIn)
    }

    func scripted(_ answers: FakePairingOps.Scripted...) throws -> FakePairingOps {
        let ops = try ops()
        ops.codeScript = answers
        return ops
    }

    // MARK: The code

    @Test func aCodeAnswerShowsTheCodeAndNoLink() async throws {
        let ops = try scripted(.answer(try codeAnswer()))
        let m = codeManager(ops)
        await m.start()
        let c = try #require(code(m))
        #expect(c.isCode && c.code == "ABCD-EFGH" && c.link.isEmpty && c.pairingID == "c1")
        #expect(c.secret == "ABCD-EFGH")
        #expect(c.exp == t0.addingTimeInterval(600))
        #expect(ops.forms == [.code] && ops.calls == ["create"])
        // The code never reaches a text, a dump or a mirror.
        #expect(!"\(c)".contains("ABCD") && !String(reflecting: c).contains("ABCD"))
        #expect(Mirror(reflecting: c).children.isEmpty)
        var dumped = ""
        dump(c, to: &dumped)
        dump(m.state, to: &dumped)
        #expect(!dumped.contains("ABCD") && !dumped.contains("EFGH"))
        #expect(!"\(m.state)".contains("ABCD"))
    }

    @Test func theCodeIsGroupedAsTheVaultMadeItAndNothingElseIsShown() async throws {
        let ops = try scripted(.answer(try codeAnswer(code: "ABCDEFGH")))
        let m = codeManager(ops)
        await m.start()
        #expect(code(m)?.code == "ABCD-EFGH")
        // 8 symbols of the alphabet (no 0, 1, I, L or O, no lower case, no other length) or the answer is not shown, and rejected.
        for bad in ["ABCD-EFG0", "ABCD-EFGI", "abcd-efgh", "ABCD-EFG", "ABCD-EFGHJ", "ABCDE-FGH", "ABCD EFGH", "ABCD--EFGH"] {
            let o = try scripted(.answer(try codeAnswer("b1", code: bad)))
            let n = codeManager(o)
            await n.start()
            #expect(n.state.stage == .idle && n.state.error != nil, "\(bad)")
            await Task.yield()
            #expect(o.calls.contains("reject:b1"), "\(bad)")
        }
    }

    @Test func aCodeWithoutARelayOrAnEndIsNotShown() async throws {
        for answer in [try codeAnswer("b1", r: nil), try json(#"{"pairing_id":"b1","code":"ABCD-EFGH","r":"https://relay.vettid.org"}"#)] {
            let ops = try scripted(.answer(answer))
            let m = codeManager(ops)
            await m.start()
            #expect(m.state.stage == .idle && m.state.error != nil)
            await Task.yield()
            #expect(ops.calls.contains("reject:b1"))
        }
    }

    @Test func theCodeNeverLivesLongerThanItsTenMinutesPlusAMinute() async throws {
        let ops = try scripted(.answer(try codeAnswer(exp: t0.addingTimeInterval(3_600))))
        let m = codeManager(ops)
        await m.start()
        #expect(try #require(code(m)).exp <= t0.addingTimeInterval(11 * 60))
    }

    // MARK: The relay

    @Test func theRelayIsLeftOutWhenItIsTheAppsOwn() async throws {
        let ops = try scripted(.answer(try codeAnswer(r: "https://relay.vettid.org")))
        let m = codeManager(ops)
        await m.start()
        #expect(try #require(code(m)).relay == nil)
        // The built-in relay is compared as a base URL: the same host, with or without a trailing slash or the default port.
        for builtIn in ["https://relay.vettid.org/", "https://RELAY.vettid.org", "https://relay.vettid.org:443"] {
            let o = try scripted(.answer(try codeAnswer(r: "https://relay.vettid.org")))
            let n = codeManager(o, builtIn: builtIn)
            await n.start()
            #expect(try #require(code(n)).relay == nil, "\(builtIn)")
        }
    }

    @Test func anotherRelayIsShownAsHostAndPortExactlyAsTheDeviceTakesIt() async throws {
        let cases: [(r: String, shown: String)] = [
            ("https://relay.example.org", "relay.example.org"),
            ("https://relay.example.org:8443", "relay.example.org:8443"),
            ("https://relay.vettid.test:9443", "relay.vettid.test:9443"),
        ]
        for c in cases {
            let ops = try scripted(.answer(try codeAnswer(r: c.r)))
            let m = codeManager(ops)
            await m.start()
            #expect(try #require(code(m)).relay == c.shown, "\(c.r)")
        }
        // The same host on another port is another relay.
        let o = try scripted(.answer(try codeAnswer(r: "https://relay.vettid.org:8443")))
        let n = codeManager(o)
        await n.start()
        #expect(try #require(code(n)).relay == "relay.vettid.org:8443")
        // With no built-in relay known, the relay is always shown.
        let p = try scripted(.answer(try codeAnswer()))
        let q = codeManager(p, builtIn: nil)
        await q.start()
        #expect(try #require(code(q)).relay == "relay.vettid.org")
    }

    private func relayIsRefused(_ r: String) async throws -> Bool {
        let ops = try scripted(.answer(try codeAnswer("b1", r: r)))
        let m = codeManager(ops)
        await m.start()
        await Task.yield()
        return m.state.stage == .idle && m.state.error != nil && ops.calls.contains("reject:b1")
    }

    @Test func anExplicitDefaultPortIsNotShown() async throws {
        #expect(try await relayIsRefused("https://relay.example.org:443"))
        // Another port, and a port that merely contains 443, are fine.
        for ok in ["https://relay.example.org:4430", "https://relay.example.org:8443", "https://relay.example.org:1"] {
            let m = codeManager(try scripted(.answer(try codeAnswer("b1", r: ok))))
            await m.start()
            #expect(code(m) != nil, "\(ok)")
        }
    }

    @Test func aPortWithALeadingZeroIsNotShown() async throws {
        for r in ["https://relay.example.org:08443", "https://relay.example.org:0", "https://relay.example.org:00443"] {
            #expect(try await relayIsRefused(r), "\(r)")
        }
    }

    @Test func aHostWithAnEmptyLabelOrALeadingOrTrailingDotIsNotShown() async throws {
        for r in ["https://.relay.example.org", "https://relay.example.org.", "https://relay..example.org", "https://.", "https://relay.example.org.:8443"] {
            #expect(try await relayIsRefused(r), "\(r)")
        }
    }

    @Test func aHostWithALabelStartingOrEndingWithAHyphenIsNotShown() async throws {
        for r in ["https://-relay.example.org", "https://relay-.example.org", "https://relay.-example.org", "https://relay.example-.org", "https://relay.example.org-", "https://-"] {
            #expect(try await relayIsRefused(r), "\(r)")
        }
        // Hyphens and digits inside a label are fine.
        for ok in ["https://relay-1.example-2.org", "https://r1.example.org:8443", "https://localhost"] {
            let m = codeManager(try scripted(.answer(try codeAnswer("b1", r: ok))))
            await m.start()
            #expect(code(m) != nil, "\(ok)")
        }
    }

    /// §6.7.2 refuses an IP address literal: an IPv4 address ends in digits, which no DNS name's last label does.
    @Test func anIpAddressLiteralIsNotShown() async throws {
        for r in ["https://127.0.0.1", "https://10.0.0.1:8443", "https://192.168.1.20", "https://1", "https://relay.123", "https://0.0.0.0"] {
            #expect(try await relayIsRefused(r), "\(r)")
        }
        // A name with digits that does not end in them is a name.
        for ok in ["https://relay.example.org", "https://1.example.org", "https://relay.1a"] {
            let m = codeManager(try scripted(.answer(try codeAnswer("b1", r: ok))))
            await m.start()
            #expect(code(m) != nil, "\(ok)")
        }
    }

    @Test func aRelayThatIsNotAHostAndPortIsNotShown() async throws {
        for bad in ["http://relay.example.org", "relay.example.org", "https://relay.example.org/x", "https://u@relay.example.org", "https://relay.example.org:", "https://relay.example.org:99999", "https://Relay.example.org", "https://[::1]:8443", "https://"] {
            let ops = try scripted(.answer(try codeAnswer("b1", r: bad)))
            let m = codeManager(ops)
            await m.start()
            #expect(m.state.stage == .idle && m.state.error != nil, "\(bad)")
        }
    }

    // MARK: The link instead

    @Test func aVaultThatAnswersWithALinkGetsTheLinkScreenAtOnce() async throws {
        // A vault before 0.94.0 ignores `form` and answers `{pairing_id, link, exp}`.
        let ops = try ops()
        let m = codeManager(ops)
        await m.start()
        let c = try #require(code(m))
        #expect(!c.isCode && !c.link.isEmpty && c.pairingID == "p1")
        #expect(ops.forms == [.code] && ops.calls == ["create"])
    }

    @Test func claimUnavailableGetsTheLinkScreenAtOnceWithNoMessage() async throws {
        for role in [PairRole.agent, .desktop] {
            let ops = try scripted(.refuse("claim_unavailable"))
            ops.byRole[role.wire] = try created("l1", role.kind)
            let m = codeManager(ops)
            await m.start(role)
            let c = try #require(code(m))
            #expect(!c.isCode && c.pairingID == "l1")
            #expect(m.state.error == nil && m.state.role == role)
            // No code was made, so none is rejected; the link is asked for without `form`.
            #expect(ops.forms == [.code, .link] && ops.calls == ["create", "create"])
        }
    }

    @Test func busyAndLimitAreTheGeneralErrorNotTheLink() async throws {
        for (refusal, kind) in [("busy", FailureKind.busy), ("limit", .limit), ("relay_error", .other)] {
            let ops = try scripted(.refuse(refusal))
            let m = codeManager(ops)
            await m.start()
            #expect(m.state.stage == .idle && m.state.error != nil, "\(refusal)")
            if kind != .other { #expect(m.state.error == kind, "\(refusal)") }
            #expect(ops.forms == [.code] && ops.calls == ["create"])
        }
    }

    @Test func showALinkInsteadRejectsTheCodeThenMakesALink() async throws {
        let ops = try scripted(.answer(try codeAnswer()))
        let m = codeManager(ops)
        await m.start()
        #expect(code(m)?.isCode == true)
        await m.showLink(owner: 0)
        // The rejection first, then a create without `form`.
        #expect(ops.calls == ["create", "reject:c1", "create"])
        #expect(ops.forms == [.code, .link])
        let c = try #require(code(m))
        #expect(!c.isCode && c.pairingID == "p1" && !c.link.isEmpty)
        // Not again from the link's screen, and not for another screen's pairing.
        await m.showLink(owner: 0)
        #expect(ops.calls.count == 3)
    }

    @Test func showALinkInsteadIsForTheOwnerOfACodeOnly() async throws {
        let ops = try scripted(.answer(try codeAnswer()))
        let m = codeManager(ops)
        await m.start()
        await m.showLink(owner: 7)
        #expect(ops.calls == ["create"] && code(m)?.isCode == true)
        // A comparison is not a code.
        m.onEvent(pending("c1"))
        await m.showLink(owner: 0)
        #expect(ops.calls == ["create"] && compared(m) != nil)
    }

    @Test func showALinkInsteadForADesktopMakesADesktopsLink() async throws {
        let ops = try scripted(.answer(try codeAnswer()))
        ops.byRole["desktop"] = try created("l1", .desktop)
        let m = codeManager(ops)
        await m.start(.desktop)
        await m.showLink(owner: 0)
        #expect(ops.roles == ["desktop", "desktop"] && ops.forms == [.code, .link])
        #expect(code(m)?.pairingID == "l1" && m.state.role == .desktop)
    }

    @Test func aLinkThatCouldNotBeMadeAfterShowALinkInsteadIsTheGeneralError() async throws {
        let ops = try scripted(.answer(try codeAnswer()))
        let m = codeManager(ops)
        await m.start()
        ops.refuse["create"] = "relay_error"
        await m.showLink(owner: 0)
        #expect(m.state.stage == .idle && m.state.error != nil)
        // The code was rejected: nothing is left at the vault.
        #expect(ops.calls == ["create", "reject:c1", "create"])
    }

    // MARK: Asking again (VAULT-MESSAGING 0.94.1 §6.7.2 step 6)

    @Test func aCodelessAnswerIsAskedForAgainOnceAsANewRequest() async throws {
        let ops = try scripted(.answer(try codeless("x1")), .answer(try codeAnswer("c2", code: "JKMN-PQRS")))
        let m = codeManager(ops)
        await m.start()
        let c = try #require(code(m))
        #expect(c.code == "JKMN-PQRS" && c.pairingID == "c2")
        // At once, as the code form again, with nothing rejected (the new code replaces the first under the one-live-code rule).
        #expect(ops.forms == [.code, .code] && ops.calls == ["create", "create"])
    }

    @Test func aLinkAnsweringTheAskingAgainRejectsTheCodelessPairing() async throws {
        // A vault that ignores `form` the second time: its link is shown, and the code-less pairing is told it is not wanted.
        let ops = try scripted(.answer(try codeless("x1")), .answer(try created("l1")))
        let m = codeManager(ops)
        await m.start()
        #expect(ops.calls == ["create", "create", "reject:x1"])
        #expect(code(m)?.pairingID == "l1" && code(m)?.isCode == false)
    }

    @Test func twoCodelessAnswersRejectEachPairingThenShowTheLink() async throws {
        let ops = try scripted(.answer(try codeless("x1")), .answer(try codeless("x2")))
        let m = codeManager(ops)
        await m.start()
        #expect(ops.calls == ["create", "create", "reject:x1", "reject:x2", "create"])
        #expect(ops.forms == [.code, .code, .link])
        #expect(code(m)?.isCode == false && m.state.error == nil)
    }

    @Test func aCodelessPairingThatTheSecondAnswerRepeatsIsRejectedOnce() async throws {
        let ops = try scripted(.answer(try codeless("x1")), .answer(try codeless("x1")))
        let m = codeManager(ops)
        await m.start()
        #expect(ops.calls == ["create", "create", "reject:x1", "create"])
        #expect(code(m)?.isCode == false)
    }

    @Test func aLimitOfTheAskingAgainGoesToTheLinkScreenNotTheError() async throws {
        let ops = try scripted(.answer(try codeless("x1")), .refuse("limit"))
        let m = codeManager(ops)
        await m.start()
        #expect(ops.calls == ["create", "create", "reject:x1", "create"] && ops.forms == [.code, .code, .link])
        #expect(code(m)?.isCode == false && m.state.error == nil)
    }

    @Test func claimUnavailableOnTheAskingAgainAlsoGoesToTheLinkScreen() async throws {
        let ops = try scripted(.answer(try codeless("x1")), .refuse("claim_unavailable"))
        let m = codeManager(ops)
        await m.start()
        #expect(ops.calls == ["create", "create", "reject:x1", "create"])
        #expect(code(m)?.isCode == false && m.state.error == nil)
    }

    @Test func anotherFailureOfTheAskingAgainIsTheGeneralErrorAndTheCodelessPairingIsRejected() async throws {
        let ops = try scripted(.answer(try codeless("x1")), .refuse("busy"))
        let m = codeManager(ops)
        await m.start()
        #expect(m.state.stage == .idle && m.state.error == .busy)
        #expect(ops.calls == ["create", "create", "reject:x1"])
    }

    @Test func aCodeAnswerIsNeverAskedAgain() async throws {
        // The first answer with a code is the one used: a code-less duplicate of the same request could only come after it, and
        // the ops hand back the first answer to come (a second create is not made).
        let ops = try scripted(.answer(try codeAnswer()), .answer(try codeless("x1")))
        let m = codeManager(ops)
        await m.start()
        #expect(code(m)?.code == "ABCD-EFGH" && ops.calls == ["create"])
    }

    @Test func aCodelessAnswerOfASupersededPairingIsRejectedAndNotAskedAgain() async throws {
        let ops = try scripted(.answer(try codeless("x1")), .answer(try codeAnswer("c2")))
        let m = codeManager(ops)
        let gate = TestDeferred<Void>()
        ops.holdCodeCreate = gate
        let task = Task { await m.start() }
        try await ops.codeHeld.value()
        // The screen left while the first create was out.
        m.clear()
        gate.complete(())
        await task.value
        #expect(ops.calls == ["create", "reject:x1"])
        #expect(m.state.stage == .idle)
    }

    // MARK: The form asked for

    @Test func startAsksForTheFormItIsGiven() async throws {
        let ops = try scripted(.answer(try codeAnswer()))
        let m = codeManager(ops)
        await m.start(.agent, owner: 0, form: .link)
        #expect(ops.forms == [.link] && code(m)?.isCode == false)
        let o = try scripted(.answer(try codeAnswer()))
        let n = codeManager(o)
        await n.start(.agent, owner: 0, form: .code)
        #expect(o.forms == [.code] && code(n)?.isCode == true)
        // The opening of a screen (no form named) is a code.
        let p = try scripted(.answer(try codeAnswer()))
        let q = codeManager(p)
        await q.start(.agent, owner: 0)
        #expect(p.forms == [.code])
    }

    // MARK: Leaving while a request is out

    /// What the vault was told, once the manager's own tasks have run.
    private func settled() async { for _ in 0..<20 { await Task.yield() } }

    @Test func aScreenThatLeavesWhileShowALinkInsteadIsOutNeverShowsTheLinkAndTheCodeWasRejected() async throws {
        for how in ["clear", "leave"] {
            let ops = try scripted(.answer(try codeAnswer()))
            let m = codeManager(ops)
            await m.start()
            let gate = TestDeferred<Void>()
            ops.holdLinkCreate = gate
            let t = Task { await m.showLink(owner: 0) }
            try await ops.linkHeld.value()
            if how == "clear" { m.clear() } else { m.leave(token: m.state.token) }
            gate.complete(())
            await t.value
            await settled()
            // The code was rejected before the link was asked for; the link that came back is rejected, and nothing is shown.
            #expect(ops.calls == ["create", "reject:c1", "create", "reject:p1"], "\(how)")
            #expect(m.state.stage == .idle && m.state.error == nil, "\(how)")
        }
    }

    @Test func aScreenThatLeavesDuringTheAskingAgainShowsNothingAndRejectsWhatCameBack() async throws {
        // The re-ask answers with a code: it is rejected, not shown.
        let ops = try scripted(.answer(try codeless("x1")), .answer(try codeAnswer("c2")))
        let m = codeManager(ops)
        let gate = TestDeferred<Void>()
        ops.holdSecondCodeCreate = gate
        let t = Task { await m.start() }
        try await ops.secondCodeHeld.value()
        m.clear()
        gate.complete(())
        await t.value
        await settled()
        #expect(ops.calls == ["create", "create", "reject:c2"] && m.state.stage == .idle)

        // The re-ask is code-less again: both code-less pairings are rejected, and no link is made.
        let o = try scripted(.answer(try codeless("x1")), .answer(try codeless("x2")))
        let n = codeManager(o)
        let g = TestDeferred<Void>()
        o.holdSecondCodeCreate = g
        let u = Task { await n.start() }
        try await o.secondCodeHeld.value()
        n.clear()
        g.complete(())
        await u.value
        await settled()
        #expect(o.calls == ["create", "create", "reject:x1", "reject:x2"] && n.state.stage == .idle)
    }

    @Test func aTypedCodeEndsAtItsEndLikeALinkAndNewCodeMakesAnotherCode() async throws {
        let ops = try scripted(.answer(try codeAnswer()))
        let m = codeManager(ops)
        await m.start()
        await time.advance(seconds: 601)
        ops.codeScript = [.answer(try codeAnswer("c2", code: "JKMN-PQRS"))]
        guard case .codeExpired(let id, _) = m.state.stage else { Issue.record("stage \(m.state.stage)"); return }
        #expect(id == "c1")
        m.acknowledge()
        await m.start()
        #expect(code(m)?.code == "JKMN-PQRS" && ops.forms == [.code, .code])
        await Task.yield()
        #expect(ops.calls.contains("reject:c1"))
    }

    @Test func aTypedCodeIsComparedLikeALink() async throws {
        let ops = try scripted(.answer(try codeAnswer()))
        let m = codeManager(ops)
        await m.start()
        m.onEvent(pending("c1"))
        #expect(compared(m)?.pairingID == "c1")
    }
}
// swiftlint:enable line_length
