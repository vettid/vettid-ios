import Foundation
import Testing
import VettIDCrypto
@testable import VettIDData
import VettIDDataTesting
@testable import VettIDVault

/// A whole conversation's delete (VAULT-MESSAGING 0.101.4 §7.5), against a vault that keeps its messages in its own order,
/// pages them, and deletes up to `through`. Mirrors vettid-android `ConversationDeleteTest`.
@MainActor
@Suite struct ConversationDeleteTests: DeletingConversation {
    let vault: DeleteVault
    let manager: MessagesManager
    let box: DeleteBox

    init() {
        let s = deleteSetup()
        (vault, manager, box) = (s.vault, s.manager, s.box)
    }

    /// After a conflict the chat shows what the vault has. Its [new] messages were put above one already displayed: until they
    /// are displayed a next try deletes nothing, then it goes through.
    func lookAgainAndDelete(_ shows: String, new: String = "") async throws {
        #expect(ids() == shows)
        let vaultHas = vault.vault.count
        for id in new {
            let s = try seenAll(String(Set(shows).subtracting(Set(new))))
            #expect(s.notShown == String(id))
            await failsWith(.conflict) { try await m.deleteConversation(s) }
            #expect(vault.vault.count == vaultHas)
            m.displayed("c1", ids: ["day-1", String(id)])
        }
        let s = try seenAll(String(shows.last ?? " "))
        #expect(s.notShown == nil)
        try await m.deleteConversation(s)
        #expect(vault.vault.isEmpty)
        #expect(ids() == "")
    }

    /// Vault 12abc, a to c loaded; [missed] never reached this phone, then d did.
    func missing(_ missed: String) async throws {
        store("12abc")
        try await m.load("c1")
        store(missed + "d")
        arrives("d")
        #expect(ids() == "abcd")
    }

    // MARK: the delete

    @Test func everythingSeenGoesInOneRequestOlderPagesNeverLoadedToo() async throws {
        store("12abc")
        try await m.load("c1")
        #expect(ids() == "abc")
        try await m.deleteConversation(seenAll("c"))
        #expect(vault.deletes == [["c1", "c"]])
        #expect(vault.vault.isEmpty)
        #expect(ids() == "")
        #expect(!m.olderAvailable("c1"), "no older page is offered any more")
        #expect(box.kept?.id == "c1" && box.kept?.ids == [])
        #expect(Set(box.feedRead.map(\.ref)) == ["a", "b", "c"], "the notifications of what went")
        #expect(box.feedRead.allSatisfy { $0.connection == "c1" && $0.kinds.contains("message.received") })
        let row = try #require(m.conversations.first)
        #expect(row.last == nil)
        #expect(row.unread == 0)
    }

    @Test func aMessageThatArrivesWhileTheDialogIsOpenStays() async throws {
        store("abc")
        try await m.load("c1")
        let seen = try seenAll("abc")
        vault.vault.append(DeleteVault.msg("d", outgoing: false))
        arrives("d")
        try await m.deleteConversation(seen)
        #expect(vault.deletes == [["c1", "c"]])
        #expect(vault.held == "d")
        #expect(ids() == "d")
        #expect(box.kept?.ids == ["d"])
        #expect(box.feedRead.allSatisfy { $0.ref != "d" && $0.ref != nil }, "its notification stays")
        #expect(m.conversations.first?.unread == 1)
    }

    @Test func aMessageTheVaultHasAndThisPhoneDoesNotStaysAndShows() async throws {
        store("abc")
        try await m.load("c1")
        store("d") // its event has not come
        try await m.deleteConversation(seenAll("abc"))
        #expect(vault.deletes.last?[1] == "c")
        #expect(ids() == "d")
    }

    @Test func aMessageThatArrivesWhileTheVaultDeletesStays() async throws {
        store("abc")
        try await m.load("c1")
        vault.onDeleted = {
            store("d")
            arrives("d")
        }
        try await m.deleteConversation(seenAll("abc"))
        #expect(ids() == "d")
    }

    /// This phone took them in as a, c, b; the vault's last one is c.
    @Test func throughIsTheLastOneInTheVaultsOrder() async throws {
        store("a")
        try await m.load("c1")
        store("bc")
        arrives("c")
        arrives("b")
        #expect(ids() == "acb")
        try await m.deleteConversation(seenAll("acb"))
        #expect(vault.deletes.last?[1] == "c")
        #expect(vault.vault.isEmpty)
        #expect(ids() == "")
    }

