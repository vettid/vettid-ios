import CryptoKit
import Foundation

/// ECDSA P-256 signatures in strict ASN.1 DER (VAULT-MESSAGING §11.10.1 "The release log check"): exactly
/// `SEQUENCE { INTEGER r, INTEGER s }` with definite short-form lengths, each integer positive and minimally encoded,
/// both in [1, n − 1], nothing after the sequence. Any other encoding of the same r and s is refused.
enum EcdsaDer {
    /// The order n of P-256, big-endian.
    static let order: [UInt8] = [
        0xFF, 0xFF, 0xFF, 0xFF, 0x00, 0x00, 0x00, 0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
        0xBC, 0xE6, 0xFA, 0xAD, 0xA7, 0x17, 0x9E, 0x84, 0xF3, 0xB9, 0xCA, 0xC2, 0xFC, 0x63, 0x25, 0x51,
    ]
    /// ⌊n / 2⌋: a signature is low s when s ≤ this.
    static let halfOrder: [UInt8] = [
        0x7F, 0xFF, 0xFF, 0xFF, 0x80, 0x00, 0x00, 0x00, 0x7F, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
        0xDE, 0x73, 0x7D, 0x56, 0xD3, 0x8B, 0xCF, 0x42, 0x79, 0xDC, 0xE5, 0x61, 0x7E, 0x31, 0x92, 0xA8,
    ]

    /// r || s, 32 bytes each, of a strict DER signature; nil for anything else.
    static func raw(_ der: [UInt8]) -> [UInt8]? {
        // 2 + 2 × (2 + 33) bytes at most, so the sequence's length is always short form.
        guard der.count >= 8, der.count <= 72, der[0] == 0x30, Int(der[1]) == der.count - 2 else { return nil }
        var i = 2
        guard let r = integer(der, &i), let s = integer(der, &i), i == der.count else { return nil }
        return r + s
    }

    /// One INTEGER at [i], as 32 big-endian bytes, advancing [i] past it.
    private static func integer(_ b: [UInt8], _ i: inout Int) -> [UInt8]? {
        guard i + 2 <= b.count, b[i] == 0x02 else { return nil }
        let len = Int(b[i + 1])
        guard len >= 1, len <= 33, i + 2 + len <= b.count else { return nil }
        var v = Array(b[(i + 2)..<(i + 2 + len)])
        i += 2 + len
        guard v[0] & 0x80 == 0 else { return nil } // negative
        if v[0] == 0 {
            guard v.count > 1, v[1] & 0x80 != 0 else { return nil } // a leading zero only before a high bit
            v.removeFirst()
        }
        guard v.count <= 32 else { return nil }
        let padded = [UInt8](repeating: 0, count: 32 - v.count) + v
        guard padded.contains(where: { $0 != 0 }), less(padded, order) else { return nil }
        return padded
    }

    /// Whether the s of r || s is at most n / 2.
    static func isLowS(_ raw: [UInt8]) -> Bool {
        guard raw.count == 64 else { return false }
        return !less(halfOrder, Array(raw[32...]))
    }

    /// Verifies a strict DER signature over SHA-256 of [message].
    static func verify(der: [UInt8], message: [UInt8], key: P256.Signing.PublicKey) -> Bool {
        guard let raw = raw(der), let sig = try? P256.Signing.ECDSASignature(rawRepresentation: raw) else { return false }
        return key.isValidSignature(sig, for: message)
    }

    /// a < b, both 32 big-endian bytes.
    static func less(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        for (x, y) in zip(a, b) where x != y { return x < y }
        return false
    }
}
