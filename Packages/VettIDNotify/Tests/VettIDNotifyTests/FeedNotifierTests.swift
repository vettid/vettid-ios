import Foundation
import Testing
import VettIDData
import VettIDVault
@testable import VettIDNotify
/// Feed items as notifications (ANDROID-PLAN §4 Notification modes 7 and 8). Mirrors the feed part of vettid-android
/// `FeedNotifierTest`.
@MainActor
@Suite struct FeedNotifierTests {
    @MainActor
    final class Posted: NotificationPoster {
        var shown: [String: LocalNotification] = [:]
        var log: [String] = []
        var leftoverSweeps = 0

        /// Whether the center takes each add, and the adds held back until a test lets them answer.
        var takes = true
        var held = false
        var answers: [@MainActor (Bool) -> Void] = []

        func post(_ n: LocalNotification, added: @escaping @MainActor (Bool) -> Void) {
            shown[n.id] = n
            log.append("post:\(n.id)")
            if held { answers.append(added) } else { added(takes) }
        }

        func remove(_ ids: [String]) {
            for id in ids { log.append(shown.removeValue(forKey: id) != nil ? "remove:\(id)" : "gone:\(id)") }
        }

        func removeLeftovers() { leftoverSweeps += 1 }

        /// The extension's delivered notifications by item (arbitrary identifiers, as the system assigns).
        var extensionCopies: [String: String] = [:]
        func removeExtensionCopy(ofItem itemID: String) {
            if let id = extensionCopies.removeValue(forKey: itemID) { log.append("remove:\(id)") }
        }
    }

    @MainActor
    final class World {
        let poster = Posted()
        var previews = NotificationPreviews.names
        var open = true
        var allowed = true
        var active = true
        var namesRead = 0
        var visible: NotifyVisible?
        var names: FeedNames = {
            var sam = ConnectionInfo(id: "c1", name: "", state: .active)
            sam.firstName = "Sam"
            sam.lastName = "Lee"
            return FeedNames(connections: ["c1": sam], items: ["i1": "Passport"])
        }()
        var text: String? = "See you at 6"
        /// The votes list read before a `vote.result` is titled: how often, whether it went through, and how long it takes.
        var votesRead = 0
        var votesFresh = true
        var votesSlow: Duration?
        /// A read held until the test releases it, and how long the notifier waits for a read.
        var votesGated = false
        var votesRelease: CheckedContinuation<Void, Never>?
        var voteWait = Duration.milliseconds(150)
        func releaseVotes() {
            votesRelease?.resume()
            votesRelease = nil
        }
        /// The settings' banners switch, read when the in-app banner asks.
        var bannersOn = true
        lazy var notifier = FeedNotifier(
            poster: poster, previews: { [unowned self] in previews }, open: { [unowned self] in open },
            active: { [unowned self] in active }, visible: { [unowned self] in visible }, allowed: { [unowned self] in allowed },
            names: { [unowned self] in
                namesRead += 1
                return names
            },
            messageText: { [unowned self] _, _ in text },
            refreshVotes: { [unowned self] in await refreshVotes() },
            voteListWait: voteWait,
            canAlert: { [unowned self] in bannersOn },
            alreadyNotified: lookup ? { [unowned self] id in await ledgerAnswer(id) } as @MainActor (String) async -> Bool : nil
        )
        var (notified, lookup, delaysLedger, slowLedger) = (Set<String>(), false, false, Set<String>()) // ledger, asked, slow, slow ones

