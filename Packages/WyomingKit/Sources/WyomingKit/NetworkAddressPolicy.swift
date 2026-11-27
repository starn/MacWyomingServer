import Foundation

/// Filtre des adresses distantes. Wyoming n'a ni chiffrement ni authentification :
/// par défaut on n'accepte que la boucle locale et les plages privées du réseau local.
public struct NetworkAddressPolicy: Sendable, Equatable {
    public enum Mode: String, Sendable, Equatable, CaseIterable {
        /// Boucle locale + RFC 1918 + lien local + IPv6 ULA (fc00::/7).
        case localNetworkOnly
        /// Uniquement les adresses listées dans `allowedAddresses` (+ boucle locale).
        case allowList
    }

    public var mode: Mode
    /// Adresses textuelles (IPv4 « 192.168.1.10 » ou IPv6) autorisées en mode `allowList`.
    public var allowedAddresses: [String]

    public init(mode: Mode = .localNetworkOnly, allowedAddresses: [String] = []) {
        self.mode = mode
        self.allowedAddresses = allowedAddresses
    }

    /// - Parameter bytes: adresse brute (4 octets IPv4 ou 16 octets IPv6), ordre réseau.
    public func allows(addressBytes bytes: [UInt8]) -> Bool {
        let normalized = Self.unmapIPv4(bytes)
        if Self.isLoopback(normalized) { return true }
        switch mode {
        case .localNetworkOnly:
            return Self.isPrivate(normalized)
        case .allowList:
            return allowedAddresses.contains { candidate in
                guard let parsed = Self.parse(candidate) else { return false }
                return Self.unmapIPv4(parsed) == normalized
            }
        }
    }

    static func unmapIPv4(_ b: [UInt8]) -> [UInt8] {
        // ::ffff:a.b.c.d
        if b.count == 16, b[0..<10].allSatisfy({ $0 == 0 }), b[10] == 0xFF, b[11] == 0xFF {
            return Array(b[12..<16])
        }
        return b
    }

    static func isLoopback(_ b: [UInt8]) -> Bool {
        if b.count == 4 { return b[0] == 127 }
        if b.count == 16 { return b[0..<15].allSatisfy { $0 == 0 } && b[15] == 1 }
        return false
    }

    static func isPrivate(_ b: [UInt8]) -> Bool {
        if b.count == 4 {
            switch (b[0], b[1]) {
            case (10, _): return true
            case (172, 16...31): return true
            case (192, 168): return true
            case (169, 254): return true  // lien local
            case (100, 64...127): return true  // CGNAT, utilisé par certains VPN maison (ex. Tailscale)
            default: return false
            }
        }
        if b.count == 16 {
            if b[0] & 0xFE == 0xFC { return true }  // fc00::/7 (ULA)
            if b[0] == 0xFE && b[1] & 0xC0 == 0x80 { return true }  // fe80::/10
            return false
        }
        return false
    }

    /// Analyse une adresse IPv4 pointée ou IPv6 (avec `::`), sans dépendance système.
    public static func parse(_ text: String) -> [UInt8]? {
        let s = text.trimmingCharacters(in: .whitespaces)
        if s.contains(":") { return parseIPv6(s) }
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var out: [UInt8] = []
        for p in parts {
            guard !p.isEmpty, p.count <= 3, let v = UInt8(p) else { return nil }
            out.append(v)
        }
        return out
    }

    private static func parseIPv6(_ s: String) -> [UInt8]? {
        var text = s
        if let percent = text.firstIndex(of: "%") { text = String(text[..<percent]) }  // zone
        let halves = text.components(separatedBy: "::")
        guard halves.count <= 2 else { return nil }
        func groups(_ part: String) -> [UInt16]? {
            if part.isEmpty { return [] }
            var result: [UInt16] = []
            let items = part.split(separator: ":", omittingEmptySubsequences: false)
            for (i, item) in items.enumerated() {
                if item.contains("."), i == items.count - 1 {
                    guard let v4 = parse(String(item)) else { return nil }
                    result.append(UInt16(v4[0]) << 8 | UInt16(v4[1]))
                    result.append(UInt16(v4[2]) << 8 | UInt16(v4[3]))
                } else {
                    guard !item.isEmpty, item.count <= 4, let v = UInt16(item, radix: 16) else { return nil }
                    result.append(v)
                }
            }
            return result
        }
        guard let head = groups(halves[0]) else { return nil }
        var all: [UInt16]
        if halves.count == 2 {
            guard let tail = groups(halves[1]), head.count + tail.count < 8 else { return nil }
            all = head + Array(repeating: 0, count: 8 - head.count - tail.count) + tail
        } else {
            guard head.count == 8 else { return nil }
            all = head
        }
        return all.flatMap { [UInt8($0 >> 8), UInt8($0 & 0xFF)] }
    }
}
