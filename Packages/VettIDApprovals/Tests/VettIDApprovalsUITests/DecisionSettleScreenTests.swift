#if os(iOS)
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import VettIDApprovals
@testable import VettIDApprovalsUI
@testable import VettIDData
import VettIDDataTesting
@testable import VettIDUI

// Fixtures stay on one line each.
// swiftlint:disable line_length

/// A swapped-in request's screen takes no decision for a second after it comes to the front (ANDROID-PLAN §4 "The approvals
/// indicator" 9; vettid-android `DecisionSettleTest`): shown disabled on every kind of request screen, refused at the action,
/// counted in front only, and live on every other opening. Time is virtual (``ManualWait``).
@MainActor
@Suite(.serialized) struct DecisionSettleScreenTests {
    let fake = FakeApprovals(connections: FakeConnections())
    let wait = ManualWait()

    private func settle(swapped: Bool) -> DecisionSettle {
        let wait = wait
        return DecisionSettle(swapped: swapped) { await wait.sleep($0) }
    }

    // MARK: In front

    @Test func theSecondCountsOnlyWhileTheScreenIsInFront() {
        func front(active: Bool = true, shown: Bool = true, covered: Bool = false, locked: Bool = false, call: Bool = false) -> Bool {
            ApprovalDetailRoute.inFront(active: active, shown: shown, covered: covered, locked: locked, callShown: call)
        }
        #expect(front())
        #expect(!front(active: false), "the background or the inactive scene (CallKit's screen)")
        #expect(!front(shown: false), "the view not shown: another screen over it")
        #expect(!front(covered: true), "the daily check's cover")
        #expect(!front(locked: true), "the app lock's cover")
        #expect(!front(call: true), "the call screen")
    }

    // MARK: Refused at the action

    private func model(_ a: PendingApproval) async -> ApprovalDetailViewModel {
        fake.listed = [a]
        let m = ApprovalDetailViewModel(key: a.key, approvals: fake, connections: FakeConnections(), vault: FakeItems())
        await m.settle()
        return m
    }

    @Test func aTapWithinTheSecondCallsNoDecisionAndOneAfterItDoes() async {
        let m = await model(Samples.share())
        let s = settle(swapped: true)
        s.front(true)
        let a = ApprovalDetailRoute.actions(m, host: ApprovalsHost(), settle: s)
        fake.calls = []
        a.onApprove()
        a.onDeny()
        a.onToggleShareItem("s1")
        a.onAskBlock(true)
        a.onAskMute(true)
        a.onMute()
        a.onBlock()
        a.onAskEndAccess()
        a.onEndAccess()
        a.onToggleGrant(0)
        a.onAnswerGrant(0, "x")
        a.onGrantUses(1)
        a.onGrantExpiresIn(1)
        a.onRetryItems()
        a.onRetryDocument()
        a.onRetryCwd()
        #expect(fake.calls.isEmpty && m.state.shareExcluded.isEmpty && !m.state.confirmBlock && !m.state.confirmMute && !m.state.confirmEnd)
        #expect(m.state.grantUses == nil && m.state.grantExpiresIn == nil)
        // The settling screen takes the answer of a question already open only to close it.
        a.onAskBlock(false)
        a.onAskMute(false)
        #expect(await eventually { wait.started == 1 })
        wait.advance()
        #expect(await eventually { !s.settling })
        let live = ApprovalDetailRoute.actions(m, host: ApprovalsHost(), settle: s)
        live.onToggleShareItem("s1")
        #expect(m.state.shareExcluded == ["s1"])
        live.onAskBlock(true)
        #expect(m.state.confirmBlock)
        live.onAskBlock(false)
        live.onDeny()
        await m.settle()
        #expect(!fake.calls.isEmpty, "a decision after the second")
    }

    /// What each action reached, counted by name.
    @MainActor private final class Spy {
        var seen: [String: Int] = [:]
        func hit(_ name: String) { seen[name, default: 0] += 1 }

        var actions: DecisionActions {
            var a = DecisionActions()
            a.onApprove = { self.hit("onApprove") }
            a.onDeny = { self.hit("onDeny") }
            a.onAskBlock = { self.hit($0 ? "onAskBlock" : "onAskBlock(false)") }
            a.onBlock = { self.hit("onBlock") }
            a.onAskMute = { self.hit($0 ? "onAskMute" : "onAskMute(false)") }
            a.onMute = { self.hit("onMute") }
            a.onToggleShareItem = { _ in self.hit("onToggleShareItem") }
            a.onToggleGrant = { _ in self.hit("onToggleGrant") }
            a.onAnswerGrant = { _, _ in self.hit("onAnswerGrant") }
            a.onGrantUses = { _ in self.hit("onGrantUses") }
            a.onGrantExpiresIn = { _ in self.hit("onGrantExpiresIn") }
            a.onAskEndAccess = { self.hit("onAskEndAccess") }
            a.onEndAccess = { self.hit("onEndAccess") }
            a.onRetryDocument = { self.hit("onRetryDocument") }
            a.onRetryItems = { self.hit("onRetryItems") }
            a.onRetryCwd = { self.hit("onRetryCwd") }
            a.onChooseSeconds = { _ in self.hit("onChooseSeconds") }
            return a
        }

