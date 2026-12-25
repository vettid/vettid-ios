#if os(iOS)
import Foundation
import Testing
import VettIDConnections
@testable import VettIDConnectionsUI
import VettIDData

/// The Call button of a connection's page (vettid-android `ConnectionDetailScreen`): shown only when the vault's probe has said it
/// has calls (owner decision), never for a service or a connection that is not active, hidden otherwise.
@MainActor
@Suite struct ConnectionCallButtonTests {
    static func host(canCall: Bool, onCall: (@MainActor (String) -> Void)?) -> ConnectHost {
        var h = ConnectHost()
        h.canCall = { canCall }
        h.onCall = onCall
        return h
    }

    static func actions(_ host: ConnectHost) -> DetailActions {
        ConnectionDetailRoute.actions(nil, connectionID: "c1", hasSharing: false, host: host)
    }

    @Test func theButtonIsHiddenUnlessTheVaultHasCalls() {
        #expect(Self.actions(ConnectHost()).onCall == nil)
        #expect(Self.actions(Self.host(canCall: false, onCall: { _ in })).onCall == nil)
        #expect(Self.actions(Self.host(canCall: true, onCall: nil)).onCall == nil)
        #expect(Self.actions(Self.host(canCall: true, onCall: { _ in })).onCall != nil)
    }

    /// (C4) Video call is there on exactly the terms of Call.
    @Test func theVideoButtonIsShownOnTheTermsOfCall() {
        var voice: [String] = []
        var video: [String] = []
        func host(_ canCall: Bool) -> ConnectHost {
            var h = Self.host(canCall: canCall, onCall: { voice.append($0) })
            h.onVideoCall = { video.append($0) }
            return h
        }
        #expect(Self.actions(host(false)).onVideoCall == nil && Self.actions(host(false)).onCall == nil)
        let shown = Self.actions(host(true))
        #expect(shown.onVideoCall != nil && shown.onCall != nil)
        shown.onVideoCall?()
        #expect(video == ["c1"] && voice.isEmpty)
        #expect(Self.actions(Self.host(canCall: true, onCall: { _ in })).onVideoCall == nil, "a host without the hook has no button")
    }

    @Test func thePillHasVideoCallBesideCallOnTheSameTerms() {
        func labels(_ c: ConnectionInfo, call: Bool, video: Bool) -> [String] {
            var a = DetailActions()
            if call { a.onCall = {} }
            if video { a.onVideoCall = {} }
            a.onMessage = {}
            return ConnectionDetailScreen(state: ConnectionDetailState(connectionID: c.id), actions: a).pill(c).map(\.label)
        }
        var c = ConnectionInfo(id: "c1", name: "", state: .active)
        c.firstName = "Ada"
        let with = labels(c, call: true, video: true)
        #expect(with.firstIndex(of: "Call") == 1 && with.firstIndex(of: "Video call") == 2)
        #expect(!labels(c, call: false, video: true).contains("Video call"))
        c.isService = true
        #expect(!labels(c, call: true, video: true).contains("Video call"))
        c.isService = false
        c.state = .stale
        #expect(!labels(c, call: true, video: true).contains("Video call"))
    }

    @Test func aTapCallsThisConnection() {
        var called: [String] = []
        Self.actions(Self.host(canCall: true, onCall: { called.append($0) })).onCall?()
        #expect(called == ["c1"])
    }

    @Test func thePillHasTheCallButtonAfterMessageOnlyForAnActivePerson() {
        func labels(_ c: ConnectionInfo, call: Bool, messages: Bool = true) -> [String] {
            var a = DetailActions()
            if call { a.onCall = {} }
            if messages { a.onMessage = {} }
            return ConnectionDetailScreen(state: ConnectionDetailState(connectionID: c.id), actions: a).pill(c).map(\.label)
        }
        var c = ConnectionInfo(id: "c1", name: "", state: .active)
        c.firstName = "Ada"
        c.lastName = "Lovelace"
        let with = labels(c, call: true)
        #expect(with.firstIndex(of: "Call") == 1 && with[0].hasPrefix("Message"))
        #expect(!labels(c, call: false).contains("Call"))
        c.isService = true
        #expect(!labels(c, call: true).contains("Call"))
        c.isService = false
        c.state = .stale
        #expect(!labels(c, call: true).contains("Call"))
    }

    /// Out of reach (`stale`), the page still opens the chat, to read it, and offers no call; not for a pending or blocked
    /// connection or a service.
    @Test func outOfReachKeepsTheChatAndNoCall() {
        func labels(_ c: ConnectionInfo) -> [String] {
            var a = DetailActions()
            a.onCall = {}
            a.onVideoCall = {}
            a.onMessage = {}
            return ConnectionDetailScreen(state: ConnectionDetailState(connectionID: c.id), actions: a).pill(c).map(\.label)
        }
        var c = ConnectionInfo(id: "c1", name: "", state: .stale)
        c.firstName = "Ada"
        let stale = labels(c)
        #expect(stale.first?.hasPrefix("Message") == true)
        #expect(!stale.contains("Call") && !stale.contains("Video call"))
        for state in [ConnectionState.pending, .blocked] {
            c.state = state
            #expect(!labels(c).contains { $0.hasPrefix("Message") }, "\(state)")
        }
        c.state = .stale
        c.isService = true
        #expect(!labels(c).contains { $0.hasPrefix("Message") })
    }
}
#endif
