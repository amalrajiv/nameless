/// Where the Guardian's evidence comes from. Production code must inject real implementations
/// backed by the Network Extension, the WireGuard provider and measured probes. Fakes belong
/// in test targets only (spec §17.2 rule 3).

public protocol TunnelStatusSource: Sendable {
    func connectionStatus() async -> VPNConnectionStatus
    func configurationReadBack() async -> ConfigurationCheck
    /// Age of the last WireGuard handshake, from the provider. `nil` when unknown.
    func handshakeAge() async -> Duration?
}

public protocol ExitVerifier: Sendable {
    func verifyExit() async -> ExitVerification
    func verifyIPv6() async -> IPv6Verification
}

public protocol PhysicalInterfaceProbe: Sendable {
    func probe() async -> NegativeProbeResult
}

/// Used while no tunnel implementation exists. Always reports that nothing is configured,
/// so the gate can never open. This is the honest production state until the System Extension
/// ships (docs/DECISIONS.md D-006).
public struct UnavailableTunnelStatusSource: TunnelStatusSource {
    public init() {}
    public func connectionStatus() async -> VPNConnectionStatus { .invalid }
    public func configurationReadBack() async -> ConfigurationCheck { .unavailable }
    public func handshakeAge() async -> Duration? { nil }
}

public struct UnavailableExitVerifier: ExitVerifier {
    public init() {}
    public func verifyExit() async -> ExitVerification { .unknown }
    public func verifyIPv6() async -> IPv6Verification { .unknown }
}

public struct UnavailablePhysicalInterfaceProbe: PhysicalInterfaceProbe {
    public init() {}
    public func probe() async -> NegativeProbeResult { .unknown }
}
