import Foundation
import Testing
import VettIDCrypto
import VettIDData
import VettIDDataTesting
@testable import VettIDHistory
import VettIDVault

// Fixtures stay on one line each.
// swiftlint:disable line_length

/// The History screen's loads end and show what they read: a connection's History, the full History, searches through
/// partial pages, paging, the list shown again, a list refused while the daily check was due, failures; the filters
/// sent; the names. Each test is the vault's answers through the real ``HistoryManager``. Mirrors vettid-android
/// `HistoryViewModelTest` and `HistoryReturnTest`.
@MainActor
@Suite struct HistoryViewModelTests {
    /// 2026-10-08T12:00:00Z.
    nonisolated static let t0 = Date(timeIntervalSince1970: 1_791_460_800)
    let connections = FakeConnections()

    init() {
        // The connection whose names have not arrived ("Name not shared yet").
        connections.connections = [ConnectionInfo(id: "c1", name: "", state: .active)]
    }

    nonisolated static func entry(_ seq: Int64, _ kind: String = "message.sent", conn: String? = "c1", device: String? = nil) -> AuditEntry {
        AuditEntry(entryID: "e\(seq)", seq: seq, at: Timestamps.formatMillis(t0.addingTimeInterval(-60 * Double(1000 - seq))), kind: kind, connectionID: conn, deviceID: device)
    }

    nonisolated static func page(_ seqs: [Int64], next: Int64? = nil, partial: Bool = false, kind: String = "message.sent") -> @Sendable () throws -> AuditPage {
        { AuditPage(entries: seqs.map { entry($0, kind) }, seq: 1000, nextBeforeSeq: next, partial: partial) }
    }

    func model(_ log: FakeAuditLog, connectionID: String? = "c1", owner: FakeVaultRepository? = nil) async -> HistoryViewModel {
        let m = HistoryViewModel(history: HistoryManager { log }, connections: connections, ownerChecks: owner, connectionID: connectionID, debounce: .zero)
        await m.settle()
        return m
    }

    @Test func aConnectionsHistoryShowsItsEntriesAndStopsLoading() async {
        let log = FakeAuditLog()
        log.script([Self.page([900, 700, 650])])
        let m = await model(log)
        #expect(log.calls.count == 1 && log.calls[0].connectionID == "c1" && log.calls[0].q == nil)
        #expect(m.state.entries.map(\.seq) == [900, 700, 650] && m.state.end && !m.state.loading && m.state.error == nil)
        #expect(m.state.connectionNames == ["c1": ""] && m.state.connections == [ConnectionOption(id: "c1", name: "Name not shared yet")] && m.state.filter.connectionID == "c1")
        #expect(connections.calls.contains("refresh"))
    }

    /// A service without First Last is named by its own name in the connection filter and in what is searched on the phone;
    /// a person's display name never stands in for First Last.
    @Test func aServiceWithoutFirstLastIsNamedByItsOwnName() async {
        var service = ConnectionInfo(id: "s1", name: "Example Bank", state: .active)
        service.isService = true
        connections.connections = [ConnectionInfo(id: "c1", name: "Countess", state: .active), service]
        let log = FakeAuditLog()
        log.script([Self.page([900])])
        let m = await model(log, connectionID: nil)
        #expect(m.state.connectionNames == ["c1": "", "s1": "Example Bank"])
        let r = AuditRecord(Self.entry(900, "identity.rotate_conflict", conn: "s1"))
        let title = HistoryText.title(r.kind, r.entry.ref, names: EntryNames(connection: "Example Bank"), isolate: false)
        #expect(title.contains("Example Bank") && m.localText(r).contains(title), "the entry's title names the service")
        let p = AuditRecord(Self.entry(900, "identity.rotate_conflict", conn: "c1"))
        let unnamed = HistoryText.title(p.kind, p.entry.ref, names: EntryNames(), isolate: false)
        #expect(m.localText(p).contains(unnamed), "a person's entry is titled as for a connection without names")
    }