        static func press(_ a: DecisionActions) {
            a.onApprove()
            a.onDeny()
            a.onAskBlock(true)
            a.onAskBlock(false)
            a.onBlock()
            a.onAskMute(true)
            a.onAskMute(false)
            a.onMute()
            a.onToggleShareItem("s1")
            a.onToggleGrant(0)
            a.onAnswerGrant(0, "x")
            a.onGrantUses(1)
            a.onGrantExpiresIn(1)
            a.onAskEndAccess()
            a.onEndAccess()
            a.onRetryDocument()
            a.onRetryItems()
            a.onRetryCwd()
            a.onChooseSeconds(900)
        }
    }

    /// Each decision is refused by name while settling, and each goes through after the second; a question's closing is not
    /// a decision.
    @Test(arguments: DecisionActionNames.guarded.sorted())
    func eachDecisionIsRefusedWhileSettlingAndGoesThroughAfter(name: String) async {
        let s = settle(swapped: true)
        s.front(true)
        let spy = Spy()
        Spy.press(ApprovalDetailRoute.guarded(spy.actions, by: s))
        #expect(spy.seen[name] == nil, "\(name) while settling")
        #expect(spy.seen["onAskBlock(false)"] == 1 && spy.seen["onAskMute(false)"] == 1, "closing a question is not a decision")
        #expect(await eventually { wait.started == 1 })
        wait.advance()
        #expect(await eventually { !s.settling })
        Spy.press(ApprovalDetailRoute.guarded(spy.actions, by: s))
        #expect(spy.seen[name] == 1, "\(name) after the second")
        let free = Spy()
        Spy.press(ApprovalDetailRoute.guarded(free.actions, by: nil))
        #expect(free.seen[name] == 1, "\(name) with no settle")
    }

    /// A new `DecisionActions` field is guarded or left open on purpose, never open by default: it is named in one set or the
    /// other (``DecisionActionNames``), and a name in both, or in neither, fails.
    @Test func everyActionFieldIsGuardedOrExemptByName() {
        let fields = DecisionActionNames.fields
        #expect(DecisionActionNames.guarded.isDisjoint(with: DecisionActionNames.exempt))
        let named = DecisionActionNames.guarded.union(DecisionActionNames.exempt)
        #expect(fields.subtracting(named).isEmpty, "not named guarded or exempt: \(fields.subtracting(named).sorted())")
        #expect(named.subtracting(fields).isEmpty, "named but no field: \(named.subtracting(fields).sorted())")
    }

    /// What the spy of the by-name test presses is the guarded set.
    @Test func theSpyPressesExactlyTheGuardedActions() {
        let spy = Spy()
        Spy.press(spy.actions)
        let pressed = Set(spy.seen.keys.map { $0.replacingOccurrences(of: "(false)", with: "") })
        #expect(pressed == DecisionActionNames.guarded)
    }

    @Test func approveAndDenyOfEveryKindWaitThenGo() async {
        let kinds: [PendingApproval] = [
            Samples.auth(), Samples.grant(), Samples.critical(), Samples.share(), Samples.device(), Samples.device("device.session.pending"),
        ]
        for kind in kinds {
            let m = await model(kind)
            let s = settle(swapped: true)
            s.front(true)
            fake.calls = []
            let a = ApprovalDetailRoute.actions(m, host: ApprovalsHost(), settle: s)
            a.onDeny()
            a.onApprove()
            await m.settle()
            #expect(fake.calls.isEmpty, "\(kind.key): settling")
            let free = ApprovalDetailRoute.actions(m, host: ApprovalsHost(), settle: settle(swapped: false))
            free.onDeny()
            await m.settle()
            #expect(!fake.calls.isEmpty, "\(kind.key): a screen not swapped in is live")
        }
    }

    @Test func backIsNeverBlocked() async {
        let m = await model(Samples.auth())
        var backs = 0
        var host = ApprovalsHost()
        host.onBack = { backs += 1 }
        let s = settle(swapped: true)
        s.front(true)
        let a = ApprovalDetailRoute.actions(m, host: host, settle: s)
        a.onBack()
        a.onFinish()
        #expect(backs == 1 && s.settling)
    }

