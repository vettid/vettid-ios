import Foundation

/// The in-app banner's times.
extension ArrivalBanner {
    /// How long a banner shows: 10 s (IOS-PLAN §4.12); with VoiceOver or Switch Control running 20 s (chosen; not in the spec).
    /// View is uncovered for all of it only for a single request with no other notification arriving during its banner
    /// (IOS-PLAN 0.1.95 §4.12): another request's system banner may cover it.
    public nonisolated static let shortDuration: Duration = .seconds(10)
    public nonisolated static let assistiveDuration: Duration = .seconds(20)
    /// How long after it appears (or is swapped) the banner takes no tap (chosen; not in the spec: 1 s, as the request screens').
    public nonisolated static let armDelay: Duration = .seconds(1)

    /// How long a notifier read is waited for (chosen; not in the spec).
    nonisolated static let readLimit: Duration = .seconds(3)
    /// How often a presentation over the shell is read again while asks are due (chosen; not in the spec).
    nonisolated static let presentationPoll: Duration = .milliseconds(500)
}
