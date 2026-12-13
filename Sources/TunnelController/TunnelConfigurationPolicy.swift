public import NetworkGuardian

/// The security-relevant fields of a VPN configuration as read back from
/// `NETunnelProviderManager` (NET-02 (a)). Kept free of NetworkExtension types so it is testable;
/// the adapter that fills it from a real manager arrives with the System Extension.
public struct TunnelConfigurationSnapshot: Sendable, Hashable {
    public var providerBundleIdentifier: String?
    public var isEnabled: Bool
    public var isOnDemandEnabled: Bool
    public var includeAllNetworks: Bool
    public var excludeLocalNetworks: Bool
    public var excludeAPNs: Bool
    public var excludeCellularServices: Bool
    public var excludeDeviceCommunication: Bool
    public var disconnectOnSleep: Bool
    /// Routes claimed by the provider's network settings, in CIDR notation. `nil` when the source
    /// cannot see them: `NETunnelProviderManager` reads back configuration flags, not the routes the
    /// extension applies at runtime, so they are checked only when actually observed.
    public var includedRoutes: Set<String>?
    /// Excluded routes, in CIDR notation. Must be empty (spec §8.5). `nil` when not observed.
    public var excludedRoutes: Set<String>?

    public init(
        providerBundleIdentifier: String?,
        isEnabled: Bool,
        isOnDemandEnabled: Bool,
        includeAllNetworks: Bool,
        excludeLocalNetworks: Bool,
        excludeAPNs: Bool,
        excludeCellularServices: Bool,
        excludeDeviceCommunication: Bool,
        disconnectOnSleep: Bool,
        includedRoutes: Set<String>?,
        excludedRoutes: Set<String>?
    ) {
        self.providerBundleIdentifier = providerBundleIdentifier
        self.isEnabled = isEnabled
        self.isOnDemandEnabled = isOnDemandEnabled
        self.includeAllNetworks = includeAllNetworks
        self.excludeLocalNetworks = excludeLocalNetworks
        self.excludeAPNs = excludeAPNs
        self.excludeCellularServices = excludeCellularServices
        self.excludeDeviceCommunication = excludeDeviceCommunication
        self.disconnectOnSleep = disconnectOnSleep
        self.includedRoutes = includedRoutes
        self.excludedRoutes = excludedRoutes
    }
}

/// The only configuration Nameless accepts (NET-01, NET-03, NET-04). Not user-configurable.
public struct ExpectedTunnelConfiguration: Sendable, Hashable {
    public let providerBundleIdentifier: String

    public init(providerBundleIdentifier: String) {
        self.providerBundleIdentifier = providerBundleIdentifier
    }

    public static let requiredRoutes: Set<String> = ["0.0.0.0/0", "::/0"]

    /// On-demand reconnect is part of the secure configuration (NET-01) now that the extension keeps
    /// the WireGuard configuration in its keychain (NET-07). The app turns it on only after the
    /// extension confirms a stored configuration, and turns it off before a user Disconnect
    /// (docs/DECISIONS.md D-018, D-021).
    public static let onDemandEnabled = true

    /// The snapshot the app should write when it creates the configuration.
    public var secureSnapshot: TunnelConfigurationSnapshot {
        TunnelConfigurationSnapshot(
            providerBundleIdentifier: providerBundleIdentifier,
            isEnabled: true,
            isOnDemandEnabled: Self.onDemandEnabled,
            includeAllNetworks: true,
            excludeLocalNetworks: false,
            excludeAPNs: false,
            excludeCellularServices: false,
            excludeDeviceCommunication: false,
            disconnectOnSleep: false,
            includedRoutes: Self.requiredRoutes,
            excludedRoutes: []
        )
    }

    /// Compares a read-back snapshot against the secure configuration.
    /// Returns field names only, never values, so the result is safe to log or display.
    public func check(_ snapshot: TunnelConfigurationSnapshot?) -> ConfigurationCheck {
        guard let snapshot else { return .unavailable }
        var mismatched: [String] = []
        if snapshot.providerBundleIdentifier != providerBundleIdentifier { mismatched.append("providerBundleIdentifier") }
        if !snapshot.isEnabled { mismatched.append("isEnabled") }
        if snapshot.isOnDemandEnabled != Self.onDemandEnabled { mismatched.append("isOnDemandEnabled") }
        if !snapshot.includeAllNetworks { mismatched.append("includeAllNetworks") }
        if snapshot.excludeLocalNetworks { mismatched.append("excludeLocalNetworks") }
        if snapshot.excludeAPNs { mismatched.append("excludeAPNs") }
        if snapshot.excludeCellularServices { mismatched.append("excludeCellularServices") }
        if snapshot.excludeDeviceCommunication { mismatched.append("excludeDeviceCommunication") }
        if snapshot.disconnectOnSleep { mismatched.append("disconnectOnSleep") }
        if let included = snapshot.includedRoutes, !Self.requiredRoutes.isSubset(of: included) { mismatched.append("includedRoutes") }
        if let excluded = snapshot.excludedRoutes, !excluded.isEmpty { mismatched.append("excludedRoutes") }
        return mismatched.isEmpty ? .matches : .mismatch(fields: mismatched)
    }
}
