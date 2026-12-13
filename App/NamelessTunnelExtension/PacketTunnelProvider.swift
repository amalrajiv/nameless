import TunnelProviderKit

/// Nameless's packet-tunnel provider. All behaviour lives in `WireGuardTunnelProvider`
/// (Sources/TunnelProviderKit) so it is shared, reviewed and tested in one place.
final class PacketTunnelProvider: WireGuardTunnelProvider, @unchecked Sendable {}
