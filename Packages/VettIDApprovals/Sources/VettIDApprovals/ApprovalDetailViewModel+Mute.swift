import Foundation
import VettIDData

// Muting the requesting connection's asks from a withdrawn request's screen (ANDROID-PLAN 0.1.101).
extension ApprovalDetailViewModel {
    /// "Mute requests from …" on a withdrawn request (ANDROID-PLAN 0.1.101), only while it is offered
    /// (``ApprovalDetailState/offersMute(_:)``): a service connection's is confirmed first (superseded sign-ins are routine
    /// for a service), a person's is muted at once.
    public func askMute(_ show: Bool) {
        guard show else { return local.confirmMute = false }
        let s = state
        guard let a = s.approval, s.offersMute(a) else { return }
        if s.connectionIsService { local.confirmMute = true } else { mute() }
    }

    /// Mutes the requesting connection's asks (`connection.asks.mute`, §10.4.1), as its detail does. Its own progress, not
    /// the decision's: the withdrawn notice stays meanwhile.
    public func mute() {
        local.confirmMute = false
        let s = state
        guard let a = s.approval, s.offersMute(a), let id = Self.connectionID(a), let connections, !local.muting else { return }
        local.muting = true
        local.muteError = nil
        work.launch { [weak self] in
            do {
                try await connections.setAsksMuted(id, muted: true)
                self?.local.asksMuted = true
                self?.local.mutedHere = true
            } catch {
                self?.local.muteError = failureKind(error)
            }
            self?.local.muting = false
        }
    }
}
