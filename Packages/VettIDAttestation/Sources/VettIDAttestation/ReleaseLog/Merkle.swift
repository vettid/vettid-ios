import Foundation
import VettIDCrypto

/// Merkle tree hashing and inclusion proofs (RFC 9162 §2.1), as the Rekor log builds its tree.
enum Merkle {
    static func leafHash(_ data: [UInt8]) -> [UInt8] { Bytes.sha256([0x00], data) }

    static func nodeHash(_ left: [UInt8], _ right: [UInt8]) -> [UInt8] { Bytes.sha256([0x01], left, right) }

    /// The root hash that [path] proves for [leaf] at [index] in a tree of [size] leaves (RFC 9162 §2.1.3.2), or nil
    /// when the proof cannot be one: an index outside the tree, a hash that is not 32 bytes, or a path of the wrong
    /// length.
    static func root(leaf: [UInt8], index: UInt64, size: UInt64, path: [[UInt8]]) -> [UInt8]? {
        guard index < size, leaf.count == 32 else { return nil }
        var fn = index
        var sn = size - 1
        var r = leaf
        for p in path {
            guard p.count == 32, sn != 0 else { return nil }
            if fn & 1 == 1 || fn == sn {
                r = nodeHash(p, r)
                while fn & 1 == 0, fn != 0 {
                    fn >>= 1
                    sn >>= 1
                }
            } else {
                r = nodeHash(r, p)
            }
            fn >>= 1
            sn >>= 1
        }
        return sn == 0 ? r : nil
    }
}
