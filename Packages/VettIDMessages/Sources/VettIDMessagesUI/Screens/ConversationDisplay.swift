#if os(iOS)
import SwiftUI
import VettIDData
import VettIDMessages
import VettIDUI

/// Which rows of the conversation are on the screen (VAULT-MESSAGING 0.101.4 §7.5: what the member has seen is all that a
/// delete of the whole conversation may take). A row of which only an edge shows (less than half of it, or of the list) is not
/// displayed yet. Mirrors vettid-android `LazyListLayoutInfo.displayed`.
enum DisplayedRows {
    /// The keys of the rows whose [frames] (in the scroll view's own space, 0 at its top) show half or more: of the row, or of
    /// the list when the row is taller than it.
    static func keys(_ frames: [String: CGRect], viewport: CGFloat) -> [String] {
        guard viewport > 0 else { return [] }
        return frames.filter { _, f in
            let visible = min(f.maxY, viewport) - max(f.minY, 0)
            return visible > 0 && visible * 2 >= min(f.height, viewport)
        }.map(\.key).sorted() // in a fixed order: a change of the keys alone is what the list reports
    }

    /// The name of the scroll view's coordinate space.
    static let space = "messages_scroll_space"
}

/// The frames of the rows that exist now, by key, in ``DisplayedRows/space``.
struct RowFrames: PreferenceKey {
    static let defaultValue: [String: CGRect] = [:]

    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}

extension View {
    /// Reports this row's frame under [key].
    func reportsFrame(_ key: String) -> some View {
        background(GeometryReader { g in
            Color.clear.preference(key: RowFrames.self, value: [key: g.frame(in: .named(DisplayedRows.space))])
        })
    }
}

/// The chat's ⋯ menu: "Delete conversation".
struct ConversationMenu: View {
    let onDeleteAll: @MainActor () -> Void

    var body: some View {
        Menu {
            Button(MessagesStrings.deleteAll, role: .destructive, action: onDeleteAll)
                .accessibilityIdentifier("conversation_delete")
        } label: {
            VettIDSymbol.moreHoriz.image.frame(width: Spacing.touchTarget, height: Spacing.touchTarget)
        }
        .accessibilityLabel(MessagesStrings.more)
        .accessibilityIdentifier("conversation_more")
    }
}

/// What covers the conversation: the lock, the vault cover or the daily check past its deadline (`app`); the member's own daily
/// check or the call window (`over`).
struct Covers: Equatable {
    var app: Bool
    var over: Bool
}
#endif