    @Test func aConnectionWithoutEntriesEndsEmptyNotSpinning() async {
        let log = FakeAuditLog()
        log.script([Self.page([])])
        let m = await model(log)
        #expect(m.state.entries.isEmpty && m.state.end && !m.state.loading && !m.state.emptyHistory)
    }

    /// From a device's page (ANDROID-PLAN 0.1.53 AA1): the search field is set to the device's name as `q` takes it, and the
    /// first read already carries it; a name that shows nothing leaves the field empty (the whole log, not a device's).
    @Test func aDevicesHistoryStartsWithItsNameInTheSearch() async {
        let log = FakeAuditLog()
        log.script([Self.page([900], kind: "device.session.granted")])
        let m = HistoryViewModel(history: HistoryManager { log }, connections: connections, connectionID: nil, query: "  Claude\u{7}  ", debounce: .zero)
        await m.settle()
        #expect(m.state.filter.query == "Claude" && log.calls.first?.q == "Claude" && log.calls.first?.connectionID == nil)
        // Cut as the search cuts: 128 bytes at a character.
        let long = HistoryViewModel(history: HistoryManager { FakeAuditLog() }, query: String(repeating: "é", count: 100), debounce: .zero)
        #expect(long.state.filter.query == String(repeating: "é", count: 64))
        let blank = HistoryViewModel(history: HistoryManager { FakeAuditLog() }, query: " \u{7} ", debounce: .zero)
        #expect(blank.state.filter.query.isEmpty)
    }

    @Test func theFullHistoryLoadsToo() async {
        let log = FakeAuditLog()
        log.script([{ AuditPage(entries: [Self.entry(5, "vault.unlocked", conn: nil)], seq: 5) }])
        let m = await model(log, connectionID: nil)
        #expect(log.calls.first?.connectionID == nil && m.state.entries.map(\.seq) == [5] && m.state.end)
    }

    @Test func aSearchOfAConnectionThroughPartialPagesEnds() async {
        let log = FakeAuditLog()
        // q "unlock": the budget runs out twice (§10.9 partial), then the last page.
        log.script([Self.page([900, 800]), Self.page([], next: 500, partial: true), Self.page([450], next: 200, partial: true, kind: "vault.unlocked"), Self.page([])])
        let m = await model(log)
        m.setQuery("unlock")
        await m.settle()
        #expect(log.calls.map(\.q) == [nil, "unlock", "unlock", "unlock"])
        #expect(log.calls.map(\.beforeSeq) == [nil, nil, 500, 200])
        #expect(m.state.entries.map(\.seq) == [450] && m.state.end && !m.state.partial && !m.state.localSearch && !m.state.loading)
    }

    @Test func aSearchWithNoMatchEndsAndShowsNoMatch() async {
        let log = FakeAuditLog()
        log.script([Self.page([900]), Self.page([])])
        let m = await model(log)
        m.setQuery("zzz")
        await m.settle()
        #expect(log.calls.count == 2 && m.state.entries.isEmpty && m.state.end && !m.state.emptyHistory)
        // Only a change of what is sent restarts the list.
        m.setQuery("zzz  ")
        await m.settle()
        #expect(log.calls.count == 2 && m.state.filter.query == "zzz  ")
    }

    @Test func moreEntriesLoadAndLoadingMoreClears() async {
        let log = FakeAuditLog()
        log.script([Self.page(Array((950...999).reversed()), next: 950), Self.page([949, 948])])
        let m = await model(log)
        #expect(m.state.entries.count == 50 && !m.state.end)
        m.loadMore()
        #expect(m.state.loadingMore)
        await m.settle()
        #expect(m.state.entries.count == 52 && m.state.end && !m.state.loadingMore && log.calls.last?.beforeSeq == 950)
        // Nothing more once at the end.
        m.loadMore()
        await m.settle()
        #expect(log.calls.count == 2)
    }

