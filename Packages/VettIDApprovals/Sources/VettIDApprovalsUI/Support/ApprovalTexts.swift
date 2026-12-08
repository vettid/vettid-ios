import Foundation
import VettIDApprovals
import VettIDData

/// What the Approvals screens say about a request, from its kind and fields, in vettid-android's words
/// (`ApprovalsScreen.kt`'s `titleOf`, `whoOf`, `summaryOf`, `bodyOf`, `approveLabel`). [name] is the requesting
/// connection's "First Last" when there is one. Kept free of SwiftUI so that the tests read them on any platform.
enum ApprovalTexts {
    /// The kind of request, as a row title; a challenge with a purpose (§10.4, 0.65.0) names [name] in it.
    static func title(_ a: PendingApproval, name: String? = nil) -> String {
        switch a {
        case .authentication(let x) where x.purpose == .signin:
            ApprovalsStrings.authSigninTitle(AccountNames.isolateOrNull(name) ?? ApprovalsStrings.aConnectionInline)
        case .authentication(let x) where x.purpose == .approval:
            ApprovalsStrings.authApprovalTitle(AccountNames.isolateOrNull(name) ?? ApprovalsStrings.aConnection)
        case .connection(.incoming(let r)): r.remote ? ApprovalsStrings.typeConnectionRemote : ApprovalsStrings.typeConnection
        case .connection(.outgoing): ApprovalsStrings.typeOutgoing
        case .authentication: ApprovalsStrings.typeAuthentication
        case .grant: ApprovalsStrings.typeGrant
        case .critical: ApprovalsStrings.typeCritical
        case .share: ApprovalsStrings.typeShare
        case .device(let d) where DeviceAsks.isSession(d): ApprovalsStrings.sessionTitle(deviceSentenceStart(a))
        case .device: ApprovalsStrings.typeDevice
        }
    }

    /// Who asks: the request's name, the connection, the device, or an agent; received names cleaned (§10.8).
    static func who(_ a: PendingApproval, name: String?) -> String? {
        switch a {
        case .connection(let r): AccountNames.cleaned(r.name) ?? ApprovalsStrings.nameNotShared
        case .device(let d): AccountNames.cleaned(d.deviceName) ?? deviceKind(d)
        case .share(let s): name ?? (s.subjectAgentID != nil ? ApprovalsStrings.anAgent : nil)
        default: name ?? ApprovalsStrings.aConnection
        }
    }

    /// The row's second part: the safety code and where the request stands, the count of items, the critical item.
    static func summary(_ a: PendingApproval) -> String? {
        switch a {
        case .connection(.incoming(let r)) where r.state == .approved: ApprovalsStrings.summaryWaitingPeer(r.sas)
        case .connection(.incoming(let r)): ApprovalsStrings.summarySas(r.sas)
        case .connection(.outgoing(let r)):
            r.sas.map { r.state == .approved ? ApprovalsStrings.summaryWaitingPeer($0) : ApprovalsStrings.summarySas($0) }
                ?? ApprovalsStrings.summaryHandshake
        case .authentication(let x): x.context.flatMap(AccountNames.firstLineIsolated)
        case .grant(let g): ApprovalsStrings.summaryItems(g.entries.count)
        case .critical(let c): criticalItem(c)
        case .share(let s): ApprovalsStrings.summaryItems(s.items.count)
        case .device(let d): d.requestType.flatMap(AccountNames.firstLineIsolated)
        }
    }

    /// The row's second line: who and the summary, joined, each bidi-isolated (§10.8) since either can come from the
    /// other side. A summary of received text (a context's first line that shows something, a critical item, a device's
    /// request, §10.8 step 6) is isolated by ``summary(_:)`` itself.
    static func supporting(_ a: PendingApproval, name: String?) -> String {
        let received: Bool = switch a {
        case .authentication, .critical, .device: true
        default: false
        }
        let rest = received ? summary(a) : summary(a).flatMap { AccountNames.isolateOrNull($0) }
        return [who(a, name: name).flatMap { AccountNames.isolateOrNull($0) }, rest].compactMap { $0 }.joined(separator: " · ")
    }