    @Test func nothingGoesWhenAMessageNotSeenIsBeforeAllTheOthers() async throws {
        try await m.load("c1")
        store("xa")
        arrives("a")
        let seen = try seenAll("a")
        await failsWith(.conflict) { try await m.deleteConversation(seen) }
        #expect(vault.deletes.isEmpty)
        #expect(vault.vault.count == 2)
        await m.settleRereads()
        #expect(ids() == "xa", "it is shown now")
    }

    @Test func aFailureKeepsEverything() async throws {
        store("abc")
        try await m.load("c1")
        for kind in [FailureKind.ownerCheckRequired, .network, .noResponse] {
            vault.onDelete = { throw VaultFailure(kind) }
            await failsWith(kind) { try await m.deleteConversation(seenAll("abc")) }
            #expect(ids() == "abc")
        }
        // Held already at the read: nothing is asked to be deleted.
        vault.deletes.removeAll()
        vault.onRead = { throw VaultFailure(.ownerCheckRequired) }
        await failsWith(.ownerCheckRequired) { try await m.deleteConversation(seenAll("abc")) }
        #expect(vault.deletes.isEmpty)
        #expect(ids() == "abc")
        #expect(vault.vault.count == 3)
        #expect(box.kept == nil)
    }

    /// The vault deleted, the answer was lost; the member asks again with nothing left, or with a message that came since.
    @Test func afterALostAnswerTheNextTryFindsItDone() async throws {
        store("abc")
        try await m.load("c1")
        vault.onDeleted = { throw VaultFailure(.noResponse) }
        await failsWith(.noResponse) { try await m.deleteConversation(seenAll("abc")) }
        #expect(ids() == "abc", "not known to be gone: still shown")
        store("d")
        try await m.deleteConversation(seenAll("abc"))
        #expect(vault.deletes.count == 1, "no second delete")
        #expect(vault.held == "d")
        #expect(ids() == "d")
    }

    /// A copy of the request ran again and answered `not_found` (§7.5: nothing deleted by it).
    @Test func notFoundForADeleteThatRanIsDone() async throws {
        store("abc")
        try await m.load("c1")
        vault.onDeleted = { throw DeleteVault.notFound() }
        try await m.deleteConversation(seenAll("abc"))
        #expect(vault.deletes.count == 1)
        #expect(ids() == "")
    }

    /// `through` was deleted on another device in between: the rest of what was seen goes, nothing else.
    @Test func throughGoneMeanwhileTakesTheOneBeforeIt() async throws {
        store("abc")
        try await m.load("c1")
        let seen = try seenAll("abc")
        store("d")
        vault.onDelete = {
            vault.onDelete = {}
            vault.vault.removeAll { $0.messageID == "c" }
        }
        try await m.deleteConversation(seen)
        #expect(vault.deletes.map { $0[1] } == ["c", "b"])
        #expect(vault.held == "d")
        #expect(ids() == "d")
    }

    @Test func aLockWhileTheVaultDeletesWritesNothingBack() async throws {
        store("abc")
        try await m.load("c1")
        store("d")
        vault.onDeleted = { m.forgetOpenVault() }
        try await m.deleteConversation(seenAll("abc"))
        #expect(ids() == "")
        #expect(box.kept == nil)
    }

    /// A page read before the delete lands after it: the deleted messages do not come back.
    @Test func aPageOnItsWayDoesNotBringTheMessagesBack() async throws {
        store("abc")
        try await m.load("c1")
        let seen = try seenAll("abc")
        vault.onPage = {
            vault.onPage = {}
            // The page (a, b, c) was read; the delete goes through before it is written.
            try? await m.deleteConversation(seen)
        }
        try await m.load("c1")
        #expect(ids() == "")
    }

    @Test func aConversationDeletedOnAnotherDeviceIsEmptyAtTheNextLoad() async throws {
        store("abc")
        try await m.load("c1")
        vault.vault.removeAll()
        try await m.load("c1")
        #expect(ids() == "")
    }

    // MARK: messages this phone missed (the vault sends none while the owner check holds)

    /// All of what was seen goes or nothing: a to c do not go alone, with d left behind u.
    @Test func aMissedMessageAmongThoseSeenStopsTheDelete() async throws {
        try await missing("u")
        await failsWith(.conflict) { try await m.deleteConversation(seenAll("abcd")) }
        #expect(vault.deletes.isEmpty)
        #expect(vaultIDs() == "12abcud")
        try await lookAgainAndDelete("2abcud", new: "u")
    }

