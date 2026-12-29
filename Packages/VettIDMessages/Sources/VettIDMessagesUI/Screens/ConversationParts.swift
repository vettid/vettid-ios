#if os(iOS)
import SwiftUI
import VettIDData
import VettIDMessages
import VettIDUI

/// The messages by day, oldest at the top, opening at the newest. A new message at the end scrolls to it; an older page
/// added at the top keeps the member's place (VAULT-MESSAGING §10.5.2). Mirrors vettid-android `MessageList`.
struct MessageList: View {
    let state: ConversationState
    let name: String
    let actions: ConversationActions
    @State private var trigger = OlderTrigger()
    /// The end of the list is in view (it opens there).
    @State private var atEnd = true
    /// The height of the scroll view: what a row's frame is measured against.
    @State private var viewport: CGFloat = 0
    @State private var frames: [String: CGRect] = [:]

    static let outOfDateID = "calls_out_of_date_row"
    /// The marker at the very end of the list, below the last row and the "Calls may be out of date." row.
    static let endID = "messages_end"

    /// Where the list scrolls when the stale or held line comes: the end marker, not the last row (the out-of-date row can stand below it).
    static func lineTarget() -> String { endID }

    /// The stale or held line appears (or changes) while the member is at the end: the list gets shorter, so it scrolls to the end
    /// and the newest message's status stays in view; never when the member has scrolled up.
    static func scrollsForLine(was: ReachLine?, now: ReachLine?, atEnd: Bool) -> Bool { now != nil && was != now && atEnd }

    /// "Calls may be out of date." scrolls into view when it comes and the member was at the end; never when they are reading
    /// older rows, nor on a return to the screen with it already up (a change only, as vettid-android).
    static func showsOutOfDate(was: Bool, now: Bool, atEnd: Bool) -> Bool { !was && now && atEnd }

    /// Which end of the list moved: the first message (only an older page changes it) and the last row.
    struct Edges: Equatable {
        var firstMessage: String?
        var last: String?
    }

    /// What a change of the edges does to the scroll position.
    enum Scroll: Equatable {
        case none
        /// Something was added at the end: show it.
        case toEnd(String)
        /// An older page was added at the top: stay at the message that was first.
        case keep(String)
    }

    /// The first message, not the first row: call lines read after the messages (older than the first message, in a fully loaded
    /// conversation) are not an older page and must not move the member's place. The last row: a call added at the end scrolls to
    /// it, like a message.
    private var edges: Edges { Self.edges(state) }

    static func edges(_ state: ConversationState) -> Edges {
        Edges(firstMessage: state.messages.first?.messageID, last: state.rows.last?.id)
    }

    static func scroll(from old: Edges, to new: Edges) -> Scroll {
        if new.last != old.last, let last = new.last { return .toEnd(last) }
        if new.firstMessage != old.firstMessage, let first = old.firstMessage { return .keep(first) }
        return .none
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    if state.olderAvailable { older }
                    if state.callsNotShown { CallsNotShownLine() }
                    ForEach(Self.days(state.rows), id: \.day) { group in
                        DayDivider(MessageTimes.dayLabel(group.day))
                        ForEach(group.rows) { r in row(r).reportsFrame(r.id).id(r.id) }
                    }
                    if state.callsOutOfDate { CallsOutOfDateLine().id(Self.outOfDateID) }
                    // Whether the member is at the end of the list (a lazy stack's rows appear and go as they scroll in and out).
                    Color.clear.frame(height: 1)
                        .id(Self.endID)
                        .onAppear { atEnd = true }
                        .onDisappear { atEnd = false }
                }
                .padding(.vertical, Spacing.s)
            }
            .coordinateSpace(name: DisplayedRows.space)
            .background(GeometryReader { g in Color.clear.onChange(of: g.size.height, initial: true) { _, h in viewport = h } })
            .onPreferenceChange(RowFrames.self) { frames = $0 }
            .onChange(of: DisplayedRows.keys(frames, viewport: viewport), initial: true) { _, keys in
                if !keys.isEmpty { actions.onDisplayed(keys) }
            }
            // A message that was put above one already shown: the chat goes to it, once.
            .onChange(of: state.lookAt) { _, id in
                guard let id else { return }
                withAnimation { proxy.scrollTo(id, anchor: .center) }
                actions.onLookedAt(id)
            }
            .defaultScrollAnchor(.bottom)
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: edges) { old, new in
                switch Self.scroll(from: old, to: new) {
                case .toEnd(let last): withAnimation { proxy.scrollTo(last, anchor: .bottom) }
                case .keep(let first): proxy.scrollTo(first, anchor: .top)
                case .none: break
                }
            }
            .onChange(of: state.reachLine) { was, now in
                if Self.scrollsForLine(was: was, now: now, atEnd: atEnd) {
                    withAnimation { proxy.scrollTo(Self.lineTarget(), anchor: .bottom) }
                }
            }
            .onChange(of: state.callsOutOfDate) { was, now in
                if Self.showsOutOfDate(was: was, now: now, atEnd: atEnd) {
                    withAnimation { proxy.scrollTo(Self.outOfDateID, anchor: .bottom) }
                }
            }
            .task {
                // Armed once the opening has settled at the newest message: a short conversation that shows its top at
                // once does not load by itself (vettid-android arms on the member's first drag).
                try? await Task.sleep(for: .milliseconds(500))
                trigger.settle()
            }
        }
        .accessibilityIdentifier("messages")
    }

    private var older: some View {
        OlderRow(loading: state.loadingOlder, onLoad: actions.onLoadOlder)
            .onAppear { if trigger.appeared() { actions.onLoadOlder() } }
            .onDisappear { trigger.disappeared() }
    }

    /// A call as its line; a photo message as a photo bubble (VAULT-MESSAGING §10.5.1), any other as text.
    @ViewBuilder private func row(_ r: ConversationRow) -> some View {
        switch r {
        case .call(let c): CallEntry(call: c)
        case .message(let m): message(m)
        }
    }

    @ViewBuilder private func message(_ m: MessageInfo) -> some View {
        if m.attachment != nil {
            PhotoBubble(
                message: m, name: name, generation: state.photoGeneration, reach: state.reach, actions: actions.photos,
                onDelete: { actions.onAskDelete(m) }
            )
        } else {
            bubble(m)
        }
    }

    private func bubble(_ m: MessageInfo) -> some View {
        let time = MessageTimes.time(m.sentAt)
        let status = Self.status(m, reach: state.reach)
        return MessageBubble(
            BubbleText.message(m.text),
            outgoing: m.outgoing,
            meta: status.map { "\(time) · \($0)" } ?? time,
            accessibilityLabel: status.map { MessagesStrings.outgoingLabel(AccountNames.cleanedMessage(m.text), time, $0) }
                ?? MessagesStrings.incomingLabel(name, AccountNames.cleanedMessage(m.text), time),
            links: BubbleLinks(name: BubbleText.linkName, open: actions.onLink),
            delete: (label: MessagesStrings.deleteConfirm, action: { actions.onAskDelete(m) })
        )
    }

    /// An outgoing message's state: read, delivered, "Couldn't be delivered", "Not confirmed" (the vault's outcome, or no receipt
    /// on a connection that is `stale` or held) or sent; nil for an incoming one. The rule is ``MessageStatus``.
    static func status(_ m: MessageInfo, reach: ConnectionReach) -> String? {
        guard let s = MessageStatus.of(m, reach: reach) else { return nil }
        switch s {
        case .read: return MessagesStrings.statusRead
        case .delivered: return MessagesStrings.statusDelivered
        case .sent: return MessagesStrings.statusSent
        case .notConfirmed: return MessagesStrings.statusNotConfirmed
        case .notDelivered: return MessagesStrings.statusNotDelivered
        }
    }

    struct Day {
        let day: Date
        var rows: [ConversationRow]
    }

    /// The rows (messages and calls) grouped by their calendar day, in the order each day first appears, the order of the
    /// rows kept within a day (vettid-android's `groupBy`).
    static func days(_ rows: [ConversationRow], calendar: Calendar = .current) -> [Day] {
        var out: [Day] = []
        var index: [Date: Int] = [:]
        for r in rows {
            let d = calendar.startOfDay(for: r.at)
            if let i = index[d] {
                out[i].rows.append(r)
            } else {
                index[d] = out.count
                out.append(Day(day: d, rows: [r]))
            }
        }
        return out
    }
}

