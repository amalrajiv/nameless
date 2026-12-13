import Foundation

/// Nameless's rules for an imported configuration, on top of valid syntax (NET-01, NET-03, NET-10).
public enum TunnelPolicy {
    public enum Violation: Sendable, Hashable {
        /// AllowedIPs must include both `0.0.0.0/0` and `::/0`: Nameless is full-tunnel only.
        case notFullTunnel
        /// The interface needs an IPv4 address inside the tunnel.
        case noIPv4Address
        /// Endpoint in a private, loopback or link-local range: not a public relay.
        case endpointNotPublic
    }

    public enum Note: Sendable, Hashable {
        /// DNS was missing or pointed outside Mullvad's in-tunnel resolvers; Nameless uses 10.64.0.1.
        case dnsReplacedWithMullvadResolver
        /// No IPv6 tunnel address: IPv6 is claimed by the tunnel and dropped (NET-03).
        case ipv6WillBeDropped
        /// No PersistentKeepalive in the file; Nameless uses 25 seconds.
        case keepaliveDefaulted
    }

    /// Mullvad's default in-tunnel resolver (spec §8.6).
    public static let mullvadResolver = IPAddress("10.64.0.1")!
    /// Mullvad's content-blocking in-tunnel resolvers: 100.64.0.0–100.64.0.63.
    public static let mullvadBlockingResolvers = IPRange("100.64.0.0/26")!
    public static let defaultKeepalive: UInt16 = 25
    /// Conservative MTU for v1: fits IPv6 underlay plus WireGuard overhead on almost any path.
    public static let defaultMTU = 1280

    public static func violations(of config: WireGuardConfiguration) -> [Violation] {
        var result: [Violation] = []
        let allowed = config.peer.allowedIPs
        let hasV4Default = allowed.contains { $0.family == .ipv4 && $0.isDefaultRoute }
        let hasV6Default = allowed.contains { $0.family == .ipv6 && $0.isDefaultRoute }
        if !(hasV4Default && hasV6Default) { result.append(.notFullTunnel) }
        if !config.interface.addresses.contains(where: { $0.family == .ipv4 }) { result.append(.noIPv4Address) }
        if !isPublic(config.peer.endpoint.address) { result.append(.endpointNotPublic) }
        return result
    }

    public static func notes(for config: WireGuardConfiguration) -> [Note] {
        var result: [Note] = []
        if effectiveDNS(for: config) != config.interface.dns { result.append(.dnsReplacedWithMullvadResolver) }
        if !config.interface.addresses.contains(where: { $0.family == .ipv6 }) { result.append(.ipv6WillBeDropped) }
        if config.peer.persistentKeepalive == nil { result.append(.keepaliveDefaulted) }
        return result
    }

    /// The configured DNS if every server is a Mullvad in-tunnel resolver, else 10.64.0.1.
    public static func effectiveDNS(for config: WireGuardConfiguration) -> [IPAddress] {
        let dns = config.interface.dns
        let allMullvad = !dns.isEmpty && dns.allSatisfy { $0 == mullvadResolver || mullvadBlockingResolvers.contains($0) }
        return allMullvad ? dns : [mullvadResolver]
    }

    static func isPublic(_ address: IPAddress) -> Bool {
        let nonPublic = [
            "0.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8", "169.254.0.0/16", "172.16.0.0/12",
            "192.168.0.0/16", "224.0.0.0/4", "240.0.0.0/4", "::/128", "::1/128", "fc00::/7", "fe80::/10", "ff00::/8",
        ].compactMap(IPRange.init)
        return !nonPublic.contains { $0.contains(address) }
    }
}

/// Everything the packet-tunnel provider needs to build `NEPacketTunnelNetworkSettings`, derived
/// from a configuration that passed `TunnelPolicy`. Pure data, so it is unit-tested without
/// NetworkExtension.
public struct TunnelNetworkPlan: Sendable, Hashable {
    public let tunnelRemoteAddress: String
    public let ipv4Addresses: [(address: String, subnetMask: String)]
    /// IPv6 tunnel addresses with the prefix length to give `NEIPv6Settings`. Clamped to at most
    /// /120: macOS assigns a /128 tunnel address but then installs no IPv6 routes for the tunnel,
    /// leaving IPv6 with no route at all (found 13 Dec 2026, macOS 27.2.1; wireguard-apple applies
    /// the same clamp). The tunnel address itself is unchanged.
    public let ipv6Addresses: [(address: String, prefixLength: Int)]
    public static let maxIPv6InterfacePrefix = 120
    /// Always `0.0.0.0/0` and `::/0` (NET-01, NET-03).
    public let includedIPv4Routes = ["0.0.0.0/0"]
    public let includedIPv6Routes = ["::/0"]
    /// True when the config has no IPv6 address: the provider claims `::/0` and drops it.
    public let dropsIPv6: Bool
    public let dnsServers: [String]
    /// `[""]`: the tunnel's resolver handles every domain.
    public let dnsMatchDomains = [""]
    public let mtu: Int
    public let persistentKeepalive: UInt16

    public init(config: WireGuardConfiguration) {
        tunnelRemoteAddress = config.peer.endpoint.address.text
        ipv4Addresses = config.interface.addresses.filter { $0.family == .ipv4 }.map { ($0.address, $0.ipv4SubnetMask!) }
        ipv6Addresses = config.interface.addresses.filter { $0.family == .ipv6 }
            .map { ($0.address, min($0.prefixLength, Self.maxIPv6InterfacePrefix)) }
        dropsIPv6 = ipv6Addresses.isEmpty
        dnsServers = TunnelPolicy.effectiveDNS(for: config).map(\.text)
        mtu = min(config.interface.mtu ?? TunnelPolicy.defaultMTU, TunnelPolicy.defaultMTU)
        persistentKeepalive = config.peer.persistentKeepalive ?? TunnelPolicy.defaultKeepalive
    }

    public static func == (lhs: TunnelNetworkPlan, rhs: TunnelNetworkPlan) -> Bool {
        lhs.tunnelRemoteAddress == rhs.tunnelRemoteAddress
            && lhs.ipv4Addresses.map { "\($0.address)/\($0.subnetMask)" } == rhs.ipv4Addresses.map { "\($0.address)/\($0.subnetMask)" }
            && lhs.ipv6Addresses.map { "\($0.address)/\($0.prefixLength)" } == rhs.ipv6Addresses.map { "\($0.address)/\($0.prefixLength)" }
            && lhs.dropsIPv6 == rhs.dropsIPv6 && lhs.dnsServers == rhs.dnsServers
            && lhs.mtu == rhs.mtu && lhs.persistentKeepalive == rhs.persistentKeepalive
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(tunnelRemoteAddress)
        hasher.combine(dnsServers)
        hasher.combine(mtu)
    }
}
