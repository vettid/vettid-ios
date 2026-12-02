#if os(iOS)
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import VettIDApprovals
@testable import VettIDApprovalsUI
@testable import VettIDData
@testable import VettIDUI

// Texts and fixtures stay on one line each.
// swiftlint:disable line_length

/// ANDROID-PLAN 0.1.145 and 0.1.146 §4 "Requests held for approval": a desktop's held block or removal of a connection, in the
/// owner-approved words, with Approve and Deny; the deny-only desktop row for anything unresolved. Mirrors vettid-android
/// `DesktopConnectionRowsTest`.
@MainActor
@Suite(.serialized) struct DesktopConnectionRowsTests {
    private let day = Date(timeIntervalSince1970: 1_790_000_000)

    private func iso(_ s: String) -> String { AccountNames.isolate(s) }

    private func request(_ h: HeldApproval, name: String? = "Work desktop") -> DeviceRequest {
        DeviceRequest(type: "approval.pending", id: "h1", deviceName: name, role: "desktop", requestType: "block.add", receivedAt: Date(), exp: Date().addingTimeInterval(300), deviceID: "D", held: h)
    }

    private func block(_ id: String = "c1", note: String? = nil) -> HeldApproval { .desktopConnection(DesktopConnection(remove: false, connectionID: id, note: note)) }
    private func remove(_ id: String = "c1") -> HeldApproval { .desktopConnection(DesktopConnection(remove: true, connectionID: id)) }

    private func person(_ id: String, _ first: String, _ last: String, at: Date? = nil, service: Bool = false, state: ConnectionState = .active) -> ConnectionInfo {
        var c = ConnectionInfo(id: id, name: "", state: state)
        (c.firstName, c.lastName, c.createdAt, c.isService) = (first, last, at, service)
        return c
    }

    private func state(_ h: HeldApproval, _ cs: [ConnectionInfo], itemsRead: ItemsRead = .read) -> ApprovalDetailState {
        var s = ApprovalDetailState(key: "device:approval.pending:h1")
        s.approval = .device(request(h))
        s.heldConnections = cs
        s.itemsRead = itemsRead
        return s
    }

    private func height(_ view: some View) -> CGFloat {
        UIHostingController(rootView: view.vettIDTheme(.light)).sizeThatFits(in: CGSize(width: 390, height: 844)).height
    }

    @Test func theOwnerApprovedWordsWordForWord() {
        let a = PendingApproval.device(request(block()))
        let who = iso("Work desktop"), ana = iso("Ana Lee")
        let blocking = HeldShow.desktopConnection(remove: false, target: DesktopTargets.Shown(name: "Ana Lee", service: false), note: nil)
        let removing = HeldShow.desktopConnection(remove: true, target: DesktopTargets.Shown(name: "Ana Lee", service: false), note: nil)
        #expect(ApprovalTexts.title(a, held: blocking) == "\(who) wants to block \(ana)")
        #expect(ApprovalTexts.body(a, name: nil, held: blocking) == "Blocking ends your connection with \(ana). They can't connect with you again until you unblock them.")
        #expect(ApprovalTexts.title(a, held: removing) == "\(who) wants to remove \(ana)")
        #expect(ApprovalTexts.body(a, name: nil, held: removing) == "Removing ends your connection with \(ana).")
        #expect(ApprovalTexts.desktopNoteLabel(request(block())) == "Note from \(who):", "the desktop's name isolated")
        #expect(ApprovalTexts.desktopNoteLabel(request(block(), name: "\u{202E}Evil")) == "Note from \(iso("Evil")):")
    }