        func refreshVotes() async -> Bool {
            votesRead += 1
            if votesGated { await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in votesRelease = c } }
            // A read that ignores cancellation (queued behind earlier reads): only the race can hold the cap.
            if let slow = votesSlow {
                await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                    Task {
                        try? await Task.sleep(for: slow)
                        c.resume()
                    }
                }
            }
            return votesFresh
        }
        var items: [FeedItem] = []

        func arrive(_ i: FeedItem) {
            items = items.filter { $0.itemID != i.itemID } + [i]
            notifier.arrived(i)
        }
    }

    private func item(_ id: String, kind: String = "message.received", status: String = "active", count: Int? = nil, ref: String? = "m1")
        -> FeedItem {
        var i = FeedItem(itemID: id, seq: 1, kind: kind, at: "2026-10-09T12:00:00Z", status: status, connectionID: "c1", ref: ref)
        i.count = count
        return i
    }

    @Test func anItemNotifiesInItsCategoryAndGoesWhenReadAnywhere() {
        let w = World()
        w.arrive(item("f1"))
        let n = try? #require(w.poster.shown["f1"])
        #expect(n?.category == .messages)
        #expect(n?.title == "New message from \u{2068}Sam Lee\u{2069}")
        #expect(n?.body == nil, "Names: never the message text")
        #expect(n?.publicTitle == "New activity in VettID")
        #expect(n?.itemID == "f1" && n?.names == true && n?.update == false)
        // Read on another device (a catch-up changed its status).
        w.notifier.itemsChanged([item("f1", status: "read")])
        #expect(w.poster.shown.isEmpty)
        // Archived or deleted: gone from the list.
        w.arrive(item("f2"))
        w.notifier.itemsChanged([])
        #expect(w.poster.shown.isEmpty)
    }

    /// The give-up item (VAULT-MESSAGING 0.83.6 §10.19.6 step 4, owner decision a): a `vote.result` is it only by its vote's
    /// state in the list, read again first (at most 3 s; 150 ms here); a list that cannot be read in time, or under "Nothing",
    /// reads as the generic "Vote results are out" (the review's M3).
    @Test func aVoteResultIsTheGiveUpItemOnlyWhenTheListWasReadAgain() async {
        func settled(_ w: World, _ id: String) async -> LocalNotification? {
            for _ in 0..<100 where w.poster.shown[id] == nil { try? await Task.sleep(for: .milliseconds(10)) }
            return w.poster.shown[id]
        }
        let result = item("v1", kind: "vote.result", ref: "p1")
        // Fresh: the give-up title, the list read once.
        let w = World()
        w.names.votesGaveUp = ["c1/p1"]
        w.arrive(result)
        #expect(await settled(w, "v1")?.title == "Vote results not checked yet" && w.votesRead == 1)
        // The read did not go through: the list may be older than the item, so the generic title.
        let failed = World()
        failed.names.votesGaveUp = ["c1/p1"]
        failed.votesFresh = false
        failed.arrive(result)
        #expect(await settled(failed, "v1")?.title == "Vote results are out")
        // Too slow: the same, within the wait.
        let slow = World()
        slow.names.votesGaveUp = ["c1/p1"]
        slow.votesSlow = .seconds(5)
        slow.arrive(result)
        #expect(await settled(slow, "v1")?.title == "Vote results are out")
        // A vote that is not `gave_up`, and "Nothing" (no names read, no list read).
        let plain = World()
        plain.arrive(result)
        #expect(await settled(plain, "v1")?.title == "Vote results are out")
        let hidden = World()
        hidden.previews = .nothing
        hidden.names.votesGaveUp = ["c1/p1"]
        hidden.arrive(result)
        #expect(hidden.poster.shown["v1"]?.title == "New activity in VettID" && hidden.votesRead == 0)
        // Other kinds are posted at once and read nothing.
        let other = World()
        other.arrive(item("v2", kind: "vote.open", ref: "p1"))
        #expect(other.poster.shown["v2"] != nil && other.votesRead == 0)
        // Read meanwhile: not posted.
        let read = World()
        read.votesSlow = .milliseconds(50)
        read.arrive(result)
        read.notifier.cleared()
        read.active = false
        #expect(await settled(read, "v1") == nil)
    }

    @Test func aBatchIsOneNotificationUpdatedInPlaceWithoutAlertingAgain() {
        let w = World()
        w.arrive(item("b", kind: "grant.request", count: 2, ref: "g1"))
        w.arrive(item("b", kind: "grant.request", count: 3, ref: "g1"))
        #expect(w.poster.log == ["post:b", "post:b"])
        #expect(w.poster.shown["b"]?.title == "\u{2068}Sam\u{2069} asks for 3 things")
        #expect(w.poster.shown["b"]?.update == true)
        #expect(w.poster.shown["b"]?.category == .requests)
    }

    @Test func whatNotificationsShow() {
        let w = World()
        w.previews = .namesAndText
        w.arrive(item("f1"))
        #expect(w.poster.shown["f1"]?.body == "See you at 6")
        w.arrive(item("f2", kind: "item.revealed", ref: "i1"))
        #expect(w.poster.shown["f2"]?.title == "\u{2068}Passport\u{2069} was revealed")
        w.previews = .names
        w.arrive(item("f3", kind: "item.revealed", ref: "i1"))
        #expect(w.poster.shown["f3"]?.title.contains("Passport") == false, "Names: no item names")
        w.previews = .nothing
        w.arrive(item("f4"))
        #expect(w.poster.shown["f4"]?.title == "New activity in VettID" && w.poster.shown["f4"]?.body == nil)
        #expect(w.poster.shown["f4"]?.names == false)
        // The security category's lock-screen text.
        var alarm = item("f5", kind: "credential.alarm", ref: "a1")
        alarm.priority = "urgent"
        w.arrive(alarm)
        #expect(w.poster.shown["f5"]?.publicTitle == "VettID needs your attention")
        #expect(w.poster.shown["f5"]?.category == .security)
    }

    @Test func aRequestWhoseScreenComesLaterSaysToOpenANewerVettID() {
        let w = World()
        w.arrive(item("r1", kind: "intro.request", ref: "x"))
        #expect(w.poster.shown["r1"]?.body == "Open VettID on a newer version")
        w.previews = .namesAndText
        w.arrive(item("r2", kind: "intro.request", ref: "x"))
        #expect(w.poster.shown["r2"]?.body == "Open VettID on a newer version")
    }

    @Test func aLockHoldOrWipeRemovesEveryItemNotification() {
        let w = World()
        w.arrive(item("f1"))
        w.arrive(item("f2", kind: "connection.added"))
        w.open = false
        w.notifier.cleared()
        #expect(w.poster.shown.isEmpty && w.poster.leftoverSweeps == 1)
        w.arrive(item("f3"))
        #expect(w.poster.shown.isEmpty, "nothing while the vault is not open")
        w.open = true
        w.arrive(item("f4"))
        #expect(Set(w.poster.shown.keys) == ["f4"])
        #expect(w.notifier.posted == ["f4"])
    }

    /// "Nothing" chosen: the item notifications already showing, which name people, go; another choice keeps them.
    @Test func choosingNothingRemovesWhatIsShowing() {
        let w = World()
        w.arrive(item("f1"))
        w.notifier.previewsChanged(.namesAndText)
        #expect(Set(w.poster.shown.keys) == ["f1"])
        w.notifier.previewsChanged(.nothing)
        #expect(w.poster.shown.isEmpty && w.poster.leftoverSweeps == 1 && w.notifier.posted.isEmpty)
    }

    /// A narrower choice removes what is showing (it shows more than the choice allows); a wider one keeps it.
    @Test func narrowingWhatNotificationsShowRemovesWhatIsShowing() {
        let w = World()
        w.previews = .namesAndText
        w.arrive(item("f1"))
        w.notifier.previewsChanged(.namesAndText)
        #expect(Set(w.poster.shown.keys) == ["f1"])
        w.notifier.previewsChanged(.names)
        #expect(w.poster.shown.isEmpty && w.poster.leftoverSweeps == 1)
        w.arrive(item("f2"))
        w.notifier.previewsChanged(.namesAndText)
        #expect(Set(w.poster.shown.keys) == ["f2"], "wider: kept")
    }

    /// With "Nothing" no name is read.
    @Test func nothingReadsNoNames() {
        let w = World()
        w.previews = .nothing
        w.arrive(item("f1"))
        #expect(w.poster.shown["f1"] != nil && w.namesRead == 0)
        w.previews = .names
        w.arrive(item("f2"))
        #expect(w.namesRead == 1)
    }

    /// Owner decision of 2026-11-02: leaving the foreground removes every item notification, and nothing is posted while
    /// the app is not active (an arrival in the background's grace period).
    @Test func leavingTheForegroundRemovesEverythingAndNothingPostsMeanwhile() {
        let w = World()
        w.arrive(item("f1"))
        w.active = false
        w.notifier.backgrounded()
        #expect(w.poster.shown.isEmpty && w.poster.leftoverSweeps == 1 && w.notifier.posted.isEmpty)
        w.arrive(item("f2"))
        #expect(w.poster.shown.isEmpty, "nothing posts while not active")
        w.active = true
        w.arrive(item("f3"))
        #expect(Set(w.poster.shown.keys) == ["f3"])
    }

    @Test func nothingWithoutTheMembersPermission() {
        let w = World()
        w.allowed = false
        w.arrive(item("f1"))
        #expect(w.poster.log.isEmpty)
    }

    @Test func onlyActiveItemsNotify() {
        let w = World()
        w.arrive(item("f1", status: "read"))
        w.arrive(item("f2", status: "archived"))
        #expect(w.poster.log.isEmpty)
    }

    @Test func nothingWhileItsScreenIsInFront() {
        let w = World()
        w.visible = .notifications
        w.arrive(item("f1"))
        w.visible = .target(.conversation("c1"))
        w.arrive(item("f2"))
        w.arrive(item("f3", kind: "connection.added"))
        w.visible = .target(.vote(connectionID: "c1", proposalID: "p1"))
        w.arrive(item("v1", kind: "vote.open", ref: "p1"))
        w.arrive(item("v2", kind: "vote.open", ref: "p2"))
        #expect(Set(w.poster.shown.keys) == ["f3", "v2"])
    }

    /// ANDROID-PLAN 0.1.132 Notifications 7: a waiting ask replayed after a passed check is a new arrival (one still posted
    /// under its `item_id` goes first, and the new one alerts), with the skips of every arrival.
    @Test func aReplayedAskIsPostedAsANewArrival() {
        let w = World()
        let ask = item("a1", kind: "approval.pending", ref: "r1")
        w.arrive(ask)
        w.notifier.replayed(ask)
        #expect(w.poster.log == ["post:a1", "remove:a1", "post:a1"])
        #expect(w.poster.shown["a1"]?.update == false, "a fresh alert")
        w.notifier.replayed(item("a2", kind: "device.session.pending", ref: "r2"))
        #expect(w.poster.shown["a2"]?.update == false)
        w.visible = .notifications
        w.notifier.replayed(item("a3", kind: "approval.pending", ref: "r3"))
        #expect(w.poster.shown["a3"] == nil, "not while the Notifications list is in front")
        // One still posted stays as it is while it would not be posted again (the list, or its screen, in front).
        let log = w.poster.log
        w.notifier.replayed(ask)
        #expect(w.poster.shown["a1"] != nil && w.poster.log == log)
        w.visible = nil
        w.notifier.replayed(ask)
        #expect(Array(w.poster.log.suffix(2)) == ["remove:a1", "post:a1"])
    }

    /// IOS-PLAN 0.1.95 §4.12: a request's notification carries its kind, `ref` and connection, and the replay its mark; a
    /// message's carries none.
    @Test func aRequestsNotificationCarriesItsRefAndTheReplayItsMark() {
        let w = World()
        let ask = item("a1", kind: "connection.authenticate.requested", ref: "r1")
        w.arrive(ask)
        #expect(w.poster.shown["a1"]?.request == RequestMark(kind: "connection.authenticate.requested", ref: "r1", connectionID: "c1"))
        w.notifier.replayed(ask)
        #expect(w.poster.shown["a1"]?.request?.replay == true)
        w.arrive(item("m1"))
        #expect(w.poster.shown["m1"]?.request == nil)
    }

    /// A notification the app answered with no presentation is removed and forgotten (IOS-PLAN 0.1.95 §4.12).
    @Test func aNotificationAnsweredWithNoPresentationIsRemoved() {
        let w = World()
        w.arrive(item("a1", kind: "approval.pending", ref: "r1"))
        w.notifier.remove("a1")
        #expect(w.poster.shown["a1"] == nil && w.notifier.posted.isEmpty)
        w.arrive(item("a1", kind: "approval.pending", ref: "r1"))
        #expect(w.poster.shown["a1"]?.update == false, "posted again as new, not as an update")
    }

    /// ANDROID-PLAN §4 Notification modes 8: a notification posted before the process ended does not outlive the open vault.
    @Test func atStartWithTheVaultNotOpenWhatAnEarlierProcessPostedGoes() {
        let w = World()
        w.open = false
        w.notifier.start()
        #expect(w.poster.leftoverSweeps == 1)
        let v = World()
        v.notifier.start()
        #expect(v.poster.leftoverSweeps == 0)
    }

    @Test func receivedMessageTextIsCleanedIsolatedAndFirstLineOnly() {
        let fsi = "\u{2068}", pdi = "\u{2069}"
        #expect(NotificationContent.messageText("\u{202E}\n hi \nsecond", photo: false) == "\(fsi)hi\(pdi)")
        #expect(NotificationContent.messageText("\u{200B}\u{3164}\n\u{200D}", photo: false) == nil)
        #expect(NotificationContent.messageText("\u{3164}", photo: true) == "Photo")
        #expect(NotificationContent.messageText("\u{202E}beach\nmore", photo: true) == "Photo: \(fsi)beach\(pdi)")
    }

    @Test func theNotificationNeverCarriesAMatchCode() {
        let w = World()
        var signin = item("s1", kind: "connection.authenticate.requested", ref: "a1")
        signin.title = "Match code 4271"
        signin.body = "match code 4271"
        for p in [NotificationPreviews.names, .namesAndText] {
            w.previews = p
            w.arrive(signin)
            let n = w.poster.shown["s1"]
            #expect(n?.title.contains("4271") == false)
            #expect((n?.body ?? "").contains("4271") == false)
        }
    }

    @Test func aNotificationDescribesNoText() {
        let n = LocalNotification(id: "x", category: .messages, title: "New message from Sam", body: "secret", publicTitle: "p")
        #expect(!String(describing: n).contains("Sam") && !String(reflecting: n).contains("secret"))
    }

    /// An earlier add that ends after a re-arrival started another one changes nothing: only the current add sets the mark.
    @Test func aStaleAddCannotSetOrClearTheMarkOfALaterOne() async {
        let ask = "connection.authenticate.requested"
        // The first add (it will fail) is slow; the re-arrival's add succeeds first; then the stale failure comes.
        let w = World()
        w.poster.held = true
        w.arrive(item("s1", kind: ask, ref: "a1"))
        w.notifier.cleared()
        w.arrive(item("s1", kind: ask, ref: "a1"))
        #expect(w.poster.answers.count == 2)
        let first = w.poster.answers[0]
        let second = w.poster.answers[1]
        second(true)
        first(false)
        #expect(await w.notifier.takeAlerted("s1"), "the stale failure did not clear the mark")
        // The other way round: the stale success must not set a mark for a later add that failed.
        let v = World()
        v.poster.held = true
        v.arrive(item("s2", kind: ask, ref: "a2"))
        v.notifier.cleared()
        v.arrive(item("s2", kind: ask, ref: "a2"))
        let firstV = v.poster.answers[0]
        let secondV = v.poster.answers[1]
        secondV(false)
        firstV(true)
        #expect(await !v.notifier.takeAlerted("s2"), "the stale success did not set the mark")
        // A stale answer while the later add is still under way leaves the ask waiting for the later one.
        let u = World()
        u.poster.held = true
        u.arrive(item("s3", kind: ask, ref: "a3"))
        u.notifier.cleared()
        u.arrive(item("s3", kind: ask, ref: "a3"))
        async let answer = u.notifier.takeAlerted("s3")
        for _ in 0..<20 { await Task.yield() }
        u.poster.answers[0](false)
        for _ in 0..<20 { await Task.yield() }
        u.poster.answers[1](true)
        #expect(await answer == true)
    }

    /// The in-app banner speaks only when an alerting notification was presented for the arrival (asked once per arrival).
    @Test func anAlertingNotificationIsRememberedOncePerArrivalForTheBanner() async {
        let ask = "connection.authenticate.requested"
        // A first ask alerts; asked once.
        let w = World()
        w.arrive(item("b1", kind: ask, ref: "a1"))
        #expect(await w.notifier.takeAlerted("b1"))
        #expect(await !w.notifier.takeAlerted("b1"))
        // A later ask of the batch updates the notification in place without alerting.
        w.arrive(item("b1", kind: ask, count: 2, ref: "a1"))
        #expect(w.poster.shown["b1"]?.update == true)
        #expect(await !w.notifier.takeAlerted("b1"))
        // A mark not asked for does not outlive the next arrival, which did not alert.
        let stale = World()
        stale.arrive(item("b1", kind: ask, ref: "a1"))
        stale.arrive(item("b1", kind: ask, count: 2, ref: "a1"))
        #expect(await !stale.notifier.takeAlerted("b1"))
        // Notifications not allowed, and the Notifications list in front: nothing is posted, nothing alerted.
        let off = World()
        off.allowed = false
        off.arrive(item("b2", kind: ask, ref: "a2"))
        #expect(off.poster.shown.isEmpty)
        #expect(await !off.notifier.takeAlerted("b2"))
        let listed = World()
        listed.visible = .notifications
        listed.arrive(item("b3", kind: ask, ref: "a3"))
        #expect(listed.poster.shown.isEmpty)
        #expect(await !listed.notifier.takeAlerted("b3"))
        // The item read elsewhere, and a clear, forget the mark.
        let read = World()
        read.arrive(item("b4", kind: ask, ref: "a4"))
        read.notifier.itemsChanged([item("b4", kind: ask, status: "read", ref: "a4")])
        #expect(await !read.notifier.takeAlerted("b4"))
        let cleared = World()
        cleared.arrive(item("b5", kind: ask, ref: "a5"))
        cleared.notifier.cleared()
        #expect(await !cleared.notifier.takeAlerted("b5"))
    }

    /// "Presented", not "requested": the center must have taken the notification and the iPhone's settings must let it show a
    /// banner when the banner asks.
    @Test func aNotificationThatCouldNotAlertIsNotCountedForTheBanner() async {
        let ask = "connection.authenticate.requested"
        // The add failed.
        let failed = World()
        failed.poster.takes = false
        failed.arrive(item("p1", kind: ask, ref: "a1"))
        #expect(await !failed.notifier.takeAlerted("p1"))
        // Banners off in the settings, read when asked.
        let off = World()
        off.arrive(item("p2", kind: ask, ref: "a2"))
        off.bannersOn = false
        #expect(await !off.notifier.takeAlerted("p2"))
        // The same with banners on.
        let on = World()
        on.arrive(item("p3", kind: ask, ref: "a3"))
        #expect(await on.notifier.takeAlerted("p3"))
        // The add still under way: the ask waits for its answer, and a failure reads as not alerted.
        let slow = World()
        slow.poster.held = true
        slow.arrive(item("p4", kind: ask, ref: "a4"))
        async let answer = slow.notifier.takeAlerted("p4")
        for _ in 0..<20 { await Task.yield() }
        slow.poster.answers.removeFirst()(false)
        #expect(await answer == false)
        let slowOk = World()
        slowOk.poster.held = true
        slowOk.arrive(item("p5", kind: ask, ref: "a5"))
        async let ok = slowOk.notifier.takeAlerted("p5")
        for _ in 0..<20 { await Task.yield() }
        slowOk.poster.answers.removeFirst()(true)
        #expect(await ok == true)
    }
}