    /// A: the first request ran twice and says `not_found`; the list read after it has u, and no a any more.
    @Test func aMissedMessageStaysWhenTheDeleteRanTwice() async throws {
        store("12abc")
        try await m.load("c1")
        vault.onDeleted = {
            vault.onDeleted = {}
            store("ud")
            throw DeleteVault.notFound()
        }
        await failsWith(.conflict) { try await m.deleteConversation(seenAll("abc")) }
        #expect(vault.deletes.map { $0[1] } == ["c"])
        #expect(vaultIDs() == "ud")
        try await lookAgainAndDelete("ud")
    }

    /// B: the answer was lost, u was missed and d came, and the member asks again.
    @Test func aMissedMessageStaysAfterALostAnswer() async throws {
        store("12abc")
        try await m.load("c1")
        vault.onDeleted = {
            vault.onDeleted = {}
            throw VaultFailure(.noResponse)
        }
        await failsWith(.noResponse) { try await m.deleteConversation(seenAll("abc")) }
        store("ud")
        arrives("d")
        await failsWith(.conflict) { try await m.deleteConversation(seenAll("abcd")) }
        #expect(vault.deletes.map { $0[1] } == ["c"])
        #expect(vaultIDs() == "ud")
        try await lookAgainAndDelete("ud", new: "u")
    }

    /// C: more than a page was missed: the list read ends before a.
    @Test func moreThanAPageMissedStays() async throws {
        try await missing("uvwxyz")
        await failsWith(.conflict) { try await m.deleteConversation(seenAll("abcd")) }
        #expect(vault.deletes.isEmpty)
        #expect(vaultIDs() == "12abcuvwxyzd")
        #expect(box.feedRead.isEmpty, "a to c are not deleted: their notices stay")
        #expect(m.olderAvailable("c1"), "and are the older page now")
        try await lookAgainAndDelete("vwxyzd", new: "vwxyz")
    }

    /// Another device deleted the oldest loaded message, or all of them: asked again once, with what is left.
    @Test func deletedOnAnotherDeviceIsAskedAgainOnce() async throws {
        try await missing("u")
        vault.vault.removeAll { "abc".contains($0.messageID) }
        await failsWith(.conflict) { try await m.deleteConversation(seenAll("abcd")) }
        #expect(vault.deletes.isEmpty)
        try await lookAgainAndDelete("12ud", new: "12u")
    }

    /// Everything seen is gone, and older messages the member never loaded are left: said, not taken for done.
    @Test func olderOnesLeftAreShownNotTakenForDone() async throws {
        store("12abc")
        try await m.load("c1")
        vault.vault.removeAll { "abc".contains($0.messageID) }
        await failsWith(.conflict) { try await m.deleteConversation(seenAll("abc")) }
        try await lookAgainAndDelete("12")
    }

    /// With older ones too, a lost answer is found done: what is left is only what this phone took in since.
    @Test func afterALostAnswerWithOlderPagesTheNextTryFindsItDone() async throws {
        store("12abc")
        try await m.load("c1")
        let seen = try seenAll("abc")
        vault.onDeleted = { throw VaultFailure(.noResponse) }
        await failsWith(.noResponse) { try await m.deleteConversation(seen) }
        store("d")
        arrives("d")
        try await m.deleteConversation(seen)
        #expect(ids() == "d")
        #expect(vault.deletes.count == 1)
    }

    /// `through` gone twice: nothing deleted, all is read again, and the next try works.
    @Test func aListThatKeepsChangingIsReadAgain() async throws {
        store("abcd")
        try await m.load("c1")
        try await m.loadOlder("c1")
        vault.onDelete = { vault.vault.removeLast() }
        await failsWith(.conflict) { try await m.deleteConversation(seenAll("abcd")) }
        #expect(vault.deletes.map { $0[1] } == ["d", "c"])
        vault.onDelete = {}
        await m.settleRereads()
        try await lookAgainAndDelete("ab")
    }

    /// The first load failed or still runs: one message that arrived is no conversation to delete.
    @Test func nothingIsSeenBeforeTheConversationIsLoaded() async throws {
        store("uvw")
        vault.onRead = { throw VaultFailure(.network) }
        await failsWith(.network) { try await m.load("c1") }
        store("d")
        arrives("d")
        #expect(m.seen("c1", shown: ["d"]) == nil)
        #expect(!m.isLoaded("c1"))
        vault.onRead = {}
        try await m.load("c1")
        #expect(m.isLoaded("c1"))
        #expect(m.seen("c1", shown: ["d"])?.seen == ["v", "w", "d"])
    }

