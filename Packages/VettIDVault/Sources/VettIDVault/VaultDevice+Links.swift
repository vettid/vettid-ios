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
    /// The links kept in ``VaultRecord/followedLinks``.
    static let maxFollowedLinks = 64

    /// What a vault's links lead to, resolved without changing anything.
    struct ResolvedLinks {
        let ik: [UInt8]
        let kem: KemPublicKey?
        /// The links not followed before, in order.
        let fresh: [Rotation]
    }

    private static func b64(_ b: [UInt8]) -> String { Base64s.encodeStd(b) }

    /// Resolves [links] against the stored `ik` of the vault: every link must verify (both signatures, rule C); leading links
    /// already followed are skipped (a link already followed, or one that leads to the `ik` the device holds); the first one
    /// left starts at the stored `ik`, each next at the previous `new_ik`; no `new_ik` is a key the device or the chain
    /// already left; a key the device left has one successor. Else a `CryptoError`: nothing is changed in any case. Callers
    /// hold ``mem``.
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
            if fresh.isEmpty {
                if try Self.alreadyFollowed(l, stored: stored, followed) { continue }
            } else if followed.contains(where: { $0.old == old }) {
                throw CryptoError.protocolViolation("second successor")
            }
            if left.contains(new) { throw CryptoError.protocolViolation("rollback") }
            fresh.append(l)
            left.insert(old)
        }
        return ResolvedLinks(ik: fresh.last?.newIk ?? stored, kem: fresh.last?.newKem, fresh: fresh)
    }

    /// Whether a leading link was followed before and is skipped: it is one the device followed, or it leads to the `ik` the
    /// device holds. One from a key the device left to another successor is refused; so is a first link that does not start
    /// at the stored `ik`.
    private static func alreadyFollowed(_ l: Rotation, stored: [UInt8], _ followed: [FollowedLink]) throws -> Bool {
        let (old, new) = (b64(l.oldIk), b64(l.newIk))
        if followed.contains(FollowedLink(old: old, new: new)) { return true }
        if followed.contains(where: { $0.old == old }) { throw CryptoError.protocolViolation("second successor") }
        if l.newIk == stored { return true }
        guard l.oldIk == stored else { throw CryptoError.signature("rotation chain") }
        return false
    }

    /// Takes over [r]: the vault's `ik` and KEM key move, its links are remembered, and every answer awaiting `hs.fin` that
    /// is pinned to another `ik` is dropped with its `hs.resp` not yet deposited, in the same write; [keeping] is the answer
    /// whose `hs.init` made the change (it pins the new `ik`). Callers hold ``mem``.
    func adoptVaultLinksLocked(_ r: ResolvedLinks, keeping: Responder? = nil) {
        guard !r.fresh.isEmpty else { return }
        var list = st.vault?.followedLinks ?? []
        list.append(contentsOf: r.fresh.map { FollowedLink(old: Self.b64($0.oldIk), new: Self.b64($0.newIk)) })
        if list.count > Self.maxFollowedLinks { list.removeFirst(list.count - Self.maxFollowedLinks) }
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