    @Test func leavingTheFrontRefusesAgainAtOnce() async {
        let m = await model(Samples.share())
        let s = settle(swapped: true)
        s.front(true)
        #expect(await eventually { wait.started == 1 })
        wait.advance()
        #expect(await eventually { !s.settling })
        s.front(false)
        ApprovalDetailRoute.actions(m, host: ApprovalsHost(), settle: s).onToggleShareItem("s1")
        #expect(m.state.shareExcluded.isEmpty)
    }

    // MARK: Shown disabled

    private func held(_ h: HeldApproval) -> ApprovalDetailState {
        var s = ApprovalDetailState(key: "device:approval.pending:h1")
        s.approval = .device(DeviceRequest(
            type: "approval.pending", id: "h1", deviceName: "Bot", role: "agent", requestType: "agent.request", receivedAt: Samples.t0,
            exp: Date().addingTimeInterval(300), deviceID: "A", held: h
        ))
        s.heldItems = [ItemSummary(itemID: "i1", version: 1, name: "GitHub", category: "login", sensitivity: .secret, fieldLabels: [ItemFieldLabel(fieldID: "f1", label: "Token", kind: "password")])]
        s.itemsRead = .read
        return s
    }

    private func state(_ a: PendingApproval) -> ApprovalDetailState {
        var s = ApprovalDetailState(key: a.key)
        s.approval = a
        s.connectionName = "Sam Lee"
        s.connectionKnown = true
        s.items = [AnswerItem(id: "x", name: "Card", category: "insurance")]
        return s
    }

    /// Each kind of request screen, with where its decisions are: the buttons at the bottom, and (when there are any) the
    /// controls in the middle (none: the sign-in's and the critical use's password field takes typing while the screen settles) (a toggle, a choice, "Block this request", "Deny and end access now", the mute).
    private struct Kind {
        let name: String
        let state: ApprovalDetailState
        let primary: Bool
        let secondary: Bool
        let middle: Bool?
        init(_ name: String, _ state: ApprovalDetailState, primary: Bool, secondary: Bool, _ middle: Bool?) {
            self.name = name
            self.state = state
            self.primary = primary
            self.secondary = secondary
            self.middle = middle
        }
    }

    private func screens() -> [Kind] {
        var renewal = ApprovalDetailState(key: "device:device.session.pending:s1")
        renewal.approval = .device(DeviceRequest(type: "device.session.pending", id: "s1", deviceName: nil, role: "agent", requestType: nil, receivedAt: Samples.t0, exp: nil, deviceID: "dev1"))
        var session = ApprovalDetailState(key: "device:device.session.pending:s1")
        session.approval = renewal.approval
        renewal.sessionEnd = Date().addingTimeInterval(3_600)
        var withdrawn = state(Samples.auth())
        withdrawn.withdrawn = true
        let run = ItemRun(itemID: "i1", fieldID: "f1", program: "/x", sha256: String(repeating: "1a2b3c4d5e6f7a8b", count: 4), argv: ["/x"], cwd: nil, how: .env, name: "T", env: [], flags: [], previousSha256: nil, previousPath: nil, replaces: nil)
        var left = renewal
        left.endFailure = .network
        var gone = left
        gone.gone = true
        var notHeld = left
        notHeld.approval = nil
        notHeld.notHeld = true
        notHeld.endRequest = renewal.approval
        var unread = held(.itemUse(itemID: "i9", fieldID: "f2", data: [1]))
        unread.itemsRead = .failed
        var typed = state(Samples.auth())
        typed.password = "pw"
        var typedCritical = state(Samples.critical())
        typedCritical.password = "pw"
        return [
            Kind("sign-in with a password typed", typed, primary: true, secondary: true, false),
            Kind("critical use with a password typed", typedCritical, primary: true, secondary: true, false),
            Kind("items unread", unread, primary: false, secondary: true, true),
            Kind("run", held(.itemRun(run)), primary: true, secondary: true, nil),
            // A request that left, whose failed end offers Try again: Back (its button) stays.
            Kind("gone", gone, primary: false, secondary: false, true),
            Kind("not held", notHeld, primary: false, secondary: false, true),
            Kind("connection", state(.connection(Samples.incoming())), primary: true, secondary: true, true),
            Kind("sign-in", state(Samples.auth()), primary: false, secondary: true, false),
            Kind("grant", state(Samples.grant()), primary: true, secondary: true, true),
            Kind("critical", state(Samples.critical()), primary: false, secondary: true, false),
            Kind("share", state(Samples.share()), primary: true, secondary: true, true),
            Kind("agent way", held(.itemGet(itemID: "i1", fieldIDs: ["f1"])), primary: true, secondary: true, nil),
            // A session request is allowed for a length (its Allow and its length rows wait); a renewal too, beside its end of access.
            Kind("new session", session, primary: true, secondary: true, true),
            Kind("renewal", renewal, primary: true, secondary: true, true),
            // Close stays: only the mute waits.
            Kind("withdrawn", withdrawn, primary: false, secondary: false, true),
        ]
    }

