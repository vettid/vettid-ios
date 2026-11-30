import Foundation

/// What one `device.pair.create` answered.
enum PairAnswer {
    /// A code or a link, ready to show.
    case shown(PairingCode)
    /// A `form: "code"` answer without `code`: the vault's cached copy of an answer (VAULT-MESSAGING 0.94.1 §6.7.2 step 6), by id.
    case codeless(String)
}

/// The reading of a code pairing's answer that needs no state (VAULT-MESSAGING §6.7.2, §10.3; ANDROID-PLAN 0.1.143): the code, the
/// relay. The phone derives nothing: it checks what it is given and groups it as `XXXX-XXXX`.
enum PairCodeForm {
    /// The alphabet of a pairing code (ENROLLMENT-CODES §3.1: no 0, 1, I, L or O).
    private static let codeSymbols = Set("23456789ABCDEFGHJKMNPQRSTUVWXYZ")

    /// [raw] as `XXXX-XXXX`: 8 symbols of the alphabet, with or without the hyphen after the fourth. Nothing is changed, only grouped.
    static func typedCode(_ raw: String) -> String? {
        let symbols = Array(raw.count == 9 && raw.dropFirst(4).first == "-" ? raw.prefix(4) + raw.dropFirst(5) : Substring(raw))
        guard symbols.count == 8, symbols.allSatisfy(codeSymbols.contains) else { return nil }
        return String(symbols.prefix(4)) + "-" + String(symbols.suffix(4))
    }

    /// `r` (the relay's canonical base URL, §6.7.2) without `https://`: the host and `:port` the member types into the device. Nil
    /// when `r` is not `https://host` or `https://host:port` (a path, user information, an IP literal's brackets or another
    /// scheme is not what the vault emits).
    static func relayText(_ r: String?) -> String? {
        guard let r, r.hasPrefix("https://") else { return nil }
        let rest = String(r.dropFirst("https://".count))
        let parts = rest.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count <= 2, let host = parts.first, !host.isEmpty else { return nil }
        // Labels of lower-case ASCII letters, digits and hyphens, none empty and none starting or ending with a hyphen (so no leading,
        // trailing or doubled dot): what the vault's DNS names are.
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        // An IP address literal is refused (§6.7.2): an IPv4 address ends in digits, which no DNS name's last label (a TLD) does.
        // (An IPv6 literal has brackets and colons, refused above.)
        if let last = labels.last, last.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) { return nil }
        for label in labels {
            guard !label.isEmpty, label.first != "-", label.last != "-",
                  label.utf8.allSatisfy({ ($0 >= 0x61 && $0 <= 0x7A) || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x2D })
            else { return nil }
        }
        // The port the vault writes is canonical: digits with no leading zero, never 443 (the default, which `r` leaves out).
        if parts.count == 2 {
            let digits = parts[1]
            guard digits.first != "0", digits.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }), let port = Int(digits),
                  (1...65_535).contains(port), port != 443 else { return nil }
        }
        return rest
    }

    /// Whether the relay text [shown] is the app's built-in relay [builtIn] (a base URL; `:443` is the default port).
    static func sameRelay(_ shown: String, _ builtIn: String?) -> Bool {
        guard var b = builtIn?.lowercased(), b.hasPrefix("https://") else { return false }
        b.removeFirst("https://".count)
        while b.hasSuffix("/") { b.removeLast() }
        func plain(_ s: String) -> String { s.hasSuffix(":443") ? String(s.dropLast(4)) : s }
        return plain(shown) == plain(b)
    }
}
