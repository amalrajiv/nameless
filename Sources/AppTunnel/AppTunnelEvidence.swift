public import Foundation
public import NetworkGuardian
import TunnelController
import WebKit

/// The Network Guardian's evidence in Nameless-only mode (NET-02 (a)-(f), adapted in D-024).
///
/// (a) read-back: a WebKit data store given the private proxy reports exactly that proxy, with no
///     fallback; (b) the in-app tunnel and its proxy are running; (c) the WireGuard handshake age.
public struct AppTunnelStatusSource: TunnelStatusSource {
    private let tunnel: InAppTunnel

    public init(tunnel: InAppTunnel) { self.tunnel = tunnel }

    public func connectionStatus() async -> VPNConnectionStatus {
        let status = await tunnel.status()
        return status.isRunning && status.isProxyReady ? .connected : .disconnected
    }

    public func configurationReadBack() async -> ConfigurationCheck {
        guard let proxy = try? await tunnel.openProxy() else { return .unavailable }
        return await MainActor.run {
            let store = WKWebsiteDataStore.nonPersistent()
            store.proxyConfigurations = [proxy.configuration()]
            return PrivateProxy.isConfined(store.proxyConfigurations) ? .matches : .mismatch(fields: ["proxyConfigurations"])
        }
    }

    public func handshakeAge() async -> Duration? { await tunnel.status().handshakeAge }
}

/// (d), (e): Mullvad's own exit check, asked through the private proxy.
public actor AppTunnelExitVerifier: ExitVerifier {
    private let tunnel: InAppTunnel
    private var verifier: MullvadExitVerifier?

    public init(tunnel: InAppTunnel) { self.tunnel = tunnel }

    public func verifyExit() async -> ExitVerification { await ready()?.verifyExit() ?? .unknown }
    public func verifyIPv6() async -> IPv6Verification { await ready()?.verifyIPv6() ?? .unknown }

    private func ready() async -> MullvadExitVerifier? {
        if verifier == nil, let proxy = try? await tunnel.openProxy() {
            verifier = MullvadExitVerifier(proxy: proxy.configuration())
        }
        return verifier
    }
}

/// (f): is "never fall back to a direct connection" still true on this Mac?
///
/// Sends a request to the proxy with a password it refuses. Any answer came without the proxy, so
/// it is a bypass. Silence only counts when the same request works with the right password in the
/// same round (the rule of D-022): otherwise the network may simply be down.
public struct ProxyBypassProbe: PhysicalInterfaceProbe {
    private let tunnel: InAppTunnel

    public init(tunnel: InAppTunnel) { self.tunnel = tunnel }

    public func probe() async -> NegativeProbeResult {
        guard let proxy = try? await tunnel.openProxy() else { return .unknown }
        async let refused = MullvadExitVerifier(proxy: proxy.refusedConfiguration()).verifyExit()
        async let control = MullvadExitVerifier(proxy: proxy.configuration()).verifyExit()
        return Self.decide(refused: await refused, control: await control)
    }

    /// Pure, so the whole outcome table is testable.
    static func decide(refused: ExitVerification, control: ExitVerification) -> NegativeProbeResult {
        guard refused == .unknown else { return .reachedNetwork }
        return control == .mullvadExit ? .blockedAsExpected : .unknown
    }
}