    @Test func everyKindOfRequestScreenShowsItsDecisionsDisabledWhileSettling() async {
        for kind in screens() {
            let (name, s, middle) = (kind.name, kind.state, kind.middle)
            let settling = await picture(ApprovalDetailScreen(state: s, actions: DecisionActions(), settling: true))
            let live = await picture(ApprovalDetailScreen(state: s, actions: DecisionActions(), settling: false))
            #expect(!settling.differs(live, rows: 0..<Picture.topBar), "\(name): Back and the top bar are as they are live")
            #expect(settling.differs(live, rows: Picture.primaryRows) == kind.primary, "\(name): the primary button")
            #expect(settling.differs(live, rows: Picture.secondaryRows) == kind.secondary, "\(name): the secondary button")
            if let middle {
                #expect(settling.differs(live, rows: Picture.topBar..<Picture.primaryRows.lowerBound) == middle, "\(name): the controls above them")
            }
        }
    }

    /// An approval's document that failed to load shows Try again: it waits with the rest, and Back stays.
    @Test func theDocumentsRetryWaits() async {
        var r = AuthenticationRequest(requestID: "a1", connectionID: "c1", context: "Approve on Example Service", receivedAt: Date(), exp: nil, purpose: .approval)
        r.documentSha256 = "x"
        var s = ApprovalDetailState(key: "auth:a1")
        s.approval = .authentication(r)
        s.connectionName = "Sam Lee"
        s.document = .failed(.noResponse)
        s.documentGeneration = 1
        let settling = await picture(ApprovalDetailScreen(state: s, actions: DecisionActions(), settling: true))
        let live = await picture(ApprovalDetailScreen(state: s, actions: DecisionActions(), settling: false))
        #expect(!settling.differs(live, rows: 0..<Picture.topBar), "Back and the top bar are as they are live")
        #expect(settling.differs(live, rows: Picture.topBar..<Picture.primaryRows.lowerBound), "the document's Try again")
    }

    /// A run's panel has Deny at the left and Approve at the right of one row: each waits.
    @Test func aRunsDenyAndApproveBothWait() async {
        var run = ApprovalDetailState(key: "device:approval.pending:h1")
        run.approval = held(.itemRun(ItemRun(itemID: "i1", fieldID: "f1", program: "/x", sha256: String(repeating: "1a2b3c4d5e6f7a8b", count: 4), argv: ["/x"], cwd: nil, how: .env, name: "T", env: [], flags: [], previousSha256: nil, previousPath: nil, replaces: nil))).approval
        run.heldItems = held(.catalog).heldItems
        run.itemsRead = .read
        let settling = await picture(ApprovalDetailScreen(state: run, actions: DecisionActions(), settling: true))
        let live = await picture(ApprovalDetailScreen(state: run, actions: DecisionActions(), settling: false))
        let rows = Picture.primaryRows.lowerBound..<Picture.secondaryRows.upperBound
        #expect(settling.differs(live, rows: rows, columns: 0..<195), "Deny at the left")
        #expect(settling.differs(live, rows: rows, columns: 195..<390), "Approve at the right")
    }

    // MARK: The screen as drawn

    /// A screen drawn at a phone's size: a disabled control is drawn dimmed, so the two states differ where a decision is.
    private struct Picture {
        static let topBar = 64
        static let primaryRows = 700..<780
        static let secondaryRows = 780..<844
        let pixels: [UInt8]
        let width: Int
        var blank: Bool { Set(pixels.prefix(4_000_000)).count < 3 }

        func differs(_ other: Picture, rows: Range<Int>, columns: Range<Int>? = nil) -> Bool {
            let cols = columns ?? 0..<width
            for r in rows {
                let lo = (r * width + cols.lowerBound) * 4, hi = (r * width + cols.upperBound) * 4
                guard hi <= pixels.count, hi <= other.pixels.count else { return false }
                if pixels[lo..<hi] != other.pixels[lo..<hi] { return true }
            }
            return false
        }
    }

    private func picture(_ view: some View) async -> Picture {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIHostingController(rootView: view.vettIDTheme(.light))
        window.isHidden = false
        defer { window.isHidden = true }
        var shot = Self.draw(window)
        // The first frames may be empty: until something is drawn.
        _ = await eventually {
            shot = Self.draw(window)
            return !shot.blank
        }
        return shot
    }

    private static func draw(_ window: UIWindow) -> Picture {
        window.layoutIfNeeded()
        let w = 390, h = 844
        var data = [UInt8](repeating: 0, count: w * h * 4)
        data.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(
                data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return }
            ctx.translateBy(x: 0, y: CGFloat(h))
            ctx.scaleBy(x: 1, y: -1)
            window.layer.render(in: ctx)
        }
        return Picture(pixels: data, width: w)
    }
}
// swiftlint:enable line_length
#endif