    /// The list shown again (from the drawer, back from an entry, or the export closed) reads the newest page and puts
    /// what arrived on top: after an export, "History exported" is first.
    @Test func shownAgainHistoryReadsTheNewestPageAndPutsNewEntriesOnTop() async {
        let log = FakeAuditLog()
        log.script([
            { AuditPage(entries: [Self.entry(5, "vault.unlocked", conn: nil), Self.entry(4, "vault.unlocked", conn: nil)], seq: 5) },
            { AuditPage(entries: [Self.entry(6, "audit.exported", conn: nil), Self.entry(5, "vault.unlocked", conn: nil)], seq: 6, nextBeforeSeq: 5) },
        ])
        let m = HistoryViewModel(history: HistoryManager { log }, connections: connections, debounce: .zero)
        // The screen's first refresh while the first page loads is that load.
        m.refresh()
        await m.settle()
        #expect(log.calls.count == 1)
        m.refresh()
        await m.settle()
        #expect(log.calls.last?.beforeSeq == nil && m.state.entries.map(\.seq) == [6, 5, 4] && m.state.entries.first?.kind == "audit.exported" && m.state.end)
    }

    /// The same with the real log: the two new entries on top of the first page read; older ones still load on scrolling.
    @Test func theNewestEntryIsOnTopAfterAnExportAndAfterComingBack() async {
        let log = FakeAuditLog(FakeAuditLog.chain(56, newest: Self.t0))
        let m = await model(log, connectionID: nil)
        #expect(m.state.entries.first?.seq == 56)
        log.append("audit.exported")
        m.refresh()
        await m.settle()
        #expect(m.state.entries.first?.seq == 57)
        log.append("vault.unlocked")
        m.refresh()
        await m.settle()
        #expect(m.state.entries.map(\.seq) == [58, 57] + Array((7...56).reversed()) && !m.state.chainBroken)
    }

    /// "Try again" on the "does not match" banner reads the list afresh (it does not just load more); the banner stays up
    /// while it reads and after, since the chain still does not check out. Once the log chains, the read clears it.
    @Test func theBannersTryAgainReadsAfresh() async {
        var entries = FakeAuditLog.chain(10, newest: Self.t0)
        entries[4].kind = "vault.locked"
        let log = FakeAuditLog(entries)
        let m = await model(log, connectionID: nil)
        #expect(m.state.chainBroken)
        let reads = log.calls.count
        m.retry()
        #expect(m.state.chainBroken && m.state.entries.isEmpty && m.state.loading)
        await m.settle()
        #expect(log.calls.count == reads + 1 && m.state.chainBroken && !m.state.entries.isEmpty)
        log.entries = FakeAuditLog.chain(10, newest: Self.t0)
        m.retry()
        await m.settle()
        #expect(!m.state.chainBroken && m.state.end)
    }

    /// A break in an older page: "Try again" reads only the newest page, which does not reach the break, so the banner
    /// stays; it clears only once an unfiltered read that checks out goes past where the break was.
    @Test func aBreakInAnOlderPageStaysUntilReadPast() async {
        var entries = FakeAuditLog.chain(120, newest: Self.t0)
        entries[4].kind = "vault.locked"
        let log = FakeAuditLog(entries)
        let m = await model(log, connectionID: nil)
        #expect(!m.state.chainBroken)
        m.loadMore()
        await m.settle()
        m.loadMore()
        await m.settle()
        #expect(m.state.chainBroken && m.state.end)
        m.retry()
        await m.settle()
        #expect(m.state.entries.count == 50 && !m.state.end && m.state.chainBroken)
        // The log now chains: the newest pages still do not reach the break, the last one does.
        log.entries = FakeAuditLog.chain(120, newest: Self.t0)
        m.retry()
        await m.settle()
        #expect(m.state.chainBroken)
        m.loadMore()
        await m.settle()
        #expect(m.state.chainBroken && !m.state.end)
        m.loadMore()
        await m.settle()
        #expect(!m.state.chainBroken && m.state.end)
    }

