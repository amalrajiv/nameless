public import Foundation

/// Messages between the Nameless app and its packet-tunnel extension (`sendProviderMessage` /
/// `handleAppMessage`). The extension treats every message as untrusted input (APP-02): it accepts
/// only these exact encodings and never takes configuration through this channel.
public enum ProviderRequest: String, Sendable, CaseIterable {
    case status = "nameless.status.v1"
    /// Delete the configuration stored in the extension's keychain (NET-07 "Forget").
    case forgetStoredConfiguration = "nameless.forget-configuration.v1"
    /// DEBUG builds only: the extension cancels its own tunnel, to test fail-closed behaviour.
    case simulateFailure = "nameless.debug.simulate-failure.v1"

    public var data: Data { Data(rawValue.utf8) }

    public init?(data: Data) {
        guard data.count <= 64, let text = String(data: data, encoding: .utf8) else { return nil }
        self.init(rawValue: text)
    }
}

/// The extension's answer to `.status`. No keys, no addresses of the user's own network.
public struct TunnelStatusReport: Codable, Sendable, Hashable {
    /// Milliseconds since the last WireGuard handshake; nil if none yet (NET-02 (c)).
    public var handshakeAgeMs: Int?
    public var packetsFromTunnel: Int
    public var packetsToTunnel: Int
    public var datagramsSent: Int
    public var datagramsReceived: Int
    public var droppedIPv6: Int
    public var droppedLocalDestination: Int
    public var droppedMalformed: Int
    public var rejectedByEngine: Int
    public var socketReconnects: Int
    /// Public relay endpoint, e.g. "193.32.127.71:51820".
    public var relayEndpoint: String?
    /// The extension holds a configuration in its keychain (NET-07). Auto-reconnect is enabled only
    /// when this is true.
    public var hasStoredConfiguration: Bool
    /// Keychain status code from the last store operation that failed, if any.
    public var storeErrorCode: Int?
    /// New cleartext HTTP (TCP port 80) connections seen leaving through the tunnel. Optional so an
    /// app and an extension from adjacent versions still understand each other.
    public var cleartextHTTPConnections: Int?

    public init(handshakeAgeMs: Int?, packetsFromTunnel: Int, packetsToTunnel: Int, datagramsSent: Int,
                datagramsReceived: Int, droppedIPv6: Int, droppedLocalDestination: Int, droppedMalformed: Int,
                rejectedByEngine: Int, socketReconnects: Int, relayEndpoint: String?,
                hasStoredConfiguration: Bool = false, storeErrorCode: Int? = nil, cleartextHTTPConnections: Int? = nil) {
        self.handshakeAgeMs = handshakeAgeMs
        self.packetsFromTunnel = packetsFromTunnel
        self.packetsToTunnel = packetsToTunnel
        self.datagramsSent = datagramsSent
        self.datagramsReceived = datagramsReceived
        self.droppedIPv6 = droppedIPv6
        self.droppedLocalDestination = droppedLocalDestination
        self.droppedMalformed = droppedMalformed
        self.rejectedByEngine = rejectedByEngine
        self.socketReconnects = socketReconnects
        self.relayEndpoint = relayEndpoint
        self.hasStoredConfiguration = hasStoredConfiguration
        self.storeErrorCode = storeErrorCode
        self.cleartextHTTPConnections = cleartextHTTPConnections
    }
}

/// Keys used in `startVPNTunnel(options:)`.
public enum TunnelStartOption {
    /// The WireGuard configuration text. The extension validates it, uses it and stores it in its
    /// keychain; omit it to use the stored one (NET-07).
    public static let wireGuardConfiguration = "nameless.wireguard-config.v1"
}
