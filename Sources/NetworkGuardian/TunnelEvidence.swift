/// Raw observations the Network Guardian collects before deciding whether to open the gate.
/// Every field has an explicit "unknown" value: unknown is never treated as good (spec §17.2 rule 4).

/// Mirrors `NEVPNStatus`, without importing NetworkExtension into the policy layer.
public enum VPNConnectionStatus: String, Sendable, Hashable {
    /// No VPN configuration exists (`NEVPNStatus.invalid`).
    case invalid
    case disconnected
    case connecting
    case connected
    case reasserting
    case disconnecting
}

/// NET-02 (a): do the security-relevant fields read back from `NETunnelProviderManager`
/// match the expected secure configuration?
public enum ConfigurationCheck: Sendable, Hashable {
    case matches
    /// Names of fields that differ. Field names only, never values.
    case mismatch(fields: [String])
    case unavailable
}

/// NET-02 (d): TLS-validated in-tunnel exit check (e.g. `am.i.mullvad.net/json`).
public enum ExitVerification: Sendable, Hashable {
    case mullvadExit
    case notMullvadExit
    case unknown
}

/// NET-02 (e): IPv6 behaviour.
public enum IPv6Verification: Sendable, Hashable {
    case routedThroughMullvad
    case noEgress
    /// IPv6 traffic reached the network outside Mullvad. Always a failure.
    case nativeEgress
    case unknown
}

/// NET-02 (f): a connection bound to the physical interface must fail.
public enum NegativeProbeResult: Sendable, Hashable {
    /// The physical-interface probe could not reach the network. This is the passing result.
    case blockedAsExpected
    /// The probe reached the network outside the tunnel. A leak; always a failure.
    case reachedNetwork
    case unknown
}

public struct TunnelEvidence: Sendable, Hashable {
    public var configuration: ConfigurationCheck
    public var connectionStatus: VPNConnectionStatus
    /// NET-02 (c): age of the last WireGuard handshake as reported by the provider. `nil` = unknown.
    public var handshakeAge: Duration?
    public var exit: ExitVerification
    public var ipv6: IPv6Verification
    public var negativeProbe: NegativeProbeResult
    /// Monotonic time at which collection finished. Wall-clock time is not used, so changing
    /// the system clock cannot make stale evidence look fresh.
    public var collectedAt: ContinuousClock.Instant

    public init(
        configuration: ConfigurationCheck,
        connectionStatus: VPNConnectionStatus,
        handshakeAge: Duration?,
        exit: ExitVerification,
        ipv6: IPv6Verification,
        negativeProbe: NegativeProbeResult,
        collectedAt: ContinuousClock.Instant
    ) {
        self.configuration = configuration
        self.connectionStatus = connectionStatus
        self.handshakeAge = handshakeAge
        self.exit = exit
        self.ipv6 = ipv6
        self.negativeProbe = negativeProbe
        self.collectedAt = collectedAt
    }
}