    @Test func aNamesakeIsFollowedByTheDayItWasConnected() {
        let a = PendingApproval.device(request(block()))
        let utc = TimeZone(identifier: "UTC")!
        let t = DesktopTargets.Shown(name: "Ana Lee", service: false, connectedOn: day)
        let date = day.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, timeZone: utc))
        #expect(ApprovalTexts.desktopTarget(t, zone: utc) == "\(iso("Ana Lee")) (connected \(date))")
        #expect(date.contains("2026"), "with its year")
        let shown = HeldShow.desktopConnection(remove: true, target: t, note: nil)
        let named = ApprovalTexts.desktopTarget(t)
        #expect(ApprovalTexts.title(a, held: shown) == "\(iso("Work desktop")) wants to remove \(named)")
        #expect(ApprovalTexts.body(a, name: nil, held: shown) == "Removing ends your connection with \(named).")
        #expect(ApprovalTexts.desktopTarget(DesktopTargets.Shown(name: "Ana Lee", service: false)) == iso("Ana Lee"), "unique: no date")
        let blocking = HeldShow.desktopConnection(remove: false, target: t, note: nil)
        #expect(ApprovalTexts.title(a, held: blocking) == "\(iso("Work desktop")) wants to block \(named)")
        #expect(ApprovalTexts.body(a, name: nil, held: blocking) == "Blocking ends your connection with \(named). They can't connect with you again until you unblock them.")
    }

    @Test func aResolvedBlockOrRemovalOffersApproveAndAnUnresolvedOneOnlyDeny() {
        let cs = [person("c1", "Ana", "Lee")]
        #expect(state(block(note: "spam"), cs).heldShow == .desktopConnection(remove: false, target: DesktopTargets.Shown(name: "Ana Lee", service: false), note: "spam"))
        #expect(state(block(), cs).canApprove() && state(remove(), cs).canApprove())
        #expect(state(block(), cs, itemsRead: .reading).canApprove() && state(block(), cs, itemsRead: .failed).canApprove(), "it names no item")
        for (name, s) in [("not listed", state(block("c9"), cs)), ("blocked", state(block(), [person("c1", "Ana", "Lee", state: .blocked)])), ("same day", state(block(), [person("c1", "Ana", "Lee", at: day), person("c2", "Ana", "Lee", at: day)])), ("no list", state(remove(), []))] {
            #expect(s.heldShow == .desktop && !s.canApprove(), Comment(rawValue: name))
        }
        #expect(!state(.desktopStepUp, cs).canApprove())
    }

    @Test func theNoteIsCleanedAndAnEmptyOneShowsNoBox() {
        let cs = [person("c1", "Ana", "Lee")]
        #expect(state(block(note: "\u{202E}spam\nline two\u{200B}"), cs).heldShow == .desktopConnection(remove: false, target: DesktopTargets.Shown(name: "Ana Lee", service: false), note: "spam\nline two"), "cleaned, lines kept")
        #expect(state(block(note: " \u{200B} "), cs).heldShow == .desktopConnection(remove: false, target: DesktopTargets.Shown(name: "Ana Lee", service: false), note: nil))
        let r = request(block())
        let target = DesktopTargets.Shown(name: "Ana Lee", service: false)
        let none = HeldFacts(request: r, show: .desktopConnection(remove: false, target: target, note: nil), now: Date())
        let one = HeldFacts(request: r, show: .desktopConnection(remove: false, target: target, note: "spam"), now: Date())
        let two = HeldFacts(request: r, show: .desktopConnection(remove: false, target: target, note: "spam\nagain"), now: Date())
        #expect(height(one) > height(none) && height(two) > height(one), "the label and box only with a note; its lines kept")
        let parts = HeldFacts.desktopNoteParts(r, "spam\nline two")
        #expect(parts.label == "Note from \(iso("Work desktop")):" && parts.box == "\(iso("spam"))\n\(iso("line two"))", "the label, then the box; each line isolated")
    }

    @Test func aServiceCarriesItsLabelBesideItsName() {
        let r = request(remove())
        let person = HeldFacts(request: r, show: .desktopConnection(remove: true, target: DesktopTargets.Shown(name: "Acme Bank", service: false), note: nil), now: Date())
        let service = HeldFacts(request: r, show: .desktopConnection(remove: true, target: DesktopTargets.Shown(name: "Acme Bank", service: true), note: nil), now: Date())
        #expect(height(service) > height(person), "the service line under the title")
        #expect(state(remove(), [self.person("c1", "Acme", "Bank", service: true)]).heldShow == .desktopConnection(remove: true, target: DesktopTargets.Shown(name: "Acme Bank", service: true), note: nil))
    }

    @Test func theScreenTheRowAndEachAnswerRender() {
        let cs = [person("c1", "Ana", "Lee"), person("c2", "Acme", "Bank", service: true)]
        for h in [block(note: "spam"), remove(), block("c2"), remove("c9"), HeldApproval.desktopStepUp] {
            #expect(height(ApprovalDetailScreen(state: state(h, cs), actions: DecisionActions())) > 0)
        }
        for o in [DeviceOutcome.approved(result: "ok"), .approved(result: "not_found"), .approved(result: "exists"), .approved(result: "limit"), .approved(result: "bad_request"), .noLongerWaiting, .denied] {
            var s = state(block(), cs)
            s.outcome = o
            #expect(height(ApprovalDetailScreen(state: s, actions: DecisionActions())) > 0, "\(o)")
        }
        var list = ApprovalsState()
        list.connections = Dictionary(uniqueKeysWithValues: cs.map { ($0.id, $0) })
        list.connectionList = cs
        list.approvals = [.device(request(remove("c2")))]
        let shown = list.heldShow(list.approvals[0])
        #expect(shown == .desktopConnection(remove: true, target: DesktopTargets.Shown(name: "Acme Bank", service: true), note: nil))
        let row = ApprovalRow(approval: list.approvals[0], name: nil, held: shown, onOpen: { _ in })
        let plain = ApprovalRow(approval: list.approvals[0], name: nil, held: .desktop, onOpen: { _ in })
        #expect(height(row) > height(plain), "a service's row carries its line")
    }

    @Test func aServicesNamesakeDateComesBeforeItsLabel() {
        let utc = TimeZone(identifier: "UTC")!
        let t = DesktopTargets.Shown(name: "Acme Bank", service: true, connectedOn: day)
        let date = day.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, timeZone: utc))
        // The line is the name with its date, then the label (``DesktopServiceLine``).
        #expect(ApprovalTexts.desktopTarget(t, zone: utc) == "\(iso("Acme Bank")) (connected \(date))")
        let cs = [person("c1", "Acme", "Bank", at: day, service: true), person("c2", "Acme", "Bank", at: day.addingTimeInterval(-86_400 * 40))]
        #expect(state(remove(), cs).heldShow == .desktopConnection(remove: true, target: t, note: nil))
    }

    /// A service with account names and a different display name is shown by its account names, not by the display name.
    @Test func aServiceWithAccountNamesIsShownByThemNotItsDisplayName() {
        var c = person("c1", "Ana", "Lee", service: true)
        c.name = "Acme Corp"
        #expect(state(remove(), [c]).heldShow == .desktopConnection(remove: true, target: DesktopTargets.Shown(name: "Ana Lee", service: true), note: nil))
        // Without account names it is shown by its display name.
        var named = person("c1", "", "", service: true)
        named.name = "Acme Corp"
        #expect(state(remove(), [named]).heldShow == .desktopConnection(remove: true, target: DesktopTargets.Shown(name: "Acme Corp", service: true), note: nil))
    }

    /// A person and a name-only service with one shown name are two namesakes: each row names its connection's day, and only the
    /// service's carries the "Service" line; with no day to tell them apart, neither is approvable.
    @Test func aPersonAndAServiceOfTheSameNameAreToldApart() {
        let other = day.addingTimeInterval(-86_400 * 40)
        var service = person("c2", "", "", at: other, service: true)
        service.name = "Acme Bank"
        let cs = [person("c1", "Acme", "Bank", at: day), service]
        let p = DesktopTargets.Shown(name: "Acme Bank", service: false, connectedOn: day)
        let s = DesktopTargets.Shown(name: "Acme Bank", service: true, connectedOn: other)
        #expect(state(remove("c1"), cs).heldShow == .desktopConnection(remove: true, target: p, note: nil))
        #expect(state(remove("c2"), cs).heldShow == .desktopConnection(remove: true, target: s, note: nil))
        let (pShow, sShow) = (HeldShow.desktopConnection(remove: true, target: p, note: nil), HeldShow.desktopConnection(remove: true, target: s, note: nil))
        let a = PendingApproval.device(request(remove()))
        let (pTitle, sTitle) = (ApprovalTexts.title(a, held: pShow), ApprovalTexts.title(a, held: sShow))
        #expect(pTitle != sTitle && pTitle.contains(ApprovalTexts.desktopTarget(p)) && sTitle.contains(ApprovalTexts.desktopTarget(s)), "each title names its own day")
        #expect(pTitle.contains("(connected ") && sTitle.contains("(connected "))
        let r = request(remove())
        let personTexts = Self.texts(of: HeldFacts(request: r, show: pShow, now: Date()).body)
        let serviceTexts = Self.texts(of: HeldFacts(request: r, show: sShow, now: Date()).body)
        #expect(Self.inOrder([ApprovalTexts.desktopTarget(s), "Service"], in: serviceTexts), "only the service's carries its line: \(serviceTexts)")
        #expect(!personTexts.isEmpty && !personTexts.contains("Service"), "\(personTexts)")
        var sameDay = service
        sameDay.createdAt = day
        let sameDays = [person("c1", "Acme", "Bank", at: day), sameDay]
        for id in ["c1", "c2"] {
            let s = state(remove(id), sameDays)
            #expect(s.heldShow == .desktop && !s.canApprove(), "the same day: deny only, for the person and for the service (\(id))")
        }
    }

    /// The service line read by its text: the name, any "(connected <date>)", then "Service", in that order.
    @Test func theServiceLineReadsNameThenDateThenService() {
        for on in [Date?.none, day] {
            let t = DesktopTargets.Shown(name: "Acme Bank", service: true, connectedOn: on)
            let texts = Self.texts(of: DesktopServiceLine(target: t).body)
            #expect(texts == [ApprovalTexts.desktopTarget(t), "Service"], "\(on == nil ? "no namesake" : "a namesake")")
            #expect(texts.first?.hasPrefix(iso("Acme Bank")) == true && (texts.first?.contains("(connected ") == (on != nil)))
        }
    }

    /// The Service line where the screen uses it: the service's name, then "Service", in the facts of its held request.
    @Test func theFactsOfAServicesRequestCarryItsLineInOrder() {
        for on in [Date?.none, day] {
            let t = DesktopTargets.Shown(name: "Acme Bank", service: true, connectedOn: on)
            let texts = Self.texts(of: HeldFacts(request: request(remove()), show: .desktopConnection(remove: true, target: t, note: nil), now: Date()).body)
            #expect(Self.inOrder([ApprovalTexts.desktopTarget(t), "Service"], in: texts), "\(texts)")
        }
    }

    /// The list row's Service line property: a service's, name then "Service"; a person's and a plain desktop's, none. That the
    /// row's body shows it is pinned by the row's height in `theScreenTheRowAndEachAnswerRender`.
    @Test func theListRowCarriesTheServiceLineInOrderAndOnlyForAService() {
        let a = PendingApproval.device(request(remove()))
        for on in [Date?.none, day] {
            let t = DesktopTargets.Shown(name: "Acme Bank", service: true, connectedOn: on)
            let row = ApprovalRow(approval: a, name: nil, held: .desktopConnection(remove: true, target: t, note: nil), onOpen: { _ in })
            let texts = Self.texts(of: row.serviceLine)
            #expect(Self.inOrder([ApprovalTexts.desktopTarget(t), "Service"], in: texts), "\(texts)")
        }
        let p = DesktopTargets.Shown(name: "Acme Bank", service: false, connectedOn: day)
        for held in [HeldShow.desktopConnection(remove: true, target: p, note: nil), .desktop] {
            #expect(Self.texts(of: ApprovalRow(approval: a, name: nil, held: held, onOpen: { _ in }).serviceLine).isEmpty, "\(held)")
        }
    }

    /// Whether [want] occurs in [texts] in order (other texts may lie between).
    private static func inOrder(_ want: [String], in texts: [String]) -> Bool {
        var rest = want[...]
        for t in texts where t == rest.first { rest = rest.dropFirst() }
        return rest.isEmpty
    }

    /// The strings of the `Text`s of a view, in order, read through the view's structure: the `body` of each view that has one,
    /// and the content of built-in views and of modifiers. It reads verbatim `String` text only: a `LocalizedStringKey` or a
    /// concatenated `Text` would not read correctly, and a change in SwiftUI's layout fails loudly (nothing read) rather than passing.
    private static func texts(of view: Any, depth: Int = 0) -> [String] {
        guard depth < depthCap else {
            Issue.record("texts(of:) depth cap (\(depthCap)) reached at \(type(of: view))")
            return []
        }
        if view is Text { return firstString(in: view).map { [$0] } ?? [] }
        // A shape holds no text, and its body holds the shape again, so stop at any shape; the names catch SwiftUI's own shape
        // views as well.
        if view is any Shape { return [] }
        let name = String(describing: type(of: view))
        if shapeNames.contains(where: name.hasPrefix) { return [] }
        if let v = view as? any View, let body = bodyOf(v) { return texts(of: body, depth: depth + 1) }
        return Mirror(reflecting: view).children.flatMap { texts(of: $0.value, depth: depth + 1) }
    }

    private static let depthCap = 60
    private static let shapeNames = ["_ShapeView", "_StrokedShape", "_FilledShape", "StrokeShapeView", "FillShapeView"]

    /// The view's `body`; nil for a built-in view (its `Body` is `Never`), whose structure is read by reflection.
    private static func bodyOf<V: View>(_ v: V) -> Any? { V.Body.self == Never.self ? nil : v.body }

    private static func firstString(in value: Any, depth: Int = 0) -> String? {
        if let s = value as? String { return s }
        guard depth < 8 else { return nil }
        return Mirror(reflecting: value).children.lazy.compactMap { firstString(in: $0.value, depth: depth + 1) }.first
    }

    @Test func eachRowOnAStaleAndAServiceConnection() {
        for c in [person("c1", "Ana", "Lee", state: .stale), person("c1", "Acme", "Bank", service: true)] {
            for h in [block(note: "n"), remove()] {
                #expect(state(h, [c]).canApprove(), "\(c.state) \(c.isService)")
            }
        }
    }

    @Test func theListAndTheScreenReadTheSameConnectionList() {
        // A malformed list with the same id twice: the row names it as the screen does.
        let cs = [person("c1", "Ana", "Lee", state: .blocked), person("c1", "Ana", "Lee")]
        var list = ApprovalsState()
        list.connections = Dictionary(cs.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        list.connectionList = cs
        list.approvals = [.device(request(block()))]
        #expect(list.heldShow(list.approvals[0]) == state(block(), cs).heldShow)
    }

    @Test func theAnswersReadAsTheVaultsOwn() {
        let who = iso("Work desktop")
        for r in ["not_found", "exists", "limit", "bad_request"] {
            #expect(ApprovalTexts.outcome(.approved(result: r), who: who) == "Approved, but your vault answered: \(iso(r)).", Comment(rawValue: r))
        }
        #expect(ApprovalTexts.outcome(.noLongerWaiting, who: who) == "This request is no longer waiting.")
    }
}
// swiftlint:enable line_length
#endif
