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
    /// Routes claimed by the provider's network settings, in CIDR notation.
    public var includedRoutes: Set<String>
    /// Excluded routes, in CIDR notation. Must be empty (spec §8.5).
    public var excludedRoutes: Set<String>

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
        includedRoutes: Set<String>,
        excludedRoutes: Set<String>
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

    /// The snapshot the app should write when it creates the configuration.
    public var secureSnapshot: TunnelConfigurationSnapshot {
        TunnelConfigurationSnapshot(
            providerBundleIdentifier: providerBundleIdentifier,
            isEnabled: true,
            isOnDemandEnabled: true,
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
        if !snapshot.isOnDemandEnabled { mismatched.append("isOnDemandEnabled") }
        if !snapshot.includeAllNetworks { mismatched.append("includeAllNetworks") }
        if snapshot.excludeLocalNetworks { mismatched.append("excludeLocalNetworks") }
        if snapshot.excludeAPNs { mismatched.append("excludeAPNs") }
        if snapshot.excludeCellularServices { mismatched.append("excludeCellularServices") }
        if snapshot.excludeDeviceCommunication { mismatched.append("excludeDeviceCommunication") }
        if snapshot.disconnectOnSleep { mismatched.append("disconnectOnSleep") }
        if !Self.requiredRoutes.isSubset(of: snapshot.includedRoutes) { mismatched.append("includedRoutes") }
        if !snapshot.excludedRoutes.isEmpty { mismatched.append("excludedRoutes") }
        return mismatched.isEmpty ? .matches : .mismatch(fields: mismatched)
    }
}