#if os(iOS)
import UserNotifications

/// The system poster's pure parts: the foreground presentation by level, and which delivered notifications are the feed's.
@Suite struct SystemNotificationPosterTests {
    @Test func passiveNotificationsGoToTheListOnly() {
        #expect(SystemNotificationPoster.presentation(.passive) == [.list])
        for level in [UNNotificationInterruptionLevel.active, .timeSensitive] {
            #expect(SystemNotificationPoster.presentation(level) == [.banner, .list, .sound])
        }
    }

    @Test func onlyFeedItemNotificationsAreLeftovers() {
        let delivered: [(String, [AnyHashable: Any])] = [
            ("f1", [SystemNotificationPoster.itemKey: "f1"]), ("other", [:]), ("x", ["something": "else"]),
        ]
        #expect(SystemNotificationPoster.itemIDs(delivered) == ["f1"])
        #expect(SystemNotificationPoster.itemID([SystemNotificationPoster.itemKey: "f2"]) == "f2")
    }
}

/// The poster's bookkeeping over a fake center whose adds land when the test says.
@MainActor
@Suite struct SystemNotificationPosterOrderTests {
    @MainActor
    final class FakeCenter: NotificationCenterOps {
        var landings: [(String, @Sendable (Bool) -> Void)] = []
        var removedPending: [String] = []
        var removedDelivered: [String] = []
        var shown: [String] = []