    /// Under a filter nothing is chain-checked: "Try again" on the banner reads the filtered list and the banner stays.
    @Test func aFilteredTryAgainKeepsTheBanner() async {
        var entries = FakeAuditLog.chain(10, newest: Self.t0)
        entries[4].kind = "vault.locked"
        let log = FakeAuditLog(entries)
        let m = await model(log, connectionID: nil)
        #expect(m.state.chainBroken)
        log.entries = FakeAuditLog.chain(10, newest: Self.t0)
        m.setCategory(.vaultAccess)
        await m.settle()
        #expect(m.state.chainBroken && !m.state.filter.isEmpty)
        let reads = log.calls.count
        m.retry()
        await m.settle()
        #expect(log.calls.count == reads + 1 && m.state.chainBroken && m.state.error == nil)
        m.setCategory(nil)
        await m.settle()
        #expect(!m.state.chainBroken)
    }

    /// A log that now reads empty, or ends above where the break was, proves nothing: the banner stays.
    @Test func aShorterLogKeepsTheBanner() async {
        var entries = FakeAuditLog.chain(10, newest: Self.t0)
        entries[4].kind = "vault.locked"
        let log = FakeAuditLog(entries)
        let m = await model(log, connectionID: nil)
        #expect(m.state.chainBroken)
        // Truncated: only the newest five, which chain, and end above the break.
        log.entries = Array(FakeAuditLog.chain(10, newest: Self.t0).suffix(5))
        m.retry()
        await m.settle()
        #expect(m.state.end && m.state.entries.map(\.seq) == [10, 9, 8, 7, 6] && m.state.chainBroken)
        // Empty.
        log.entries = []
        m.retry()
        await m.settle()
        #expect(m.state.end && m.state.entries.isEmpty && m.state.chainBroken)
    }

    /// Two breaks: the first in the newest page, the second found later below that read's floor while the banner is still
    /// up. The floor moves down to the second: a read that reaches the first floor but not the second does not clear the
    /// banner; only a read down to the second one does.
    @Test func theDeeperOfTwoBreaksKeepsTheBanner() async {
        // 120 entries, newest first in pages of 50: the break at seq 101 is in the newest page (120...71), floor 71.
        var entries = FakeAuditLog.chain(120, newest: Self.t0)
        entries[100].kind = "vault.locked"
        let log = FakeAuditLog(entries)
        let m = await model(log, connectionID: nil)
        #expect(m.state.chainBroken && m.state.entries.last?.seq == 71)
        // The vault recorded 30 more; the first break no longer shows, a second one at seq 60 does, below the first floor.
        var grown = FakeAuditLog.chain(150, newest: Self.t0)
        grown[59].kind = "vault.locked"
        log.entries = grown
        m.retry()
        await m.settle()
        #expect(m.state.entries.last?.seq == 101 && m.state.chainBroken)
        m.loadMore()
        await m.settle()
        #expect(m.state.entries.last?.seq == 51 && m.state.chainBroken)
        // The log now chains, with 10 more: the second page ends at 61, past the first floor (71) but above the second (51).
        log.entries = FakeAuditLog.chain(160, newest: Self.t0)
        m.retry()
        await m.settle()
        #expect(m.state.entries.last?.seq == 111 && m.state.chainBroken)
        m.loadMore()
        await m.settle()
        #expect(m.state.entries.last?.seq == 61 && m.state.chainBroken, "the first floor reached, not the second")
        m.loadMore()
        await m.settle()
        #expect(m.state.entries.last?.seq == 11 && !m.state.chainBroken && !m.state.end)
    }

    /// A "Try again" whose read fails leaves the banner up beside the failure.
    @Test func aFailedTryAgainKeepsTheBanner() async {
        var entries = FakeAuditLog.chain(10, newest: Self.t0)
        entries[4].kind = "vault.locked"
        let log = FakeAuditLog(entries)
        let m = await model(log, connectionID: nil)
        #expect(m.state.chainBroken)
        log.script([{ throw VaultFailure(.vaultCode("internal"), code: "internal") }])
        m.retry()
        await m.settle()
        #expect(m.state.error != nil && m.state.chainBroken)
    }

