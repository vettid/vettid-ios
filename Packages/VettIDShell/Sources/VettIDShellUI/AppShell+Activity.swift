#if os(iOS)
import SwiftUI
import VettIDApprovals
import VettIDApprovalsUI
import VettIDData
import VettIDHistory
import VettIDHistoryUI
import VettIDItems
import VettIDNotifications
import VettIDNotificationsUI
import VettIDShell

/// The Notifications screens (from the bell), one approval's decision (from Approvals or a feed item), a History entry and
/// a connection's History: vettid-android's `notificationsDestination`, `approvalsDestination` and `historyDestination`.
extension AppShell {
    @ViewBuilder func activityDetail(_ route: ShellRoute) -> some View {
        switch route {
        case .notifications(let archived):
            if let feed {
                NotificationsRoute(
                    feed: feed, connections: connections, approvals: approvals, items: items, votes: votes, history: history,
                    archived: archived, host: notificationsHost
                )
            }
        case .approval(let key, let swapped, let afterCover, _):
            if let approvals {
                ApprovalDetailRoute(
                    key, swapped: swapped, afterCover: afterCover, approvals: approvals, connections: connections, items: items,
                    host: approvalsHost(closing: route)
                )
                // The member saw this request: its ask is no longer due its in-app banner.
                .onAppear { arrivals?.opened(key, gates: currentArrivalGates) }
            }
        case .historyEntry(let seq):
            if let history {
                HistoryEntryRoute(seq, history: history, connections: connections, items: items, votes: votes, host: historyHost)
            }
        case .connectionHistory(let id):
            if let history, let historyExport {
                HistoryRoute(
                    history: history, export: historyExport, connections: connections, ownerChecks: ownerChecks, items: items,
                    votes: votes, connectionID: id, chrome: nil, host: historyHost
                )
            }
        default:
            EmptyView()
        }
    }

    /// Where the Notifications screens go (vettid-android `NotificationsHost`): back, the Archived view, an item's target.
    var notificationsHost: NotificationsHost {
        let model = model
        var h = NotificationsHost()
        h.onBack = { model.pop() }
        h.onOpenArchived = { model.openNotifications(archived: true) }
        h.onOpen = { model.openFeedTarget($0) }
        return h
    }

    /// Where the History screens go (vettid-android `HistoryHost`): an entry over the list, back, the entry's connection,
    /// the credential alarm and the daily check (the export's refusals), and an item entry's item.
    var historyHost: HistoryHost {
        let model = model
        var h = HistoryHost()
        h.onOpenEntry = { model.openHistoryEntry($0) }
        h.onBack = { model.pop() }
        h.onOpenConnection = { model.push(.connection($0)) }
        h.onOpenAlarm = { model.push(.alarm) }
        h.onOwnerCheck = { model.ownerCheck(holdOff: false) }
        if items != nil { h.onOpenItem = { model.openItem($0) } }
        return h
    }

    /// Where the Approvals screens go: a decision over the current screen, and back.
    var approvalsHost: ApprovalsHost { approvalsHost(closing: nil) }

    /// [closing]: a request's own route, which its screen removes from the path when its request is answered, whatever screen is
    /// in front by then (Back stays a plain pop).
    func approvalsHost(closing route: ShellRoute?) -> ApprovalsHost {
        let model = model
        var h = ApprovalsHost()
        h.onOpen = { model.push(.approval($0)) }
        h.onBack = { model.pop() }
        if let route {
            h.onClose = { model.close(route) }
            if case .approval(let key, _, _, _) = route {
                h.revealed = { model.revealed[key, default: 0] }
                h.revealedBase = { model.revealedBase[key, default: 0] }
            }
        }
        return h
    }
}
#endif
