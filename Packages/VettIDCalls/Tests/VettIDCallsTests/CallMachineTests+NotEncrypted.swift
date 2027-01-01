import Foundation
import Testing
import VettIDVault
@testable import VettIDCalls

/// Who may send `call.end{not_encrypted}` (VAULT-MESSAGING 0.100.26, 0.100.27): the callee's device when it answers and cannot
/// start encryption; a caller never before an answer (its vault refuses it silently, and the callee would ring on).
extension CallMachineTests {
    // MARK: the callee's Answer

    /// An engine that cannot make or enable its cryptors, or keys that cannot be made or handed over (the signalling turns a
    /// failed key derivation or hand-over into a ``CallSecurityError``), end the answer with `not_encrypted`, not `failed`; any
    /// other failure of the answer stays `failed`.
    @Test func aFailedAnswerThatCannotStartEncryptionEndsNotEncrypted() async throws {
        struct Broken: Error {}
        struct Case {
            let name: String
            let engine: (@MainActor () throws -> FakeEngine)?
            let keys: (any Error)?
            let end: CallEnd
            let reason: String
        }
        let cases = [
            Case(name: "engine's cryptors", engine: {
                let e = FakeEngine()
                e.onRemoteSdp = { throw MediaNotEncryptedError("the frame encryption could not be made") }
                return e
            }, keys: nil, end: .notEncrypted, reason: "not_encrypted"),
            Case(name: "engine refused at its making", engine: { throw MediaNotEncryptedError("no cryptors") }, keys: nil, end: .notEncrypted,
                 reason: "not_encrypted"),
            Case(name: "key derivation or hand-over", engine: nil, keys: CallSecurityError("key hand-over"), end: .notEncrypted,
                 reason: "not_encrypted"),
            Case(name: "ordinary engine error", engine: {
                let e = FakeEngine()
                e.onRemoteSdp = { throw Broken() }
                return e
            }, keys: nil, end: .failed, reason: "failed"),
            Case(name: "ordinary signalling error", engine: nil, keys: Broken(), end: .failed, reason: "failed"),
        ]
        for c in cases {
            let other = FakeSignalling()
            other.answerFailure = c.keys
            let make = c.engine
            let m = machine(other, FakeEngines(make: { try make?() ?? FakeEngine() }))
            other.deliver(offer())
            await runCurrent()
            m.answer()
            await runCurrent()
            #expect(try ended(m).reason == c.end, "\(c.name)")
            #expect(other.sent.last == "end(\(callId), \(c.reason))", "\(c.name)")
            #expect(other.sent.filter { $0.hasPrefix("end") }.count == 1, "\(c.name)")
        }
    }

    // MARK: the caller, before an answer

    /// Placed, and no answer yet: a cryptor failing ends the call on this screen as not encrypted, and tells the vault `hangup`.
    @Test func aCallerWhoseCryptorFailsBeforeAnAnswerHangsUp() async throws {
        for ringing in [false, true] {
            for video in [false, true] {
                let s = FakeSignalling()
                let m = machine(s)
                s.startResult = { PlacedCall(callId: callId, exp: at(45_000)) }
                m.call("conn-1")
                await runCurrent()
                #expect(try live(m).phase == .calling)
                if ringing {
                    s.deliver(.ringing(callId: callId))
                    await runCurrent()
                    #expect(try live(m).phase == .ringing)
                }
                let engine = engines.last
                engine.emit(video ? .videoCryptor(.send, .encryptionFailed) : .cryptor(.send, .encryptionFailed))
                await runCurrent()
                #expect(try ended(m).reason == .notEncrypted, "ringing \(ringing), video \(video)")
                #expect(s.sent.last == "end(\(callId), hangup)", "ringing \(ringing), video \(video)")
                #expect(!s.sent.contains { $0.hasSuffix("not_encrypted)") })
            }
        }
    }

    /// The same for the call's own lane failing after `call.start` returned (its cryptors cannot be enabled, say).
    @Test func aCallerWhoseLaneFailsBeforeAnAnswerHangsUp() async throws {
        let s = FakeSignalling()
        let m = machine(s, FakeEngines(make: {
            let e = FakeEngine()
            e.onGathering = { throw MediaNotEncryptedError("the sender's frame encryption is off") }
            return e
        }))
        m.call("conn-1")
        await runCurrent()
        #expect(try ended(m).reason == .notEncrypted)
        #expect(s.sent.last == "end(\(callId), hangup)")
        #expect(!s.sent.contains { $0.hasSuffix("not_encrypted)") })
    }

    /// A refused answer arrives while the call rings, and the callee is waiting: that one is `not_encrypted` (the test beside
    /// it, ``anAnswerThatDoesNotVerifyEndsTheCall``, has it too).
    @Test func aRefusedAnswerIsStillNotEncryptedWhileRinging() async throws {
        let m = machine()
        try await placed(m)
        signalling.deliver(.ringing(callId: callId))
        await runCurrent()
        #expect(try live(m).phase == .ringing)
        signalling.deliver(.answerRejected(callId: callId))
        await runCurrent()
        #expect(try ended(m).reason == .notEncrypted)
        #expect(signalling.sent.last == "end(\(callId), not_encrypted)")
    }

    /// From the moment the answer is taken the call has an answer: keys or an SDP that the engine cannot use end it with
    /// `not_encrypted`, and a cryptor failing after that says so too.
    @Test func aFailureApplyingAnAcceptedAnswerIsNotEncrypted() async throws {
        let keys = FakeEngines(make: {
            let e = FakeEngine()
            e.onKeys = { throw MediaNotEncryptedError("keys after a decryption failure") }
            return e
        })
        let m = machine(nil, keys)
        try await placed(m)
        signalling.deliver(answerEvent().0)
        await runCurrent()
        #expect(try ended(m).reason == .notEncrypted)
        #expect(signalling.sent.last == "end(\(callId), not_encrypted)")

        let other = FakeSignalling()
        let m2 = machine(other)
        other.startResult = { PlacedCall(callId: callId, exp: at(45_000)) }
        m2.call("conn-1")
        await runCurrent()
        other.deliver(answerEvent().0)
        await runCurrent()
        #expect(try live(m2).phase == .connecting)
        engines.last.emit(.cryptor(.receive, .decryptionFailed))
        await runCurrent()
        #expect(try ended(m2).reason == .notEncrypted)
        #expect(other.sent.last == "end(\(callId), not_encrypted)")
    }

    // MARK: a ringing call and a sibling's failed Answer

    @Test func aSiblingsFailedAnswerEndsARingingCallAsNoLongerAvailable() async throws {
        let m = machine()
        signalling.deliver(offer())
        await runCurrent()
        signalling.sent.removeAll()
        signalling.deliver(.end(callId: callId, reason: CallReason.notEncrypted))
        await runCurrent()
        let end = try ended(m)
        #expect(end.reason == .unavailable)
        #expect(CallTexts.ended(end.reason, name: "Ada Lovelace", firstName: "Ada") == "This call is no longer available")
        #expect(end.reason.callKitReason == .failed, "reported to CallKit as a failed end, not a missed call")
        #expect(signalling.sent.isEmpty)
    }
}
