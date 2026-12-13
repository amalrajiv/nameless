import Darwin
import Foundation

/// An IP address with a prefix length, e.g. `10.64.0.2/32` or `fc00:bbbb::2/128`.
public struct IPRange: Sendable, Hashable, CustomStringConvertible {
    public enum Family: Sendable, Hashable { case ipv4, ipv6 }

    public let family: Family
    /// Network-order address bytes: 4 for IPv4, 16 for IPv6.
    public let bytes: [UInt8]
    public let prefixLength: Int

    public init?(_ text: String) {
        let parts = text.trimmingCharacters(in: .whitespaces).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 1 || parts.count == 2 else { return nil }
        guard let address = IPAddress(String(parts[0])) else { return nil }
        let maxPrefix = address.family == .ipv4 ? 32 : 128
        let prefix: Int
        if parts.count == 2 {
            guard let p = Int(parts[1]), (0...maxPrefix).contains(p), parts[1].allSatisfy(\.isNumber) else { return nil }
            prefix = p
        } else {
            prefix = maxPrefix
        }
        self.family = address.family
        self.bytes = address.bytes
        self.prefixLength = prefix
    }

    /// The address part in canonical text form.
    public var address: String { IPAddress(family: family, bytes: bytes).text }

    public var description: String { "\(address)/\(prefixLength)" }

    /// Dotted-quad netmask for IPv4 ranges (for `NEIPv4Settings`).
    public var ipv4SubnetMask: String? {
        guard family == .ipv4 else { return nil }
        let mask: UInt32 = prefixLength == 0 ? 0 : ~UInt32(0) << (32 - prefixLength)
        return [24, 16, 8, 0].map { String((mask >> UInt32($0)) & 0xFF) }.joined(separator: ".")
    }

    /// True for `0.0.0.0/0` or `::/0`.
    public var isDefaultRoute: Bool { prefixLength == 0 }

    public func contains(_ other: IPAddress) -> Bool {
        guard other.family == family else { return false }
        var remaining = prefixLength
        for (a, b) in zip(bytes, other.bytes) {
            if remaining <= 0 { return true }
            let bits = min(8, remaining)
            let mask: UInt8 = bits == 8 ? 0xFF : ~(UInt8(0xFF) >> UInt8(bits))
            if a & mask != b & mask { return false }
            remaining -= bits
        }
        return true
    }
}

/// A single IPv4 or IPv6 address literal. Hostnames are rejected.
public struct IPAddress: Sendable, Hashable, CustomStringConvertible {
    public let family: IPRange.Family
    public let bytes: [UInt8]

    public init?(_ text: String) {
        var s = text.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("["), s.hasSuffix("]") { s = String(s.dropFirst().dropLast()) }
        var v4 = in_addr()
        var v6 = in6_addr()
        if !s.contains(":"), inet_pton(AF_INET, s, &v4) == 1 {
            family = .ipv4
            bytes = withUnsafeBytes(of: v4) { Array($0) }
        } else if s.contains(":"), !s.contains("%"), inet_pton(AF_INET6, s, &v6) == 1 {
            family = .ipv6
            bytes = withUnsafeBytes(of: v6) { Array($0) }
        } else {
            return nil
        }
    }

    public init(family: IPRange.Family, bytes: [UInt8]) {
        self.family = family
        self.bytes = bytes
    }

    public var text: String {
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        let af = family == .ipv4 ? AF_INET : AF_INET6
        let ok = bytes.withUnsafeBufferPointer { inet_ntop(af, $0.baseAddress, &buffer, socklen_t(buffer.count)) != nil }
        return ok ? String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self) : "?"
    }

    public var description: String { text }
}