    /// A lock (or a lock and unlock) while the list is read: nothing is sent from what the old session read, and nothing goes.
    @Test func aLockDuringTheReadSendsNoDelete() async throws {
        store("abc")
        try await m.load("c1")
        let seen = try seenAll("abc")
        vault.onRead = {
            vault.onRead = {}
            m.forgetOpenVault()
        }
        await #expect(throws: VaultFailure.self) { try await m.deleteConversation(seen) }
        #expect(vault.deletes.isEmpty)
        #expect(vaultIDs() == "abc")
        #expect("\(seen)" == "SeenConversation(seen: 3, oldestLoaded: false, notShown: false)", "no ids in a description")
    }

    /// An older page that comes while the dialog is open, or while the list is read, is deleted: it leaves the screen too.
    @Test func anOlderPageThatCameMeanwhileGoesFromTheScreenToo() async throws {
        for duringTheRead in [false, true] {
            vault.vault.removeAll()
            m.forgetOpenVault()
            store("123456abc")
            try await m.load("c1")
            let seen = try seenAll("abc")
            if duringTheRead {
                vault.onDelete = { try? await m.loadOlder("c1") }
            } else {
                try await m.loadOlder("c1")
                #expect(ids() == "456abc")
            }
            try await m.deleteConversation(seen)
            vault.onDelete = {}
            #expect(vault.vault.isEmpty)
            #expect(ids() == "")
            #expect(!m.olderAvailable("c1"))
        }
    }

    /// A re-read or a reload in the background puts u above d, which was displayed: no conflict yet, and u is not seen.
    @Test func whatALaterReadPutsAboveIsNotSeenUntilDisplayed() async throws {
        for reload in [false, true] {
            vault.vault.removeAll()
            m.forgetOpenVault()
            try await missing("u")
            if reload { try await m.load("c1") } else { changed() }
            await m.settleRereads()
            #expect(ids().suffix(2) == "ud", "d is held already, older pages stay")
            try await lookAgainAndDelete(ids(), new: "u")
        }
    }

    /// A first load and "load older" are the ordinary way to come by older messages: seen like all above the screen.
    @Test func aFirstLoadAndOlderPagesAreSeenAsBefore() async throws {
        store("123ab")
        store("c")
        arrives("c")
        try await m.load("c1")
        #expect(ids() == "abc")
        #expect(try seenAll("c").notShown == nil)
        try await m.loadOlder("c1")
        #expect(try seenAll("c").notShown == nil)
        // Pages moved by a new message: the re-read brings older ones below the oldest loaded with it.
        store("d")
        arrives("d")
        changed()
        await m.settleRereads()
        try await lookAgainAndDelete(ids())
    }

    @Test func aLockForgetsWhatWasPutAbove() async throws {
        try await missing("u")
        changed()
        await m.settleRereads()
        #expect(try seenAll("d").notShown == "u")
        m.forgetOpenVault()
        try await m.load("c1")
        #expect(try seenAll("d").notShown == nil)
    }

    /// The oldest loaded message deleted by itself: the next of its page takes its place, so the rest goes at the first try.
    @Test func afterTheOldestLoadedMessageWasDeletedAloneTheConversationGoesAtOnce() async throws {
        store("12abc")
        try await m.load("c1")
        try await m.delete("c1", messageID: "a")
        try await m.delete("c1", messageID: "b")
        #expect(ids() == "c")
        try await m.deleteConversation(seenAll("c"))
        #expect(vault.deletes.map { $0[1] } == ["c"])
        #expect(vault.vault.isEmpty)
    }

    /// Not past what the vault gave with it: u was missed, and d is not the oldest loaded one.
    @Test func afterAllOfTheOldestPageWasDeletedAMissedMessageIsNotTakenForAnOlderOne() async throws {
        try await missing("u")
        for id in ["b", "a", "c"] { try await m.delete("c1", messageID: id) }
        #expect(ids() == "d")
        await failsWith(.conflict) { try await m.deleteConversation(seenAll("d")) }
        #expect(vault.deletes.isEmpty)
        try await lookAgainAndDelete("12ud", new: "12u")
    }
}
