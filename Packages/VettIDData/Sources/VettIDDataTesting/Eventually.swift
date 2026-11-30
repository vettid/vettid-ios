import Foundation

/// Waits until [condition] holds, polling every 10 ms, at most [within] (20 s by default: a bound only delays a failure, it
/// never makes a passing test slower); returns whether it held. For work that runs on other tasks, where a fixed number of
/// yields can be outrun by a loaded runner. A package's tests may define their own `eventually`, which then wins.
@MainActor
public func eventually(within: Duration = .seconds(20), _ condition: @MainActor () -> Bool) async -> Bool {
    let end = ContinuousClock.now + within
    while !condition() {
        if ContinuousClock.now >= end { return condition() }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return true
}
