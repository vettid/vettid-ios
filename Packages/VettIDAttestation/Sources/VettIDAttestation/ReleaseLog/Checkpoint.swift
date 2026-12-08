import CryptoKit
import Foundation
import VettIDCrypto

// The note is a String (valid UTF-8) split only at ASCII bytes (newline, space), so `String(decoding:)` of a slice
// cannot lose anything here.
// swiftlint:disable optional_data_string_conversion

/// A Rekor v1 checkpoint: a signed note (VAULT-MESSAGING §11.10.1 "The release log check", step 5). Its text is the
/// origin, the tree size in decimal and the root hash in base64, each on its own line, optionally followed by more
/// non-empty lines; then a blank line; then signature lines `— <name> <base64(4-byte key ID || signature)>`.
struct Checkpoint {
    struct SignatureLine {
        let name: String
        let keyID: [UInt8]
        let signature: [UInt8]
    }

    let origin: String
    let size: UInt64
    let rootHash: [UInt8]
    /// The signed text: every line above the blank line, each ending in a newline.
    let text: [UInt8]
    let signatures: [SignatureLine]

    private static let dash: [UInt8] = Array("— ".utf8) // U+2014 and a space

    static func parse(_ note: String) throws(ReleaseLogFailure) -> Checkpoint {
        let b = Array(note.utf8)
        guard let blank = firstBlankLine(b) else { throw .checkpointMalformed }
        let text = Array(b[...blank]) // up to and including the newline that ends the last text line
        let lines = text.split(separator: 0x0A, omittingEmptySubsequences: false).dropLast().map { Array($0) }
        guard lines.count >= 3, lines.allSatisfy({ !$0.isEmpty }) else { throw .checkpointMalformed }
        guard let size = decimal(lines[1]),
              let root = try? Base64s.decodeStd(String(decoding: lines[2], as: UTF8.self), 32)
        else { throw .checkpointMalformed }

        let rest = Array(b[(blank + 2)...])
        guard !rest.isEmpty, rest.last == 0x0A else { throw .checkpointMalformed }
        var sigs: [SignatureLine] = []
        for line in rest.split(separator: 0x0A, omittingEmptySubsequences: false).dropLast() {
            sigs.append(try signatureLine(Array(line)))
        }
        return Checkpoint(
            origin: String(decoding: lines[0], as: UTF8.self), size: size, rootHash: root, text: text, signatures: sigs
        )
    }

    /// Verifies this checkpoint under the log key of [host] (ECDSA P-256): the origin is `<host> - <tree ID>`, and
    /// exactly one signature line is named by the bare host with the key's ID, and verifies.
    func verify(host: String, key: P256.Signing.PublicKey, spki: [UInt8]) throws(ReleaseLogFailure) {
        // Compared as UTF-8 bytes, never as Strings (which equate canonically equivalent text).
        let prefix = Array((host + " - ").utf8)
        let o = Array(origin.utf8)
        guard o.starts(with: prefix) else { throw .checkpointOrigin }
        let treeID = o.dropFirst(prefix.count)
        guard !treeID.isEmpty, treeID.allSatisfy({ (0x30...0x39).contains($0) }) else { throw .checkpointOrigin }
        let keyID = Array(Bytes.sha256(spki).prefix(4))
        let matching = signatures.filter { $0.name.sameBytes(host) && $0.keyID == keyID }
        guard !matching.isEmpty else { throw .checkpointKeyID }
        guard matching.count == 1 else { throw .checkpointTwoSignatures }
        guard EcdsaDer.verify(der: matching[0].signature, message: text, key: key) else { throw .checkpointSignature }
    }

    /// The index of the first newline that is followed by another one.
    private static func firstBlankLine(_ b: [UInt8]) -> Int? {
        guard b.count >= 2 else { return nil }
        for i in 0..<(b.count - 1) where b[i] == 0x0A && b[i + 1] == 0x0A { return i }
        return nil
    }

    private static func signatureLine(_ l: [UInt8]) throws(ReleaseLogFailure) -> SignatureLine {
        guard l.starts(with: dash) else { throw .checkpointMalformed }
        let fields = l.dropFirst(dash.count).split(separator: 0x20, omittingEmptySubsequences: false)
        guard fields.count == 2, !fields[0].isEmpty,
              let blob = try? Base64s.decodeStd(String(decoding: fields[1], as: UTF8.self)), blob.count > 4
        else { throw .checkpointMalformed }
        return SignatureLine(
            name: String(decoding: fields[0], as: UTF8.self), keyID: Array(blob.prefix(4)), signature: Array(blob.dropFirst(4))
        )
    }

    /// A decimal number with no sign or leading zero.
    private static func decimal(_ b: [UInt8]) -> UInt64? {
        guard !b.isEmpty, b.count <= 19, b.allSatisfy({ (0x30...0x39).contains($0) }), b.count == 1 || b[0] != 0x30 else {
            return nil
        }
        return UInt64(String(decoding: b, as: UTF8.self))
    }
}

// swiftlint:enable optional_data_string_conversion