        func add(_ request: UNNotificationRequest, landed: @escaping @Sendable (Bool) -> Void) {
            landings.append((request.identifier, landed))
        }

        func removePending(_ ids: [String]) { removedPending += ids }

        func removeDelivered(_ ids: [String]) { removedDelivered += ids }

        var extras: [(String, [AnyHashable: Any])] = []

        func delivered() async -> [(String, [AnyHashable: Any])] {
            shown.map { ($0, [SystemNotificationPoster.itemKey: $0]) } + extras
        }

        /// The first add still under way lands.
        func land() async {
            let (id, landed) = landings.removeFirst()
            shown.append(id)
            landed(true)
            for _ in 0..<5 { await Task.yield() }
        }
    }

    private func note(_ id: String) -> LocalNotification {
        LocalNotification(id: id, category: .messages, title: "t", publicTitle: "p", itemID: id)
    }

    @Test func postRemoveLandRemovesItOnceItLands() async {
        let c = FakeCenter()
        let p = SystemNotificationPoster(center: c)
        p.post(note("f1"))
        p.remove(["f1"])
        c.removedDelivered = []
        c.removedPending = []
        await c.land()
        #expect(c.removedDelivered == ["f1"] && c.removedPending == ["f1"])
    }

    @Test func postSweepLandRemovesItOnceItLands() async {
        let c = FakeCenter()
        let p = SystemNotificationPoster(center: c)
        p.post(note("f1"))
        p.removeLeftovers()
        for _ in 0..<5 { await Task.yield() }
        #expect(c.removedDelivered.isEmpty, "the sweep leaves an add under way to the add")
        await c.land()
        #expect(c.removedDelivered == ["f1"] && c.removedPending == ["f1"])
    }

