#if os(iOS)
import SwiftUI
import VettIDData
import VettIDShell

extension AppShell {
    /// A request to open the update screen waits until the open app is shown.
    func openRequestedUpdate() {
        guard let inbox = releaseInbox, inbox.pending else { return }
        inbox.consume()
        if releaseUpdates != nil, model.path.last != .releaseUpdate { model.push(.releaseUpdate) }
    }

    /// An invitation link the app was opened with waits until the open app is shown.
    func openInvite() {
        guard let inbox = inviteInbox, let link = inbox.link else { return }
        inbox.consume()
        if connections != nil, connectionRequests != nil { model.openInvite(link) }
    }
}
#endif