    /// Two quick refreshes chain; the first one ending does not let a page load run beside the second on the same pager.
    @Test func aPageIsNotLoadedWhileASecondRefreshRuns() async {
        let log = FakeAuditLog(FakeAuditLog.chain(120, newest: Self.t0))
        let m = await model(log, connectionID: nil)
        #expect(m.state.entries.count == 50 && !m.state.end)
        let first = TestDeferred<Void>()
        log.listGate = first
        let n = log.calls.count
        m.refresh()
        m.refresh()
        #expect(await eventually { log.calls.count == n + 1 })
        let second = TestDeferred<Void>()
        log.listGate = second
        first.complete()
        // The second refresh's read is on its way: no page is loaded beside it.
        #expect(await eventually { log.calls.count == n + 2 })
        m.loadMore()
        #expect(!m.state.loadingMore && log.calls.count == n + 2)
        second.complete()
        await m.settle()
        log.listGate = nil
        m.loadMore()
        await m.settle()
        #expect(log.calls.count == n + 3 && log.calls.last?.beforeSeq == 71)
    }

    /// Refused because the daily check was due: History reads again once the check passes; another failure stays.
    @Test func aListRefusedForTheDailyCheckReloadsWhenTheCheckPasses() async {
        let owner = FakeVaultRepository(.unlocked)
        owner.ownerCheck = OwnerCheckView(state: .due, deadline: nil, hold: true)
        let log = FakeAuditLog()
        log.script([{ throw VaultFailure(.ownerCheckRequired, code: "owner_check_required") }, Self.page([900])])
        let m = await model(log, owner: owner)
        #expect(m.state.error == .ownerCheckRequired && !m.state.loading)
        owner.ownerCheck = OwnerCheckView(state: .ok, deadline: Date(), hold: true)
        // The view model follows the check on a later turn of the main actor.
        #expect(await eventually { m.state.error == nil && m.state.entries.map(\.seq) == [900] && log.calls.count == 2 })
        await m.settle()
    }

    @Test func aFailureIsShownNotSpunOnAndRetried() async {
        let log = FakeAuditLog()
        log.script([{ throw VaultFailure(.vaultCode("internal"), code: "internal") }, Self.page([3])])
        let m = await model(log)
        #expect(m.state.entries.isEmpty && m.state.error == .vaultCode("internal") && !m.state.loading)
        m.retry()
        await m.settle()
        #expect(m.state.error == nil && m.state.entries.map(\.seq) == [3])
    }

    /// A refresh that fails with entries shown keeps them and says why; "Try again" refreshes again, not the next page.
    @Test func aFailedRefreshKeepsTheEntriesAndTryAgainRefreshes() async {
        let log = FakeAuditLog()
        log.script([Self.page([3]), { throw VaultFailure(.noResponse) }, Self.page([4, 3])])
        let m = await model(log)
        #expect(m.state.entries.map(\.seq) == [3] && m.state.error == nil)
        m.refresh()
        await m.settle()
        #expect(m.state.error == .noResponse && m.state.refreshFailed && m.state.entries.map(\.seq) == [3])
        m.retry()
        await m.settle()
        #expect(m.state.error == nil && !m.state.refreshFailed && m.state.entries.map(\.seq) == [4, 3] && log.calls.count == 3 && log.calls.last?.beforeSeq == nil)
    }

    /// A next page that fails is the footer's "Try again" (not a failed refresh), which asks for that page again.
    @Test func aFailedNextPageIsNotAFailedRefresh() async {
        let log = FakeAuditLog()
        log.script([Self.page(Array((950...999).reversed()), next: 950), { throw VaultFailure(.noResponse) }, Self.page([949])])
        let m = await model(log)
        m.loadMore()
        await m.settle()
        #expect(m.state.error == .noResponse && !m.state.refreshFailed && m.state.entries.count == 50)
        m.retry()
        await m.settle()
        #expect(m.state.error == nil && m.state.entries.count == 51 && log.calls.count == 3 && log.calls.last?.beforeSeq == 950)
    }

