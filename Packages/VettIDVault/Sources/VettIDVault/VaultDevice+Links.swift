import Foundation
import VettIDCrypto

// The links of the vault's identity (VAULT-MESSAGING §3.4, §3.4.1): an `identity.rotate` and the `rotations` of the vault's
// rekey `hs.init` (S8). A device or agent follows a rekey's links when it answers the `hs.init`, in the write that stores
// the answer, not at the `hs.fin` (§3.4.1 "A device or agent and its vault's links", 0.101.11). Whenever the vault's `ik`
// moves, by any message, every answer awaiting `hs.fin` that is pinned to another `ik` is dropped in the same write (H5).
//
// Rule C (§3.4.1) is judged as the desktop judges it (vettid-desktop `vettid-vms` `rotation.rs`, `judge` and `observe`):
// over every link that verifies, first, whatever else is wrong with the message; a second successor of one of the vault's
// keys is a conflict (recorded, the first successor stays, the other is refused; between a vault and its own device nothing
// suspends); a valid link not followed is kept as seen. A late or repeated message of a chain changes nothing.
extension VaultDevice {
    /// What a vault's links lead to, resolved without changing anything.
    struct ResolvedLinks {
        let ik: [UInt8]
        let kem: KemPublicKey?
        /// The links not followed before, in order.
        let fresh: [Rotation]
        /// Every link was followed before, and the last of them ends at an earlier key than the one the device holds: the
        /// chain is a late copy (§3.4.1: skipped links lead up to the key held).
        var endsEarlier = false
    }

    /// The most seen links kept (§3.4.1 rule C).
    static let maxSeenLinks = 32

    /// What judging the links of a message found. Nothing is changed by judging; ``recordLinksLocked(_:)`` keeps what is to
    /// be kept.
    struct LinkVerdict {
        /// The keys to take (a message that was judged to be followed), or nil: nothing to follow.
        var resolved: ResolvedLinks?
        /// Why the message is refused.
        var error: CryptoError?
        /// The second successor found: the first is kept, this one is refused.
        var conflict: KeyConflict?
        /// The whole list of seen links to store, whatever the outcome, in place of the one stored.
        var seen: [FollowedLink]
    }

    private static func b64(_ b: [UInt8]) -> String { Base64s.encodeStd(b) }

    private static func entry(_ l: Rotation) -> FollowedLink {
        FollowedLink(old: b64(l.oldIk), new: b64(l.newIk), kem: b64(l.newKem.bytes))
    }

    /// Judges [links] of a message against the keys held (nothing changes): rule C first over every link that verifies, in
    /// order, whatever else is wrong with the message (a link that does not verify counts for nothing); then a link that does
    /// not verify refuses the message; then, when [follow], the links must join and repeat no key, leading links followed
    /// before are skipped, the first one left starts at the stored `ik` and reaches no key the device held. Callers hold ``mem``.
    func judgeLinksLocked(_ links: [Rotation], follow: Bool) throws -> LinkVerdict {
        guard let v = st.vault else { throw CryptoError.protocolViolation("identity") }
        let stored = v.ik
        let followed = v.followedLinks ?? []
        let kept = Self.pruneSeen(v.seenLinks ?? [], stored: stored, followed: followed)
        guard !links.isEmpty, links.count <= 32 else {
            return LinkVerdict(error: .format("rotations"), seen: kept)
        }
        // 1. Rule C.
        let found = Self.ruleC(links, stored: stored, followed: followed, kept: kept, said: v.shownConflicts ?? [])
        let (added, fault, conflict) = (found.added, found.fault, found.conflict)
        let candidates = kept + added
        let refused: (CryptoError) -> LinkVerdict = {
            LinkVerdict(error: $0, conflict: conflict, seen: Self.pruneSeen(candidates, stored: stored, followed: followed))
        }
        if conflict != nil || found.said { return refused(.protocolViolation("second successor")) }
        if let fault { return refused(fault) }
        if !follow { return LinkVerdict(seen: Self.pruneSeen(candidates, stored: stored, followed: followed)) }
        // 3. Following.
        do {
            return try followVerdict(links, v, candidates)
        } catch let e as CryptoError {
            return refused(e)
        }
    }

    /// What rule C found: the links to keep as seen, the first fault of a link that does not verify, a second successor.
    private struct RuleC {
        let added: [FollowedLink]
        let fault: CryptoError?
        /// The first second successor not said to the member before: judging stopped there.
        let conflict: KeyConflict?
        /// A second successor that was said before was found (judging went on past it); the message is refused all the same.
        var said = false
    }

