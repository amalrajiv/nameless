public import Foundation

/// Why an imported configuration was refused.
public enum ConfigurationImportError: Error, Sendable, Equatable {
    case invalid(String)
    case policy([TunnelPolicy.Violation])
    case unreadable
}

/// Key-free description of a configuration, for display.
public struct ConfigurationSummary: Sendable, Hashable, Codable {
    public let relayEndpoint: String
    public let relayKeyFingerprint: String
    public let dnsServers: [String]
    public let ipv6ThroughTunnel: Bool
}

/// A configuration that passed the parser and `TunnelPolicy`. Holds the private key: memory only.
public struct VettedConfiguration: Sendable {
    public let text: String
    public let config: WireGuardConfiguration

    public init(_ text: String) throws(ConfigurationImportError) {
        do { config = try WireGuardConfigParser.parse(text) } catch { throw .invalid(error.userMessage) }
        let violations = TunnelPolicy.violations(of: config)
        guard violations.isEmpty else { throw .policy(violations) }
        self.text = text
    }

    /// Reads a user-chosen file once (security-scoped).
    public init(fileAt url: URL) throws(ConfigurationImportError) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= WireGuardConfigParser.maxSize,
              let data = try? Data(contentsOf: url), let text = String(data: data, encoding: .utf8) else {
            throw .unreadable
        }
        try self.init(text)
    }

    public var summary: ConfigurationSummary {
        let plan = TunnelNetworkPlan(config: config)
        return ConfigurationSummary(
            relayEndpoint: config.peer.endpoint.description,
            relayKeyFingerprint: config.peer.publicKey.publicFingerprint,
            dnsServers: plan.dnsServers,
            ipv6ThroughTunnel: !plan.dropsIPv6
        )
    }
}
