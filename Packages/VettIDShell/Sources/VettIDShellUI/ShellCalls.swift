#if os(iOS)
import SwiftUI
import VettIDMessages
import VettIDMessagesUI

/// What the shell asks of the calls (the app's `CallsHost`): whether a connection's page or a conversation shows a Call button
/// now, a tap on it, and a conversation's call history.
public struct ShellCalls {
    public var canCall: @MainActor () -> Bool
    public var call: @MainActor (String) -> Void
    /// (C4) A tap on a Video call button; nil: none.
    public var videoCall: (@MainActor (String) -> Void)?
    /// The calls' availability for a conversation: ready, going on, or not (the default follows [canCall]).
    public var availability: @MainActor () -> ConversationCallAvailability
    /// The calls with a connection (the default has none); nil when they could not be read.
    public var history: @MainActor (String) async -> ConversationCallHistory?
    /// Whether the call screen (or the microphone dialog) is over the app: a screen that counts time in front does not count it.
    public var screenShown: @MainActor () -> Bool

    public init(
        canCall: @escaping @MainActor () -> Bool, call: @escaping @MainActor (String) -> Void,
        videoCall: (@MainActor (String) -> Void)? = nil,
        availability: (@MainActor () -> ConversationCallAvailability)? = nil,
        history: @escaping @MainActor (String) async -> ConversationCallHistory? = { _ in ConversationCallHistory() },
        screenShown: @escaping @MainActor () -> Bool = { false }
    ) {
        self.canCall = canCall
        self.call = call
        self.videoCall = videoCall
        self.availability = availability ?? { canCall() ? .ready : .unavailable }
        self.history = history
        self.screenShown = screenShown
    }

    /// The calls as a conversation uses them.
    var conversation: ConversationCalls {
        ConversationCalls(availability: availability, history: history, call: call, videoCall: videoCall)
    }
}
#endif