    @Test func postRemovePostAgainThenTheFirstLandsKeepsTheSecond() async {
        let c = FakeCenter()
        let p = SystemNotificationPoster(center: c)
        p.post(note("f1"))
        p.remove(["f1"])
        p.post(note("f1"))
        c.removedDelivered = []
        c.removedPending = []
        await c.land()
        #expect(c.removedDelivered.isEmpty && c.removedPending.isEmpty, "the first add's landing leaves the second")
        await c.land()
        #expect(c.removedDelivered.isEmpty)
    }

    /// The extension's copy of an item is found by its mark and the item's key, whatever its identifier; the app's own notification of
    /// the item and other items' copies stay.
    @Test func theExtensionsCopyIsFoundByItsMarkAndTheItemKey() async {
        let c = FakeCenter()
        let p = SystemNotificationPoster(center: c)
        c.shown = ["v1"]
        c.extras = [
            ("apns-assigned-1", [PushPayload.extensionKey: true, PushPayload.itemKey: "v1"]),
            ("apns-assigned-2", [PushPayload.extensionKey: true, PushPayload.itemKey: "v2"]),
            ("unmarked", [PushPayload.itemKey: "v1"]),
        ]
        p.removeExtensionCopy(ofItem: "v1")
        for _ in 0..<5 { await Task.yield() }
        #expect(c.removedDelivered == ["apns-assigned-1"])
    }

    @Test func aSweepKeepsWhatWasPostedAfterItBegan() async {
        let c = FakeCenter()
        let p = SystemNotificationPoster(center: c)
        c.shown = ["old"]
        p.removeLeftovers()
        p.post(note("new"))
        await c.land()
        for _ in 0..<5 { await Task.yield() }
        #expect(c.removedDelivered.contains("old") && !c.removedDelivered.contains("new"))
    }
}
#endif
