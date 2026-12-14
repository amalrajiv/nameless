import Foundation
import Darwin

/// Classifies URL hosts for the local-network firewall (CS-03, layer 1: URL hosts).
///
/// Handles the encodings browsers accept for IPv4 (WHATWG URL host parsing): decimal, hex and
/// octal parts, and shorthand forms such as `127.1` or `2130706433`. Also handles IPv6 literals,
/// including IPv4-mapped addresses. Layers 2 (DNS answer filtering) and 3 (packet drop) live in
/// the tunnel provider and are not built yet.
public enum HostClassifier {
    public enum Classification: String, Sendable, Hashable {
        case publicHost
        case loopback
        case unspecified
        case privateNetwork      // RFC 1918, IPv6 ULA fc00::/7
        case linkLocal           // 169.254/16, fe80::/10
        case sharedAddressSpace  // 100.64/10 (CGNAT; includes Mullvad in-tunnel addresses)
        case multicastOrReserved
        case localName           // localhost, *.localhost, *.local, single-label names
        /// Any other IPv6 address written as numbers. It can be this Mac's own public address, which
        /// skips the private proxy (`ThisMacTests`) and cannot be told apart here, so it is refused.
        case ipv6Address
        case invalid

        public var isLocal: Bool { self != .publicHost }
    }

    public static func classify(_ rawHost: String) -> Classification {
        var host = rawHost.lowercased()
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        // A trailing dot is the same name ("localhost." == "localhost").
        while host.hasSuffix(".") { host.removeLast() }
        guard !host.isEmpty else { return .invalid }

        if host.contains(":") {
            return classifyIPv6(host)
        }
        switch parseIPv4(host) {
        case .address(let value): return classifyIPv4(value)
        case .invalidNumeric: return .invalid
        case .notNumeric: break
        }

        if host == "localhost" || host.hasSuffix(".localhost") { return .loopback }
        if host.hasSuffix(".local") || host == "local" { return .localName }
        if host.hasSuffix(".internal") || host.hasSuffix(".lan") || host.hasSuffix(".home.arpa") { return .localName }
        // Single-label names resolve through the local search domain, never a public name.
        if !host.contains(".") { return .localName }
        return .publicHost
    }

    // MARK: IPv4

    enum IPv4ParseResult: Equatable {
        case address(UInt32)
        case notNumeric
        case invalidNumeric
    }

    /// WHATWG "IPv4 parser": the host is treated as IPv4 if its last label is numeric.
    static func parseIPv4(_ host: String) -> IPv4ParseResult {
        var parts = host.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        if parts.last == "" { parts.removeLast() }
        guard let last = parts.last, endsInNumber(last) else { return .notNumeric }
        guard parts.count <= 4 else { return .invalidNumeric }

        var numbers: [UInt64] = []
        for part in parts {
            guard let n = parseIPv4Number(part) else { return .invalidNumeric }
            numbers.append(n)
        }
        for n in numbers.dropLast() where n > 255 { return .invalidNumeric }
        let lastLimit = UInt64(1) << (8 * (5 - numbers.count))
        guard numbers.last! < lastLimit else { return .invalidNumeric }

        var value = numbers.last!
        for (i, n) in numbers.dropLast().enumerated() {
            value += n << (8 * (3 - i))
        }
        return .address(UInt32(truncatingIfNeeded: value))
    }

    static func endsInNumber(_ label: String) -> Bool {
        if !label.isEmpty, label.allSatisfy({ $0.isASCII && $0.isNumber }) { return true }
        return parseIPv4Number(label) != nil
    }

    static func parseIPv4Number(_ input: String) -> UInt64? {
        guard !input.isEmpty else { return nil }
        var s = Substring(input)
        var radix = 10
        if s.count >= 2, s.hasPrefix("0x") || s.hasPrefix("0X") {
            s = s.dropFirst(2); radix = 16
        } else if s.count >= 2, s.hasPrefix("0") {
            s = s.dropFirst(); radix = 8
        }
        if s.isEmpty { return 0 }
        guard s.count <= 32 else { return nil }
        return UInt64(s, radix: radix)
    }

    static func classifyIPv4(_ a: UInt32) -> Classification {
        func inRange(_ base: UInt32, _ prefix: Int) -> Bool {
            let mask: UInt32 = prefix == 0 ? 0 : ~UInt32(0) << (32 - prefix)
            return a & mask == base & mask
        }
        if inRange(0x0000_0000, 8) { return a == 0 ? .unspecified : .multicastOrReserved }
        if inRange(0x7F00_0000, 8) { return .loopback }
        if inRange(0x0A00_0000, 8) || inRange(0xAC10_0000, 12) || inRange(0xC0A8_0000, 16) { return .privateNetwork }
        if inRange(0xA9FE_0000, 16) { return .linkLocal }
        if inRange(0x6440_0000, 10) { return .sharedAddressSpace }
        if inRange(0xC000_0000, 24) || inRange(0xC000_0200, 24) || inRange(0xC633_6400, 24)
            || inRange(0xCB00_7100, 24) || inRange(0xC612_0000, 15) {
            return .multicastOrReserved // IETF protocol assignments, TEST-NETs, benchmarking
        }
        if inRange(0xE000_0000, 4) || inRange(0xF000_0000, 4) { return .multicastOrReserved }
        return .publicHost
    }

    // MARK: IPv6

    static func classifyIPv6(_ host: String) -> Classification {
        // Drop a zone index such as "%en0"; any zone means link-scoped.
        let hasZone = host.contains("%")
        let address = String(host.split(separator: "%", maxSplits: 1).first ?? "")
        var bytes = in6_addr()
        guard inet_pton(AF_INET6, address, &bytes) == 1 else { return .invalid }
        let b = withUnsafeBytes(of: bytes) { Array($0) }
        if hasZone { return .linkLocal }

        if b.allSatisfy({ $0 == 0 }) { return .unspecified }
        if b[0..<15].allSatisfy({ $0 == 0 }) && b[15] == 1 { return .loopback }

        // IPv4-mapped ::ffff:a.b.c.d and IPv4-compatible ::a.b.c.d (deprecated, still parsed).
        let mapped = b[0..<10].allSatisfy { $0 == 0 } && b[10] == 0xFF && b[11] == 0xFF
        let compatible = b[0..<12].allSatisfy { $0 == 0 }
        // NAT64 well-known prefix 64:ff9b::/96.
        let nat64 = b[0] == 0x00 && b[1] == 0x64 && b[2] == 0xFF && b[3] == 0x9B && b[4..<12].allSatisfy { $0 == 0 }
        if mapped || compatible || nat64 {
            let v4 = UInt32(b[12]) << 24 | UInt32(b[13]) << 16 | UInt32(b[14]) << 8 | UInt32(b[15])
            let inner = classifyIPv4(v4)
            return inner == .publicHost ? (nat64 ? .ipv6Address : .multicastOrReserved) : inner
        }

        if b[0] & 0xFE == 0xFC { return .privateNetwork }                 // fc00::/7
        if b[0] == 0xFE && b[1] & 0xC0 == 0x80 { return .linkLocal }      // fe80::/10
        if b[0] == 0xFE && b[1] & 0xC0 == 0xC0 { return .privateNetwork } // fec0::/10 (deprecated site-local)
        if b[0] == 0xFF { return .multicastOrReserved }
        if b[0] == 0x20 && b[1] == 0x01 && b[2] == 0x0D && b[3] == 0xB8 { return .multicastOrReserved } // documentation
        return .ipv6Address
    }
}