    /// Rule C over every link that verifies: a link from one of the vault's keys (the one held, those followed and the new key of
    /// each link seen or found) whose key already has another successor, followed, seen or found in this message, is a conflict
    /// (the first stays, this one is refused; judging stops, unless it was said before); one with no successor yet is a successor
    /// and is kept as seen while there is a place. A link from any other key is neither. The links are gone over again for as long as
    /// one found a key of the vault's (the order of a message does not matter), and all the links of the message are compared,
    /// kept or not: the cap of 32 limits only what is stored. The first fault of a link that does not verify is returned too.
    private static func ruleC(
        _ links: [Rotation], stored: String, followed: [FollowedLink], kept: [FollowedLink], said shown: [KeyConflict]
    ) -> RuleC {
        var ours = Set([stored] + followed.flatMap { [$0.old, $0.new] } + kept.map(\.new))
        var successors = (followed + kept).map { ($0.old, $0.new) }
        var added: [FollowedLink] = []
        var fault: CryptoError?
        var said = false
        var valid: [FollowedLink] = []
        for l in links {
            do { try l.verify() } catch {
                fault = fault ?? (error as? CryptoError ?? .signature("rotation"))
                continue
            }
            valid.append(entry(l))
        }
        var passed = Set<Int>() // the links whose conflict was said before
        var changed = true
        while changed {
            changed = false
            for (i, e) in valid.enumerated() where ours.contains(e.old) && !passed.contains(i) {
                if let first = successors.first(where: { $0.0 == e.old }) {
                    guard first.1 != e.new else { continue }
                    // One said already (and cleared) is passed: a different one further on is still looked for.
                    if shown.contains(where: { $0.old == e.old && $0.second == e.new }) {
                        said = true
                        passed.insert(i)
                        continue
                    }
                    return RuleC(added: added, fault: fault, conflict: KeyConflict(old: e.old, first: first.1, second: e.new), said: said)
                }
                successors.append((e.old, e.new))
                ours.insert(e.new)
                if kept.count + added.count < maxSeenLinks { added.append(e) }
                changed = true
            }
        }
        return RuleC(added: added, fault: fault, conflict: nil, said: said)
    }

    private func followVerdict(_ links: [Rotation], _ v: VaultRecord, _ candidates: [FollowedLink]) throws -> LinkVerdict {
        let stored = try Base64s.decodeStd(v.ik)
        let followed = v.followedLinks ?? []
        var keys = [links[0].oldIk]
        for (i, l) in links.enumerated() {
            if i > 0, l.oldIk != links[i - 1].newIk { throw CryptoError.signature("rotation chain") }
            // A chain that comes back to a key it has left (the vector's `ik_rollback`).
            if keys.contains(l.newIk) { throw CryptoError.protocolViolation("rollback") }
            keys.append(l.newIk)
        }
        let skipped = links.prefix { l in followed.contains { $0 == Self.entry(l) } }.count
        if skipped == links.count {
            // Every link was followed before: a late copy; one that ends at an earlier key than the one held is refused where
            // the caller needs the key held (``ResolvedLinks/endsEarlier``).
            var r = ResolvedLinks(ik: stored, kem: try KemPublicKey.parse(try Base64s.decodeStd(v.kem)), fresh: [])
            r.endsEarlier = links.last?.newIk != stored
            return LinkVerdict(resolved: r, seen: Self.pruneSeen(candidates, stored: v.ik, followed: followed))
        }
        var held = Set(([v.ik] + followed.flatMap { [$0.old, $0.new] }))
        var cur = stored
        var fresh: [Rotation] = []
        for l in links[skipped...] {
            if l.oldIk != cur {
                // A key the device left, with another successor than the one it followed, is a second successor.
                throw followed.contains { $0.old == Self.b64(l.oldIk) } ? CryptoError.protocolViolation("second successor")
                    : CryptoError.signature("rotation chain")
            }
            if held.contains(Self.b64(l.newIk)) { throw CryptoError.protocolViolation("rollback") }
            held.insert(Self.b64(l.newIk))
            cur = l.newIk
            fresh.append(l)
        }
        let last = fresh[fresh.count - 1]
        var after = v
        after.followedLinks = followed + fresh.map(Self.entry)
        after.ik = Self.b64(last.newIk)
        let seen = Self.pruneSeen(candidates, stored: after.ik, followed: after.followedLinks ?? [])
        return LinkVerdict(resolved: ResolvedLinks(ik: last.newIk, kem: last.newKem, fresh: fresh), seen: seen)
    }

