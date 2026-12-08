import Foundation
import Testing
@testable import VettIDData
import VettIDDataTesting
@testable import VettIDDevices

/// What New code and Try again ask for: the form the screen showed (ANDROID-PLAN 0.1.143 §4 "Pair an agent (AA2)").
@MainActor
extension PairViewModelTests {
    // MARK: New code and Try again keep the form shown

    var typedCode: PairingCode { PairingCode(pairingID: "p1", link: "", exp: exp, code: "ABCD-EFGH") }
    var linkCode: PairingCode { PairingCode(pairingID: "p2", link: "L", exp: exp) }

    @Test func aScreenOpensAskingForACode() async {
        let m = vm()
        await sync(m)
        #expect(pairing.startForms == [.code])
    }

    @Test func newCodeOnTheCodeScreenMakesACode() async {
        let m = vm()
        await sync(m)
        pairing.state = PairingState(stage: .code(typedCode))
        await sync(m)
        pairing.state = PairingState(stage: .codeExpired(pairingID: "p1", exp: exp))
        await sync(m)
        m.newCode()
        await sync(m)
        #expect(pairing.startForms == [.code, .code])
    }

    @Test func newCodeOnTheLinkScreenMakesALink() async {
        // A vault that answered the code request with a link, or claim_unavailable: the screen shows a link.
        let m = vm()
        await sync(m)
        pairing.state = PairingState(stage: .code(linkCode))
        await sync(m)
        pairing.state = PairingState(stage: .codeExpired(pairingID: "p2", exp: exp))
        await sync(m)
        m.newCode()
        await sync(m)
        #expect(pairing.startForms == [.code, .link])
    }

    @Test func tryAgainAfterAFailedLinkRetriesALink() async {
        let m = vm()
        await sync(m)
        pairing.state = PairingState(stage: .code(typedCode))
        await sync(m)
        m.linkInstead()
        await sync(m)
        // The link could not be made.
        pairing.state = PairingState(stage: .idle, error: .network)
        await sync(m)
        m.newCode()
        await sync(m)
        #expect(pairing.startForms == [.code, .link])
    }

    @Test func tryAgainAfterAFailedCodeRetriesACode() async {
        let m = vm()
        await sync(m)
        pairing.state = PairingState(stage: .idle, error: .network)
        await sync(m)
        m.newCode()
        await sync(m)
        #expect(pairing.startForms == [.code, .code])
    }

    /// Show a link instead that the pairing does not take (the code ended at the tap, or it is another screen's) keeps the form.
    @Test func aShowALinkInsteadThatDoesNothingKeepsTheCodeForm() async {
        // The code expired at the tap: the stage is no code any more.
        let m = vm()
        await sync(m)
        pairing.state = PairingState(stage: .code(typedCode))
        await sync(m)
        pairing.state = PairingState(stage: .codeExpired(pairingID: "p1", exp: exp))
        await sync(m)
        pairing.showLinkTakes = false
        m.linkInstead()
        await sync(m)
        m.newCode()
        await sync(m)
        #expect(pairing.startForms == [.code, .code])

        // A code still shown, but the pairing says no (another owner): the form goes back.
        let n = vm()
        await sync(n)
        pairing.state = PairingState(stage: .code(typedCode))
        await sync(n)
        n.linkInstead()
        await sync(n)
        pairing.state = PairingState(stage: .codeExpired(pairingID: "p1", exp: exp))
        await sync(n)
        n.newCode()
        await sync(n)
        #expect(pairing.startForms.last == .code)
    }

    /// A New code tapped while Show a link instead is still out asks for the link (the form is the link from the tap).
    @Test func newCodeWhileShowALinkInsteadIsOutAsksForTheLink() async {
        let m = vm()
        await sync(m)
        pairing.state = PairingState(stage: .code(typedCode))
        await sync(m)
        let gate = TestDeferred<Void>()
        pairing.showLinkGate = gate
        m.linkInstead()
        await Task.yield()
        pairing.state = PairingState(stage: .idle, error: .network)
        await Task.yield()
        m.newCode()
        await Task.yield()
        #expect(pairing.startForms.last == .link)
        gate.complete(())
        await sync(m)
    }

    /// With no code to replace (it expired), a request still out does not turn a New code into a link.
    @Test func newCodeWhileAnUntakenShowALinkInsteadIsOutAsksForACode() async {
        let m = vm()
        await sync(m)
        pairing.state = PairingState(stage: .code(typedCode))
        await sync(m)
        pairing.state = PairingState(stage: .codeExpired(pairingID: "p1", exp: exp))
        await sync(m)
        let gate = TestDeferred<Void>()
        pairing.showLinkGate = gate
        pairing.showLinkTakes = false
        m.linkInstead()
        await Task.yield()
        m.newCode()
        await Task.yield()
        #expect(pairing.startForms.last == .code)
        gate.complete(())
        await sync(m)
    }

    @Test func reopeningAfterALinkAsksForACodeAgain() async {
        let m = vm()
        await sync(m)
        pairing.state = PairingState(stage: .code(typedCode))
        await sync(m)
        m.linkInstead()
        await sync(m)
        pairing.state = PairingState(stage: .code(linkCode))
        await sync(m)
        m.cancel()
        let reopened = vm()
        await sync(reopened)
        #expect(pairing.startForms == [.code, .code])
        #expect(m.state.pairing.role == .agent)
    }
}