    @Test func theFiltersAreSentAndClearedAtOnce() async {
        let log = FakeAuditLog(FakeAuditLog.chain(30, kinds: ["vault.unlocked", "device.paired"], newest: Self.t0, connection: "c1"))
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let m = HistoryViewModel(history: HistoryManager { log }, connections: connections, debounce: .zero, now: { Self.t0 }, calendar: cal)
        await m.settle()
        m.setCategory(.devices)
        await m.settle()
        #expect(log.calls.last?.kinds == ["device", "approval"] && m.state.entries.allSatisfy { $0.kind == "device.paired" })
        m.setCategory(.devices)
        await m.settle()
        #expect(log.calls.last?.kinds == nil && m.state.filter.category == nil)
        m.setConnection("c1")
        await m.settle()
        #expect(log.calls.last?.connectionID == "c1")
        m.setDates(.week)
        await m.settle()
        #expect(m.state.datePreset == .week && log.calls.last?.since == "2026-10-02T00:00:00.000Z" && log.calls.last?.until == nil)
        let n = log.calls.count
        m.setConnection("c1")
        await m.settle()
        #expect(log.calls.count == n)
        m.clearFilters()
        await m.settle()
        #expect(m.state.filter.isEmpty && m.state.datePreset == .any && log.calls.last == FakeAuditLog.Call(connectionID: nil, kinds: nil, beforeSeq: nil, limit: 50, q: nil, since: nil, until: nil))
    }

    /// A vault that does not search: this phone searches what it loads, the connection's names among it.
    @Test func withoutTheVaultsSearchThePhoneSearchesTheNamesItHolds() async {
        var ada = ConnectionInfo(id: "c1", name: "Ace", state: .active)
        ada.firstName = "Ada"
        ada.lastName = "Lovelace"
        connections.connections = [ada]
        let log = FakeAuditLog(FakeAuditLog.chain(20, kinds: ["vault.unlocked", "message.sent"], newest: Self.t0, connection: "c1"), mode: .refuses)
        let m = await model(log, connectionID: nil)
        m.setQuery("lovelace")
        await m.settle()
        #expect(m.state.localSearch && !m.state.entries.isEmpty && m.state.entries.allSatisfy { $0.entry.connectionID == "c1" })
        m.setQuery("Message sent")
        await m.settle()
        #expect(m.state.entries.count == 10 && m.state.entries.allSatisfy { $0.kind == "message.sent" })
    }

    @Test func theDevicesAreReadOnceAndAgainWhenShownAgain() async {
        let log = FakeAuditLog(FakeAuditLog.chain(3, newest: Self.t0))
        log.devices = { FakeAuditLog.deviceEntries([("d1", ""), ("d2", "Laptop")]) }
        let m = await model(log, connectionID: nil)
        #expect(m.state.devices?.device("d2") == .named("Laptop") && m.state.devices?.device("d9") == .removed)
        log.devices = { FakeAuditLog.deviceEntries([("d1", "")]) }
        m.refresh()
        await m.settle()
        #expect(m.state.devices?.device("d2") == .removed)
    }

    /// What the state prints holds counts only.
    @Test func theStateNamesNothing() async {
        let log = FakeAuditLog()
        log.script([Self.page([1])])
        let m = await model(log)
        #expect(!"\(m.state)".contains("Name not shared") && !String(reflecting: m.state).contains("message.sent"))
    }

    /// The Vault list is read quietly when it has not been read, and its names followed: an item named once the list
    /// arrives, renamed, then gone.
    @Test func itemNamesFollowTheVaultList() async {
        let log = FakeAuditLog()
        log.script([{ AuditPage(entries: [Self.entry(5, "item.revealed", conn: nil)], seq: 5) }])
        let items = FakeItems()
        items.fail["refreshQuietly"] = VaultFailure(.network)
        items.add(FakeItems.item("it1", "Passport"))
        let m = HistoryViewModel(history: HistoryManager { log }, connections: connections, items: items, debounce: .zero)
        await m.settle()
        #expect(items.calls == ["refreshQuietly"] && m.state.itemNames == nil)
        try? await items.refresh()
        #expect(await eventually { m.state.itemNames == ["it1": "Passport"] })
        items.add(FakeItems.item("it1", "Old passport"))
        #expect(await eventually { m.state.itemNames == ["it1": "Old passport"] })
        items.clear()
        #expect(await eventually { m.state.itemNames == nil })
    }
}

// swiftlint:enable line_length