    /// The seen links to keep of [links] (the stored ones first): not followed, one per old key, none from a key with a followed
    /// successor, each from one of the vault's keys or the new key of a link kept before it, at most 32.
    static func pruneSeen(_ links: [FollowedLink], stored: String, followed: [FollowedLink]) -> [FollowedLink] {
        var reached = Set([stored] + followed.flatMap { [$0.old, $0.new] })
        var kept: [FollowedLink] = []
        while true {
            let before = kept.count
            for l in links {
                if kept.count >= maxSeenLinks { return kept }
                let taken = followed.contains { $0.old == l.old } || kept.contains { $0.old == l.old }
                if taken || !reached.contains(l.old) { continue }
                kept.append(l)
                reached.insert(l.new)
            }
            if kept.count == before { return kept }
        }
    }

    /// Keeps what judging found that is kept whatever the outcome: the seen links and a conflict (the first one recorded
    /// stays). Callers hold ``mem``.
    func recordLinksLocked(_ v: LinkVerdict) {
        st.vault?.seenLinks = v.seen
        // The first conflict recorded stays; one already shown and cleared by a replacement of the vault's keys (same old key,
        // same second successor) is refused all the same but raises nothing again (chosen; not in the spec).
        guard let c = v.conflict, st.vault?.keyConflict == nil else { return }
        var shown = st.vault?.shownConflicts ?? []
        guard !shown.contains(where: { $0.old == c.old && $0.second == c.second }) else { return }
        shown.append(c)
        st.vault?.shownConflicts = Array(shown.suffix(32))
        st.vault?.keyConflict = c
    }

    /// What [links] lead to, judged as above and changing nothing: the keys to take (every link followed before: the stored
    /// ones), or the refusal. Callers hold ``mem``.
    func resolveVaultLinksLocked(_ links: [Rotation]) throws -> ResolvedLinks {
        let v = try judgeLinksLocked(links, follow: true)
        if let e = v.error { throw e }
        guard let r = v.resolved else { throw CryptoError.protocolViolation("identity") }
        return r
    }

    /// Takes over [r]: the vault's `ik` and KEM key move, its links are remembered, and every answer awaiting `hs.fin` that
    /// is pinned to another `ik` is dropped with its `hs.resp` not yet deposited, in the same write; [keeping] is the answer
    /// whose `hs.init` made the change (it pins the new `ik`); [ts] is the message's time. Callers hold ``mem``.
    func adoptVaultLinksLocked(_ r: ResolvedLinks, at ts: Date = Date(), keeping: Responder? = nil) {
        guard !r.fresh.isEmpty else { return }
        st.vault?.keysMovedMs = Self.ms(ts)
        var list = st.vault?.followedLinks ?? []
        list.append(contentsOf: r.fresh.map {
            FollowedLink(old: Self.b64($0.oldIk), new: Self.b64($0.newIk), kem: Self.b64($0.newKem.bytes))
        })
        st.vault?.followedLinks = list
        st.vault?.ik = Self.b64(r.ik)
        // A link of the vault followed that was not seen when the replacement was asked for, from a message no older than the request
        // (60 s allowed for the clocks), is the vault's own replacement: it ends the conflict the replacement was asked for, also when
        // the answer was lost, after a restart too (chosen; not in the spec). A link only seen, not followed, ends nothing.
        let (asked, standing, since) = (st.vault?.replacing, st.vault?.keyConflict, st.vault?.replacingMs ?? 0)
        let seenThen = Set(st.vault?.replacingSeen ?? [])
        let isNew = r.fresh.contains { !seenThen.contains(Self.b64($0.oldIk) + ">" + Self.b64($0.newIk)) }
        if let asked, standing == asked, isNew, Self.ms(ts) + 60_000 > since {
            st.vault?.keyConflict = nil
            st.vault?.replacing = nil
            st.vault?.replacingMs = nil
            st.vault?.replacingSeen = nil
        }
        if let kem = r.kem { st.vault?.kem = Self.b64(kem.bytes) }
        let gone = awaiting.filter { $0.resp !== keeping && $0.resp.pinnedIk != r.ik }
        for a in gone {
            a.resp.abort()
            unsavedResps.remove(ObjectIdentifier(a.resp))
        }
        awaiting.removeAll { a in gone.contains { $0.resp === a.resp } }
    }
}
