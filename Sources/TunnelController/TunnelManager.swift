public import Foundation
public import NetworkExtension
public import NetworkGuardian
public import WireGuardConfig
import Diagnostics

/// Owns Nameless's single VPN configuration (NET-01, NET-04, NET-10).
///
/// Writes the strict configuration — `includeAllNetworks` on, every exclusion off, no excluded
/// routes, on-demand reconnect — and reads it back for the Network Guardian.
///
/// Key custody (NET-07): a freshly imported configuration is held in memory only until the first
/// Connect hands it to the extension, which validates it and stores it in its own keychain. Once the
/// extension confirms that, the app drops its copy and keeps only a key-free summary.
@MainActor
public final class TunnelManager {
    public static let localizedDescription = "Nameless"

    public let expected: ExpectedTunnelConfiguration
    private var manager: NETunnelProviderManager?
    /// A freshly imported configuration (with its private key), memory only, until the extension
    /// confirms it has stored it. Never written to disk, UserDefaults or the VPN preferences.
    private var configurationText: String?
    /// Key-free description of the imported or stored configuration, for display.
    public private(set) var importedSummary: ImportedConfigurationSummary?
    /// The extension confirmed it holds a configuration (persisted, key-free flag).
    public private(set) var extensionHasConfiguration: Bool

    private let defaults: UserDefaults
    static let summaryKey = "nameless.tunnel.stored-configuration-summary.v1"

