import Foundation
import VettIDCrypto

// The links of the vault's identity (VAULT-MESSAGING §3.4, §3.4.1): an `identity.rotate` and the `rotations` of the vault's
// rekey `hs.init` (S8). A device or agent follows a rekey's links when it answers the `hs.init`, in the write that stores
// the answer, not at the `hs.fin` (§3.4.1 "A device or agent and its vault's links", 0.101.11). Whenever the vault's `ik`
// moves, by any message, every answer awaiting `hs.fin` that is pinned to another `ik` is dropped in the same write (H5).
//
// Not here (a later part): several key changes with late or repeated messages, a second successor judged as rule C
// does (a conflict recorded, the vault suspended), ending answers under the old key, the day-long warning. A second,
// different successor of a key the device left is refused for now, and nothing moves.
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

    private static func b64(_ b: [UInt8]) -> String { Base64s.encodeStd(b) }

    /// Resolves [links] against the stored `ik` of the vault: every link must verify (both signatures, rule C); leading links
    /// in the record are skipped (they are in ``VaultRecord/followedLinks``); the first one left starts at the stored
    /// `ik`, each next at the previous `new_ik`; no `new_ik` is a key the device or the chain already left (an `ik` the
    /// device left never comes back); a key the device left has one successor. Else a `CryptoError`: nothing is changed in
    /// any case. When links were given and all were followed, the KEM key is the stored one. Callers hold ``mem``.
    func resolveVaultLinksLocked(_ links: [Rotation]) throws -> ResolvedLinks {
        guard let v = st.vault else { throw CryptoError.protocolViolation("identity") }
        let stored = try Base64s.decodeStd(v.ik)
        guard !links.isEmpty else { return ResolvedLinks(ik: stored, kem: nil, fresh: []) }
        guard links.count <= 32 else { throw CryptoError.signature("rotation chain") }
        for l in links { try l.verify() }
        let followed = v.followedLinks ?? []
        var left = Set(followed.map(\.old))
        var fresh: [Rotation] = []
        var previousNew: [UInt8]?
        for l in links {
            if let p = previousNew, p != l.oldIk { throw CryptoError.signature("rotation chain") }
            previousNew = l.newIk
            let (old, new) = (Self.b64(l.oldIk), Self.b64(l.newIk))
            if fresh.isEmpty, try Self.followedBefore(l, stored: stored, followed, left) { continue }
            if left.contains(new) { throw CryptoError.protocolViolation("rollback") }
            fresh.append(l)
            left.insert(old)
        }
        let kem = try fresh.last?.newKem ?? KemPublicKey.parse(try Base64s.decodeStd(v.kem))
        let earlier = fresh.isEmpty && links.last?.newIk != stored
        return ResolvedLinks(ik: fresh.last?.newIk ?? stored, kem: kem, fresh: fresh, endsEarlier: earlier)
    }

    /// A leading link: true when the device followed it (it is skipped); one from a key the device left to another successor
    /// is refused, and so is a first link that does not start at the stored `ik`.
    private static func followedBefore(_ l: Rotation, stored: [UInt8], _ followed: [FollowedLink], _ left: Set<String>) throws -> Bool {
        let old = b64(l.oldIk)
        // Recorded when old_ik, new_ik and new_kem are all the same (§3.4); another KEM key is a second successor.
        if followed.contains(where: { $0.old == old && $0.new == b64(l.newIk) && $0.kem == b64(l.newKem.bytes) }) { return true }
        if left.contains(old) { throw CryptoError.protocolViolation("second successor") }
        guard l.oldIk == stored else { throw CryptoError.signature("rotation chain") }
        return false
    }

    /// Takes over [r]: the vault's `ik` and KEM key move, its links are remembered, and every answer awaiting `hs.fin` that
    /// is pinned to another `ik` is dropped with its `hs.resp` not yet deposited, in the same write; [keeping] is the answer
    /// whose `hs.init` made the change (it pins the new `ik`). Callers hold ``mem``.
    func adoptVaultLinksLocked(_ r: ResolvedLinks, keeping: Responder? = nil) {
        guard !r.fresh.isEmpty else { return }
        var list = st.vault?.followedLinks ?? []
        list.append(contentsOf: r.fresh.map {
            FollowedLink(old: Self.b64($0.oldIk), new: Self.b64($0.newIk), kem: Self.b64($0.newKem.bytes))
        })
        st.vault?.followedLinks = list
        st.vault?.ik = Self.b64(r.ik)
        if let kem = r.kem { st.vault?.kem = Self.b64(kem.bytes) }
        let gone = awaiting.filter { $0.resp !== keeping && $0.resp.pinnedIk != r.ik }
        for a in gone {
            a.resp.abort()
            unsavedResps.remove(ObjectIdentifier(a.resp))
        }
        awaiting.removeAll { a in gone.contains { $0.resp === a.resp } }
    }
}