/// When reaching the top loads older messages: not while the conversation is opening, nor for a top that was in view
/// from the start; once the top has gone out of view, every return to it loads (one page at a time, the view model's
/// rule).
struct OlderTrigger: Equatable {
    private(set) var settled = false
    private(set) var armed = false
    private(set) var visible = false

    /// The top came into view: whether to load.
    mutating func appeared() -> Bool {
        visible = true
        return armed
    }

    mutating func disappeared() {
        visible = false
        if settled { armed = true }
    }

    /// The opening settled: armed unless the top is in view already.
    mutating func settle() {
        settled = true
        armed = !visible
    }
}

/// The top of a conversation with older messages in the vault: loading, or a button to load them.
struct OlderRow: View {
    @Environment(\.vettIDColors) private var colors
    let loading: Bool
    let onLoad: @MainActor () -> Void

    var body: some View {
        ZStack {
            if loading {
                ProgressView().tint(colors.primary.color).accessibilityLabel(MessagesStrings.loadingOlder)
            } else {
                Button(action: onLoad) {
                    Text(MessagesStrings.loadOlder).vettIDFont(.labelLarge, weight: .semibold).foregroundStyle(colors.primary)
                        .textButtonTarget()
                }
                .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(Spacing.s)
        .accessibilityIdentifier("older")
    }
}

/// A message's text with its tappable links (VAULT-MESSAGING §10.5 "Links", IOS-PLAN §6.8): only the ranges
/// ``MessageLinks`` finds carry a link; everything else, other schemes included, stays plain text.
enum BubbleText {
    /// A link's name for VoiceOver: the host the question shows, lower case and ASCII.
    static func linkName(_ url: URL) -> String { MessageLinks.link(url.absoluteString)?.host ?? "" }

    /// A message's full text for its bubble (VAULT-MESSAGING 0.76.0 §10.8, "more lightly"): cleaned with LRM, RLM and ALM
    /// kept, then each line in its own isolate (FSI … PDI); the links are found in the cleaned text, so a tap opens what the
    /// bubble shows.
    static func message(_ raw: String) -> AttributedString {
        var out = AttributedString()
        let cleaned = AccountNames.cleanedMessage(raw)
        guard !cleaned.isEmpty else { return out }
        for (i, line) in cleaned.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            if i > 0 { out += AttributedString("\n") }
            out += AttributedString("\u{2068}") + attributed(String(line)) + AttributedString("\u{2069}")
        }
        return out
    }

    static func attributed(_ text: String) -> AttributedString {
        var out = AttributedString()
        var cursor = text.startIndex
        for link in MessageLinks.links(in: text) {
            out += AttributedString(String(text[cursor..<link.range.lowerBound]))
            var piece = AttributedString(String(text[link.range]))
            piece.link = link.url
            piece.underlineStyle = .single
            out += piece
            cursor = link.range.upperBound
        }
        out += AttributedString(String(text[cursor...]))
        return out
    }
}
#endif