    /// "item · field", each cleaned and isolated; nil when neither shows anything (§10.8 step 4: left out with its label).
    static func criticalItem(_ c: CriticalUse) -> String? {
        let parts = [AccountNames.isolateOrNull(c.itemName), AccountNames.isolateOrNull(c.fieldLabel)].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// The device's name and role, or "?" (VAULT-MESSAGING 0.76.0 §10.8 step 4). With a name: "name · role". Without one:
    /// its kind once ("A desktop"), never "a desktop · desktop".
    static func deviceLine(_ d: DeviceRequest) -> String {
        let line: String
        if let named = AccountNames.isolateOrNull(d.deviceName) {
            line = [named, AccountNames.isolateOrNull(d.role)].compactMap { $0 }.joined(separator: " · ")
        } else {
            line = deviceKind(d) ?? AccountNames.isolateOrNull(d.role) ?? ""
        }
        return line.isEmpty ? "?" : line
    }

    /// The device of a request starting a sentence: its name, else "A desktop" or "An agent" (§10.8 step 4, 0.78.0).
    static func deviceSentenceStart(_ a: PendingApproval?) -> String {
        guard case .device(let d)? = a else { return ApprovalsStrings.aDesktop }
        let agent = AccountNames.cleaned(d.role)?.lowercased() == "agent"
        return AccountNames.isolateOrNull(d.deviceName) ?? (agent ? ApprovalsStrings.anAgent : ApprovalsStrings.aDesktop)
    }

    /// The device of a request inside a sentence: its name, else "a desktop" or "an agent" (§10.8).
    static func deviceSentenceInline(_ a: PendingApproval?) -> String {
        guard case .device(let d)? = a else { return ApprovalsStrings.aDesktopInline }
        let agent = AccountNames.cleaned(d.role)?.lowercased() == "agent"
        return AccountNames.isolateOrNull(d.deviceName) ?? (agent ? ApprovalsStrings.anAgentInline : ApprovalsStrings.aDesktopInline)
    }

    /// The kind of a desktop or agent request ("A desktop", "An agent"), or nil for a kind this app does not name (§10.8
    /// step 4).
    static func deviceKind(_ d: DeviceRequest) -> String? {
        switch AccountNames.cleaned(d.role)?.lowercased() {
        case "agent": ApprovalsStrings.anAgent
        case "desktop": ApprovalsStrings.aDesktop
        default: nil
        }
    }

    /// The title of [a]; an agent's held request, with what it shows, is ``heldTitle(_:_:)``.
    static func title(_ a: PendingApproval, name: String? = nil, held: HeldShow?) -> String {
        if case .device = a, let held { return heldTitle(a, held) }
        return title(a, name: name)
    }

    /// The decision screen's body; an agent's held request, with what it shows, is ``heldBody(_:)``.
    static func body(_ a: PendingApproval, name: String?, held: HeldShow?) -> String? {
        if case .device = a, let held { return heldBody(held) }
        return body(a, name: name)
    }

    /// An agent's held request's title (the row's and the screen's), AA5: what it asks, with the item from the member's list.
    static func heldTitle(_ a: PendingApproval, _ show: HeldShow) -> String {
        let who = deviceSentenceStart(a)
        switch show {
        case .use(let item, _, _, _): return ApprovalsStrings.heldUseTitle(who, AccountNames.isolate(item))
        case .get(let item, _): return ApprovalsStrings.heldGetTitle(who, AccountNames.isolate(item))
        case .catalog: return ApprovalsStrings.heldCatalogTitle(who)
        case .run(_, let item, _): return ApprovalsStrings.runTitle(who, AccountNames.isolate(item))
        case .proxy(let p, let item, _):
            let host = ShownString.inline(p.host, empty: ApprovalsStrings.stringEmpty)
            return ApprovalsStrings.proxyTitle(who, AccountNames.isolate(item), host, WayRows.length(p.seconds))
        case .noItem(let use, let loading):
            let item = loading ? ApprovalsStrings.loading : ApprovalsStrings.heldNoItem
            return use ? ApprovalsStrings.heldUseTitle(who, item) : ApprovalsStrings.heldGetTitle(who, item)
        case .desktopConnection(let remove, let target, _):
            let named = desktopTarget(target)
            return remove ? ApprovalsStrings.desktopRemoveTitle(who, named) : ApprovalsStrings.desktopBlockTitle(who, named)
        // What it is about cannot be named (the item list could not be read): said without an item.
        case .desktop, .other, .itemsUnread: return ApprovalsStrings.heldOtherTitle(who)
        }
    }

    /// An agent's held request's body on its screen; none for a reveal, whose lines follow (``HeldFacts``).
    static func heldBody(_ show: HeldShow) -> String? {
        switch show {
        case .use(_, let field, _, _): ApprovalsStrings.heldUseBody(AccountNames.isolate(field))
        // Shown on AA8's own screen.
        case .get, .run, .proxy: nil
        case .catalog: ApprovalsStrings.heldCatalogBody
        case .noItem(_, let loading): loading ? ApprovalsStrings.loading : ApprovalsStrings.heldNoItemBody
        case .itemsUnread: ApprovalsStrings.heldItemsUnreadBody
        case .desktopConnection(true, let target, _): ApprovalsStrings.desktopRemoveBody(desktopTarget(target))
        case .desktopConnection(false, let target, _): ApprovalsStrings.desktopBlockBody(desktopTarget(target))
        case .desktop: ApprovalsStrings.heldDesktopBody
        case .other: ApprovalsStrings.heldOtherBody
        }
    }

    /// The label above a desktop's note (ANDROID-PLAN 0.1.146): "Note from <name>:", the desktop's name isolated (else "A
    /// desktop").
    static func desktopNoteLabel(_ d: DeviceRequest) -> String { ApprovalsStrings.desktopNoteFrom(deviceSentenceStart(.device(d))) }

    /// The connection a desktop's block or removal names, isolated, with (ANDROID-PLAN 0.1.146) "(connected <date>)" after it
    /// when a namesake is listed: the day in [zone], in the medium date format with its year (`.abbreviated`, "Nov 26, 2026").
    static func desktopTarget(_ t: DesktopTargets.Shown, zone: TimeZone = .current) -> String {
        let name = AccountNames.isolate(t.name)
        guard let on = t.connectedOn else { return name }
        return ApprovalsStrings.desktopNamesake(name, on.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, timeZone: zone)))
    }

    /// The kind of device: Agent, Desktop, else Device.
    static func kindWord(_ d: DeviceRequest) -> String {
        switch AccountNames.cleaned(d.role)?.lowercased() {
        case "agent": ApprovalsStrings.kindAgent
        case "desktop": ApprovalsStrings.kindDesktop
        default: ApprovalsStrings.kindDevice
        }
    }

    /// "Waiting for 8 more minutes" (to [exp], whole minutes); nil without an `exp`.
    static func waitingText(_ exp: Date?, now: Date) -> String? {
        guard let exp else { return nil }
        let minutes = max(0, Int(exp.timeIntervalSince(now) / 60))
        return minutes <= 0 ? ApprovalsStrings.waitingLess : ApprovalsStrings.waitingMinutes(minutes)
    }

    /// A held request's row line: "Agent · Waiting for 4 more minutes".
    static func heldSupporting(_ d: DeviceRequest, now: Date) -> String {
        [kindWord(d), waitingText(d.exp, now: now)].compactMap { $0 }.joined(separator: " · ")
    }

    /// An access-session request's length as the choices say it ("15 minutes", "1 hour", "90 minutes"): a whole number of
    /// hours in hours, else in minutes, at least one (``DeviceAsks/label(_:)``).
    static func sessionLength(_ seconds: Int) -> String {
        switch DeviceAsks.label(seconds) {
        case .hours(let h): ApprovalsStrings.durationHours(h)
        case .minutes(let m): ApprovalsStrings.durationMinutes(m)
        }
    }

    /// A session request's row line: "Agent · for 1 hour · Waiting for 8 more minutes".
    static func sessionSupporting(_ d: DeviceRequest, now: Date) -> String {
        let kind = kindWord(d)
        // The length the choice preselects, so the row and the screen agree; a request under a minute reads "1 minute". One over
        // the longest choice says no length, as the screen preselects a standard one instead.
        let first = d.seconds.flatMap { DeviceAsks.rowLength($0) }.map { ApprovalsStrings.sessionFor(kind, sessionLength($0)) } ?? kind
        return [first, waitingText(d.exp, now: now)].compactMap { $0 }.joined(separator: " · ")
    }

    /// When the access allowed ends: the time of day on the same day as [now] in [calendar], else the date and time.
    static func untilText(_ until: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        if calendar.isDate(until, inSameDayAs: now) {
            return until.formatted(Date.FormatStyle(date: .omitted, time: .shortened, timeZone: calendar.timeZone))
        }
        return until.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, timeZone: calendar.timeZone))
    }

    /// Why a run with a `cwd` is Deny only for now (``CwdCheck``): its rule is being read, could not be read, or does not allow it
    /// (the item's settings carry folders, which this version does not show: the line for what it cannot show).
    static func cwdLine(_ check: CwdCheck) -> String? {
        switch check {
        case .checking: ApprovalsStrings.runCwdChecking
        case .failed: ApprovalsStrings.runCwdUnchecked
        case .notAllowed: ApprovalsStrings.heldOtherBody
        }
    }

    /// How a decision on a held request ended, as the screen says it (AA5 "Answers to `approval.decide`", AA8 "Refused or expired").
    static func outcome(_ o: DeviceOutcome, who: String, now: Date = Date(), calendar: Calendar = .current) -> String {
        switch o {
        case .allowed(let until?): return ApprovalsStrings.sessionAllowed(untilText(until, now: now, calendar: calendar))
        case .allowed(nil): return ApprovalsStrings.sessionAllowedPlain
        case .denied: return ApprovalsStrings.heldDenied
        case .noLongerWaiting: return ApprovalsStrings.noLongerWaiting
        // Not "Approved": the new approval is a new decision, to be opened anew (AA8 "Referred again").
        case .referred: return ApprovalsStrings.wayReferred
        case .approved(let result, let way, _, _):
            if let way { return wayResult(result, run: way == .run, who: who) }
            return approved(result, who: who)
        }
    }

    private static func approved(_ result: String?, who: String) -> String {
        switch result {
        // The vault did not say whether it was done: not "Approved".
        case nil: ApprovalsStrings.heldNoResult
        case "ok": ApprovalsStrings.heldApproved
        // `{result: "not_found"}` is an answer like the others ("Approved, but your vault answered: not_found."); only the error
        // `not_found` is "no longer waiting" (AA5 "Answers to `approval.decide`"). A run's and a proxy's have their own (AA8).
        case "forbidden": ApprovalsStrings.heldForbidden(who)
        case "session_required", "denied": ApprovalsStrings.heldSessionEnded(who)
        case "way_not_allowed": ApprovalsStrings.heldWayNotAllowed
        case let code?: otherResult(code)
        }
    }

    /// AA8 "Refused or expired": a run's or a proxy's answer; the codes AA5 has keep its texts.
    private static func wayResult(_ result: String?, run: Bool, who: String) -> String {
        switch result {
        case nil: ApprovalsStrings.heldNoResult
        case "ok": ApprovalsStrings.wayApproved
        case "not_found": run ? ApprovalsStrings.runNotFound : ApprovalsStrings.proxyNotFound
        case "forbidden": ApprovalsStrings.wayForbidden(who)
        case "program_not_allowed": ApprovalsStrings.runProgramNotAllowed
        case "env_not_allowed": ApprovalsStrings.runEnvNotAllowed
        case "cwd_not_allowed": ApprovalsStrings.runCwdNotAllowed
        case "session_required", "denied": ApprovalsStrings.heldSessionEnded(who)
        case "way_not_allowed": ApprovalsStrings.heldWayNotAllowed
        case let code?: otherResult(code)
        }
    }

    /// "Approved, but your vault answered: <code>.", the code cleaned and cut.
    private static func otherResult(_ code: String) -> String {
        ApprovalsStrings.heldOtherResult(AccountNames.isolateOrNull(AccountNames.cleanedCapped(code, max: 64)) ?? "?")
    }

    /// A challenge's note on its screen: the connection's own words in full (lines kept, isolated, §10.4); without them,
    /// a `signin` or `approval` challenge says no details were given, and one without a purpose shows nothing.
    static func contextNote(_ x: AuthenticationRequest) -> String? {
        x.context.flatMap(AuthContext.isolated) ?? (x.purpose == .absent ? nil : ApprovalsStrings.authNoDetails)
    }

    /// The decision screen's body. An `approval` challenge has none: its title says who asks, and its note follows in full
    /// (chosen; not in the spec). A sign-in with a match code has none either: its code comes first and its warning follows
    /// the note (ANDROID-PLAN 0.1.100).
    static func body(_ a: PendingApproval, name: String?) -> String? {
        let conn = AccountNames.isolateOrNull(name) ?? ApprovalsStrings.aConnection
        switch a {
        case .authentication(let x) where x.purpose == .signin: return x.matchCode == nil ? ApprovalsStrings.authSigninBody : nil
        case .authentication(let x) where x.purpose == .approval: return nil
        case .connection(.incoming(let r)):
            let n = AccountNames.isolateOrNull(r.name) ?? ApprovalsStrings.someone
            return r.remote ? ApprovalsStrings.connectionBodyRemote(n) : ApprovalsStrings.connectionBody(n)
        case .connection(.outgoing(let r)):
            guard r.sas != nil else { return ApprovalsStrings.outgoingWaiting }
            let n = AccountNames.isolateOrNull(r.name) ?? ApprovalsStrings.them
            return r.remote ? ApprovalsStrings.outgoingBodyRemote(n) : ApprovalsStrings.outgoingBody(n)
        case .authentication: return ApprovalsStrings.authBody(conn)
        case .grant: return ApprovalsStrings.grantBody(conn)
        case .critical: return ApprovalsStrings.criticalBody(conn)
        case .share(let s):
            let fallback = s.subjectAgentID != nil ? ApprovalsStrings.anAgentInline : ApprovalsStrings.aConnectionInline
            return ApprovalsStrings.shareBody(AccountNames.isolateOrNull(name) ?? fallback)
        // An access-session request has no body: its title says who asks, and the choices follow (vettid-android).
        case .device(let d): return DeviceAsks.isSession(d) ? nil : ApprovalsStrings.deviceBody
        }
    }

    /// The approve button's label; nil where there is nothing to approve (a request already approved, a device's).
    static func approveLabel(_ a: PendingApproval) -> String? {
        switch a {
        case .connection(.incoming(let r)): r.state == .pending ? ApprovalsStrings.connectionApprove : nil
        case .connection(.outgoing(let r)): r.state == .pending && r.sas != nil ? ApprovalsStrings.outgoingApprove : nil
        case .authentication(let x): x.purpose == .absent ? ApprovalsStrings.authApprove : ApprovalsStrings.authPurposeApprove
        case .grant: ApprovalsStrings.grantApprove
        case .critical: ApprovalsStrings.criticalApprove
        case .share: ApprovalsStrings.shareApprove
        case .device(let d): DeviceAsks.isHeld(d) ? ApprovalsStrings.approve : ApprovalsStrings.sessionAllow
        }
    }

    /// The deny button's label: "Not me" for a sign-in (§10.4), which declines it as "Deny" does.
    static func denyLabel(_ a: PendingApproval) -> String {
        switch a {
        case .share: ApprovalsStrings.shareDecline
        case .authentication(let x) where x.purpose == .signin: ApprovalsStrings.authSigninDeny
        default: ApprovalsStrings.deny
        }
    }

    /// A requester's name inside a sentence (bidi-isolated, §10.8), or "them".
    static func them(_ name: String?) -> String { AccountNames.isolateOrNull(name) ?? ApprovalsStrings.them }

    /// A refusal in words: a named limit (§10.1) says which; a password backoff counts down to [retryUntil] at [now].
    static func failure(_ kind: FailureKind, retryUntil: Date?, limit: VaultLimit?, now: Date, timeScale: UInt64 = 1) -> String {
        if kind == .limit, let limit { return limit.message }
        guard kind == .backoff, let retryUntil else { return kind.message(timeScale: timeScale) }
        let left = Int(max(0, retryUntil.timeIntervalSince(now)).rounded(.up))
        return left > 0 ? ApprovalsStrings.backoff(left) : ApprovalsStrings.backoffOver
    }

    /// What a critical-item use came to (§10.13 `status`).
    static func criticalResult(_ status: String, name: String?) -> (title: String, body: String) {
        switch status {
        case "ok": (ApprovalsStrings.criticalDoneTitle, ApprovalsStrings.criticalDoneBody(them(name)))
        case "unsuitable": (ApprovalsStrings.criticalFailedTitle, ApprovalsStrings.criticalUnsuitable)
        default: (ApprovalsStrings.criticalFailedTitle, ApprovalsStrings.criticalUnavailable)
        }
    }

    /// A field kind in the member's words (§10.7 kinds).
    static func kind(_ k: String) -> String { // swiftlint:disable:this cyclomatic_complexity
        switch k {
        case "password": ApprovalsStrings.kindPassword
        case "text": ApprovalsStrings.kindText
        case "multiline": ApprovalsStrings.kindMultiline
        case "number": ApprovalsStrings.kindNumber
        case "date": ApprovalsStrings.kindDate
        case "email": ApprovalsStrings.kindEmail
        case "phone": ApprovalsStrings.kindPhone
        case "url": ApprovalsStrings.kindUrl
        case "otp": ApprovalsStrings.kindOtp
        case "address": ApprovalsStrings.kindAddress
        default: ApprovalsStrings.kindOther
        }
    }

    static func operation(_ op: String) -> String { op == "auth" ? ApprovalsStrings.operationAuth : ApprovalsStrings.operationSign }

    /// A grant entry's line: a category the member answers, a named item, or one missing from the vault.
    static func grantEntry(_ e: GrantEntry) -> String {
        if e.kind == "category" {
            return ApprovalsStrings.grantCategory(AccountNames.isolateOrNull(e.label) ?? AccountNames.isolate(humanize(e.ref)))
        }
        if e.available, let n = AccountNames.isolateOrNull(e.name) { return n }
        return ApprovalsStrings.grantItemMissing(AccountNames.isolateOrNull(e.label) ?? AccountNames.isolate(e.ref))
    }

    /// A category identifier in words: underscores as spaces, the first letter capitalized (chosen; not in the spec: the
    /// categories' names come with the Vault screens, IOS-PLAN §8 I3.1).
    static func humanize(_ id: String) -> String {
        let s = id.replacingOccurrences(of: "_", with: " ")
        return s.prefix(1).uppercased() + s.dropFirst()
    }

    /// One explanation line of a share question's item, in the member's words (§10.12, rules named by their tags); a rule the
    /// question does not know reads "another of your rules".
    static func shareLine(
        _ line: ShareExplanations.Line, in d: ShareDecision, names: [String: RuleNames.Name], who: String, zone: TimeZone = .current
    ) -> String {
        let id: String? = switch line {
        case .asksFirst(let id), .alsoCovered(let id): id
        case .alreadyShared: nil
        }
        let named = id.flatMap { id in d.rules.first { $0.ruleID == id } }.map { ruleNamed($0, names: names, zone: zone) }
            ?? ApprovalsStrings.anotherRule
        switch line {
        case .asksFirst: return ApprovalsStrings.shareAlsoAsks(named)
        case .alsoCovered: return ApprovalsStrings.shareAlso(named)
        case .alreadyShared: return ApprovalsStrings.shareAlready(who)
        }
    }

    /// "your “medical” rule" (§10.12: a rule is named by its tags), told apart when two of the subject read the same.
    static func ruleNamed(_ r: ShareRule, names: [String: RuleNames.Name], zone: TimeZone = .current) -> String {
        let n = names[r.ruleID] ?? RuleNames.Name(text: RuleNames.text(r))
        switch n.qualifier {
        case nil: return ApprovalsStrings.ruleName(n.text)
        case .mode(let m)?: return m == .ask ? ApprovalsStrings.ruleNameAsks(n.text) : ApprovalsStrings.ruleNameAuto(n.text)
        case .ends(let at)?:
            let day = { (d: Date) in d.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, timeZone: zone)) }
            return at.map { ApprovalsStrings.ruleNameUntil(n.text, day($0)) } ?? ApprovalsStrings.ruleNameNoEnd(n.text)
        }
    }

    static let day = 86_400
    /// §10.12: a one-off grant lasts 7 days unless the request says otherwise.
    static let defaultGrantSeconds = 7 * day

    /// The uses offered: the request's (nil), 1, 3, 10, each value once.
    static func usesOptions(requested: Int?) -> [Int?] {
        distinct([nil, 1, 3, 10]) { $0 ?? (requested ?? 1) }
    }

    /// The lifetimes offered: the request's (nil), a day, a week, 30 days, each value once.
    static func expiryOptions(requested: Int?) -> [Int?] {
        distinct([nil, day, 7 * day, 30 * day]) { $0 ?? (requested ?? defaultGrantSeconds) }
    }

    static func usesLabel(_ u: Int?, requested: Int?) -> String { ApprovalsStrings.grantUses(u ?? requested ?? 1) }

    static func expiryLabel(_ x: Int?, requested: Int?) -> String {
        ApprovalsStrings.grantDays(max(1, (x ?? requested ?? defaultGrantSeconds) / day))
    }

    private static func distinct(_ values: [Int?], by key: (Int?) -> Int) -> [Int?] {
        var seen = Set<Int>()
        return values.filter { seen.insert(key($0)).inserted }
    }

    /// "<First>'s requests are paused", or without a name.
    static func pausedTitle(_ c: ConnectionInfo) -> String {
        AccountNames.isolateOrNull(c.displayName).map(ApprovalsStrings.pausedTitle) ?? ApprovalsStrings.pausedTitleUnnamed
    }

    static func removeTitle(_ c: ConnectionInfo) -> String {
        ApprovalsStrings.removeTitle(AccountNames.isolateOrNull(c.displayName) ?? ApprovalsStrings.aConnection)
    }

    /// The other member's decline (0.10.5): the accepter "<name> declined your connection request", the inviter "<name>
    /// declined the connection".
    static func peerDeclined(_ d: PeerDecline) -> String {
        let name = AccountNames.isolateOrNull(d.name) ?? ApprovalsStrings.peerDeclinedSomeone
        return d.outgoing ? ApprovalsStrings.peerDeclinedOutgoing(name) : ApprovalsStrings.peerDeclinedIncoming(name)
    }

    static func batchTitle(asks: Int, name: String?) -> String {
        ApprovalsStrings.batchTitle(AccountNames.isolateOrNull(name) ?? ApprovalsStrings.aConnection, asks)
    }
}