    public init(expected: ExpectedTunnelConfiguration, defaults: UserDefaults = .standard) {
        self.expected = expected
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.summaryKey),
           let summary = try? JSONDecoder().decode(ImportedConfigurationSummary.self, from: data) {
            importedSummary = summary
            extensionHasConfiguration = true
        } else {
            extensionHasConfiguration = false
        }
    }

    // MARK: Configuration import (memory only)

    public struct ImportedConfigurationSummary: Sendable, Hashable, Codable {
        public let relayEndpoint: String
        public let relayKeyFingerprint: String
        public let dnsServers: [String]
        public let ipv6ThroughTunnel: Bool
    }

    public enum ImportError: Error, Sendable, Equatable {
        case invalid(String)
        case policy([TunnelPolicy.Violation])
        case unreadable
    }

    /// Validates and keeps a configuration in memory. Returns a key-free summary.
    @discardableResult
    public func importConfiguration(_ text: String) throws(ImportError) -> ImportedConfigurationSummary {
        configurationText = nil
        importedSummary = nil
        let config: WireGuardConfiguration
        do { config = try WireGuardConfigParser.parse(text) } catch { throw .invalid(error.userMessage) }
        let violations = TunnelPolicy.violations(of: config)
        guard violations.isEmpty else { throw .policy(violations) }
        let plan = TunnelNetworkPlan(config: config)
        let summary = ImportedConfigurationSummary(
            relayEndpoint: config.peer.endpoint.description,
            relayKeyFingerprint: config.peer.publicKey.publicFingerprint,
            dnsServers: plan.dnsServers,
            ipv6ThroughTunnel: !plan.dropsIPv6
        )
        configurationText = text
        importedSummary = summary
        return summary
    }

    /// Reads a user-chosen file once (security-scoped) and imports it.
    @discardableResult
    public func importConfiguration(fileAt url: URL) throws(ImportError) -> ImportedConfigurationSummary {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= WireGuardConfigParser.maxSize,
              let data = try? Data(contentsOf: url), let text = String(data: data, encoding: .utf8) else {
            throw .unreadable
        }
        return try importConfiguration(text)
    }

    /// Forgets the configuration everywhere: the app's memory and summary, and — when the tunnel is
    /// running — the extension's keychain copy. Returns false if the extension could not be asked
    /// (tunnel not running); its copy is then removed on the next Forget while connected.
    @discardableResult
    public func forgetConfiguration() async -> Bool {
        configurationText = nil
        importedSummary = nil
        extensionHasConfiguration = false
        defaults.removeObject(forKey: Self.summaryKey)
        return await sendSimple(.forgetStoredConfiguration)
    }

    /// A configuration is available to connect with: freshly imported, or stored in the extension.
    public var hasConfiguration: Bool { configurationText != nil || extensionHasConfiguration }

    /// Called after a status report: once the extension holds the configuration, drop the app's
    /// copy of the key, remember a key-free summary, and turn on auto-reconnect.
    public func adopt(_ report: TunnelStatusReport) async {
        guard report.hasStoredConfiguration else { return }
        let firstConfirmation = !extensionHasConfiguration || configurationText != nil
        configurationText = nil
        extensionHasConfiguration = true
        if let summary = importedSummary, let data = try? JSONEncoder().encode(summary) {
            defaults.set(data, forKey: Self.summaryKey)
        }
        if firstConfirmation || manager?.isOnDemandEnabled == false {
            try? await setOnDemand(true)
        }
    }

    // MARK: VPN configuration

    /// True once `load()` has completed at least once.
    public private(set) var isLoaded = false

    /// Loads Nameless's configuration, if one exists.
    public func load() async throws {
        let all = try await NETunnelProviderManager.loadAllFromPreferences()
        manager = all.first { ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == expected.providerBundleIdentifier }
        isLoaded = true
    }

    /// Creates or repairs the configuration so it matches the strict snapshot. macOS asks the user
    /// to allow the VPN configuration the first time.
    public func installSecureConfiguration(relayEndpoint: String, onDemand: Bool) async throws {
        let manager = self.manager ?? NETunnelProviderManager()
        let secure = expected.secureSnapshot
        let proto = NETunnelProviderProtocol()
        proto.providerBundleIdentifier = expected.providerBundleIdentifier
        proto.serverAddress = relayEndpoint
        proto.includeAllNetworks = secure.includeAllNetworks
        proto.excludeLocalNetworks = secure.excludeLocalNetworks
        proto.excludeAPNs = secure.excludeAPNs
        proto.excludeCellularServices = secure.excludeCellularServices
        proto.excludeDeviceCommunication = secure.excludeDeviceCommunication
        proto.disconnectOnSleep = secure.disconnectOnSleep
        // Never `enforceRoutes` as a substitute (NET-04); ignored with includeAllNetworks anyway.
        manager.protocolConfiguration = proto
        manager.localizedDescription = Self.localizedDescription
        manager.isEnabled = secure.isEnabled
        manager.onDemandRules = [Self.connectRule]
        // On only when the extension can start without the app (it holds the configuration).
        manager.isOnDemandEnabled = onDemand && secure.isOnDemandEnabled
        try await manager.saveToPreferences()
        try await manager.loadFromPreferences()
        self.manager = manager
    }

    public enum ConnectError: Error, Sendable, Equatable {
        case noImportedConfiguration
        case configurationNotSecure([String])
    }

    static var connectRule: NEOnDemandRuleConnect {
        let rule = NEOnDemandRuleConnect()
        rule.interfaceTypeMatch = .any
        return rule
    }

    /// Writes the strict configuration, verifies it by read-back, then starts the tunnel with a
    /// freshly imported configuration if there is one, otherwise with the extension's stored copy.
    public func connect() async throws {
        guard hasConfiguration, let summary = importedSummary else { throw ConnectError.noImportedConfiguration }
        let fresh = configurationText
        // On-demand only when the extension already holds a configuration (not for a first import).
        try await installSecureConfiguration(relayEndpoint: summary.relayEndpoint, onDemand: fresh == nil && extensionHasConfiguration)
        if case .mismatch(let fields) = expected.check(snapshot()), fields != ["isOnDemandEnabled"] {
            throw ConnectError.configurationNotSecure(fields)
        }
        let options: [String: NSObject]? = fresh.map { [TunnelStartOption.wireGuardConfiguration: $0 as NSString] }
        try manager?.connection.startVPNTunnel(options: options)
    }

    /// Turns off auto-reconnect, then stops the tunnel, so it stays disconnected. Whether macOS keeps
    /// dropping traffic afterwards is measured, not assumed (NET-10; docs/experiments/NET-01.md).
    public func disconnect() async {
        try? await setOnDemand(false)
        manager?.connection.stopVPNTunnel()
    }

    func setOnDemand(_ enabled: Bool) async throws {
        guard let manager, manager.isOnDemandEnabled != enabled else { return }
        manager.isOnDemandEnabled = enabled
        if enabled { manager.onDemandRules = [Self.connectRule] }
        try await manager.saveToPreferences()
        try await manager.loadFromPreferences()
    }

    private func sendSimple(_ request: ProviderRequest) async -> Bool {
        guard let session = manager?.connection as? NETunnelProviderSession, status == .connected else { return false }
        return await withCheckedContinuation { continuation in
            let once = OnceFlag()
            do {
                try session.sendProviderMessage(request.data) { reply in
                    if once.claim() { continuation.resume(returning: reply != nil) }
                }
            } catch {
                if once.claim() { continuation.resume(returning: false) }
            }
        }
    }

    /// Removes Nameless's VPN configuration entirely. With no configuration, macOS stops enforcing
    /// `includeAllNetworks`, so this always restores the normal connection (recovery path).
    public func removeConfiguration() async throws {
        try await manager?.removeFromPreferences()
        manager = nil
    }

    public var connection: NEVPNConnection? { manager?.connection }

    public var status: VPNConnectionStatus {
        guard let status = manager?.connection.status else { return .invalid }
        return Self.map(status)
    }

    /// Read-back of the security-relevant fields (NET-02 (a)). Routes are not visible here.
    public func snapshot() -> TunnelConfigurationSnapshot? {
        guard let manager, let proto = manager.protocolConfiguration as? NETunnelProviderProtocol else { return nil }
        return TunnelConfigurationSnapshot(
            providerBundleIdentifier: proto.providerBundleIdentifier,
            isEnabled: manager.isEnabled,
            isOnDemandEnabled: manager.isOnDemandEnabled,
            includeAllNetworks: proto.includeAllNetworks,
            excludeLocalNetworks: proto.excludeLocalNetworks,
            excludeAPNs: proto.excludeAPNs,
            excludeCellularServices: proto.excludeCellularServices,
            excludeDeviceCommunication: proto.excludeDeviceCommunication,
            disconnectOnSleep: proto.disconnectOnSleep,
            includedRoutes: nil,
            excludedRoutes: nil
        )
    }

    /// Asks the extension for its status (handshake age, counters). `nil` if it does not answer.
    public func providerStatus(timeout: Duration = .seconds(3)) async -> TunnelStatusReport? {
        guard let session = manager?.connection as? NETunnelProviderSession, status == .connected else { return nil }
        return await withCheckedContinuation { continuation in
            let once = OnceFlag()
            do {
                try session.sendProviderMessage(ProviderRequest.status.data) { reply in
                    guard once.claim() else { return }
                    continuation.resume(returning: reply.flatMap { try? JSONDecoder().decode(TunnelStatusReport.self, from: $0) })
                }
            } catch {
                if once.claim() { continuation.resume(returning: nil) }
                return
            }
            Task {
                try? await Task.sleep(for: timeout)
                if once.claim() { continuation.resume(returning: nil) }
            }
        }
    }

    #if DEBUG
    /// DEBUG only: asks the extension to cancel its own tunnel (fail-closed experiment).
    public func simulateProviderFailure() {
        guard let session = manager?.connection as? NETunnelProviderSession else { return }
        try? session.sendProviderMessage(ProviderRequest.simulateFailure.data) { _ in }
    }

    /// DEBUG only: asks the extension to restart and act as if the relay were unreachable.
    public func simulateRelayOutage() {
        guard let session = manager?.connection as? NETunnelProviderSession else { return }
        try? session.sendProviderMessage(ProviderRequest.simulateRelayOutage.data) { _ in }
    }
    #endif

    nonisolated static func map(_ status: NEVPNStatus) -> VPNConnectionStatus {
        switch status {
        case .invalid: return .invalid
        case .disconnected: return .disconnected
        case .connecting: return .connecting
        case .connected: return .connected
        case .reasserting: return .reasserting
        case .disconnecting: return .disconnecting
        @unknown default: return .invalid
        }
    }
}

/// Resumes a continuation exactly once across callback and timeout.
final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false
    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if claimed { return false }
        claimed = true
        return true
    }
}

/// Real evidence for the Network Guardian (NET-02 (a)–(c)): VPN status from the system,
/// configuration read-back, and handshake age reported by the extension.
public final class ManagedTunnelStatusSource: TunnelStatusSource {
    private let manager: TunnelManager

    public init(manager: TunnelManager) {
        self.manager = manager
    }

    public func connectionStatus() async -> VPNConnectionStatus {
        // The Guardian may check before the app has loaded its VPN configuration.
        if await !MainActor.run(body: { manager.isLoaded }) {
            try? await manager.load()
        }
        return await MainActor.run { manager.status }
    }

    public func configurationReadBack() async -> ConfigurationCheck {
        await MainActor.run { manager.expected.check(manager.snapshot()) }
    }

    public func handshakeAge() async -> Duration? {
        guard let report = await manager.providerStatus(), let ms = report.handshakeAgeMs else { return nil }
        return .milliseconds(ms)
    }
}
