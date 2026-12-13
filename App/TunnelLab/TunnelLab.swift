import Foundation
import Network
import NetworkExtension
import Observation
import SystemExtensions
import WireGuardConfig

/// Drives the spike: System Extension activation (OSSystemExtensionRequest) and the VPN
/// configuration (NETunnelProviderManager). Every step is logged to the window so the result
/// can be copied into docs/experiments/Q15.md.
@MainActor
@Observable
final class TunnelLab: NSObject {
    static let extensionID = "app.nameless.TunnelLab.PacketTunnel"

    var extensionState = "unknown"
    var configurationState = "unknown"
    var connectionState = "unknown"
    var providerReply = "—"
    var events: [String] = []

    /// Key-free summary of the imported WireGuard configuration, or nil.
    var importedSummary: [String] = []
    var importProblems: [String] = []
    var hasImportedConfig: Bool { importedConfigText != nil }

    private var manager: NETunnelProviderManager?
    private var statusObserver: NSObjectProtocol?
    /// The pasted configuration, including its private key. Memory only: never written to disk,
    /// to UserDefaults or to the VPN preferences. Passed to the extension in the start options.
    private var importedConfigText: String?

    // MARK: WireGuard configuration (memory only)

    func importConfig(_ text: String) {
        importedConfigText = nil
        importedSummary = []
        importProblems = []
        do {
            let config = try WireGuardConfigParser.parse(text)
            let violations = TunnelPolicy.violations(of: config)
            guard violations.isEmpty else {
                importProblems = violations.map { "\($0)" }
                record("Import refused: \(importProblems.joined(separator: ", "))")
                return
            }
            importedConfigText = text
            let plan = TunnelNetworkPlan(config: config)
            importedSummary = [
                "Relay: \(config.peer.endpoint)",
                "Relay key: \(config.peer.publicKey.publicFingerprint)…",
                "Tunnel addresses: \(config.interface.addresses.map(\.description).joined(separator: ", "))",
                "DNS: \(plan.dnsServers.joined(separator: ", "))",
                "IPv6: \(plan.dropsIPv6 ? "dropped (no IPv6 tunnel address)" : "through the tunnel")",
                "Keepalive: \(plan.persistentKeepalive) s · MTU \(plan.mtu)",
            ] + TunnelPolicy.notes(for: config).map { "Note: \($0)" }
            record("Imported configuration for relay \(config.peer.endpoint)")
        } catch {
            importProblems = [error.userMessage]
            record("Import failed: \(error.userMessage)")
        }
    }

    /// Reads a user-chosen file (sandbox grants access to that file only) and imports it.
    /// The file is read once; Nameless keeps no reference to it.
    func importConfigFile(at url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? Int, size <= WireGuardConfigParser.maxSize else {
            importProblems = ["That file is too large to be a WireGuard configuration."]
            return
        }
        guard let data = try? Data(contentsOf: url), let text = String(data: data, encoding: .utf8) else {
            importProblems = ["The file could not be read as text."]
            return
        }
        importConfig(text)
    }

    func forgetConfig() {
        importedConfigText = nil
        importedSummary = []
        importProblems = []
        record("Configuration forgotten")
    }

    func connectWireGuard() async {
        guard let text = importedConfigText else { record("Import a configuration first"); return }
        await installConfiguration(serverAddress: "WireGuard relay (lab)")
        guard let manager else { return }
        do {
            try manager.connection.startVPNTunnel(options: ["wireguardConfig": text as NSString])
            record("startVPNTunnel (WireGuard) called")
        } catch {
            record("startVPNTunnel failed: \(error.localizedDescription)")
        }
    }

    // MARK: System Extension

    func activateExtension() {
        record("Requesting activation of \(Self.extensionID)")
        let request = OSSystemExtensionRequest.activationRequest(forExtensionWithIdentifier: Self.extensionID, queue: .main)
        request.delegate = self
        OSSystemExtensionManager.shared.submitRequest(request)
        extensionState = "activation requested"
    }

    func deactivateExtension() {
        record("Requesting deactivation")
        let request = OSSystemExtensionRequest.deactivationRequest(forExtensionWithIdentifier: Self.extensionID, queue: .main)
        request.delegate = self
        OSSystemExtensionManager.shared.submitRequest(request)
    }

    // MARK: VPN configuration

    func refresh() async {
        do {
            let managers = try await NETunnelProviderManager.loadAllFromPreferences()
            manager = managers.first { ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == Self.extensionID }
            configurationState = manager == nil ? "not installed" : (manager!.isEnabled ? "installed, enabled" : "installed, disabled")
            observeStatus()
            updateConnectionState()
        } catch {
            configurationState = "load failed"
            record("loadAllFromPreferences failed: \(error.localizedDescription)")
        }
    }

    func installConfiguration(serverAddress: String = "Tunnel Lab (no server)") async {
        let manager = self.manager ?? NETunnelProviderManager()
        let proto = NETunnelProviderProtocol()
        proto.providerBundleIdentifier = Self.extensionID
        proto.serverAddress = serverAddress
        // Spike only: none of the strict Nameless settings yet. includeAllNetworks stays false so a
        // tunnel with no server cannot cut off the Mac. The strict posture is tested with a real relay.
        proto.includeAllNetworks = false
        manager.protocolConfiguration = proto
        manager.localizedDescription = "Nameless Tunnel Lab"
        manager.isEnabled = true
        manager.isOnDemandEnabled = false
        do {
            try await manager.saveToPreferences()
            try await manager.loadFromPreferences()
            self.manager = manager
            record("Configuration saved")
        } catch {
            record("saveToPreferences failed: \(error.localizedDescription)")
        }
        await refresh()
    }

    func removeConfiguration() async {
        guard let manager else { record("No configuration to remove"); return }
        do {
            try await manager.removeFromPreferences()
            self.manager = nil
            record("Configuration removed")
        } catch {
            record("removeFromPreferences failed: \(error.localizedDescription)")
        }
        await refresh()
    }

    func connect() async {
        guard let manager else { record("Install the configuration first"); return }
        do {
            try manager.connection.startVPNTunnel()
            record("startVPNTunnel called")
        } catch {
            record("startVPNTunnel failed: \(error.localizedDescription)")
        }
    }

    func disconnect() {
        manager?.connection.stopVPNTunnel()
        record("stopVPNTunnel called")
    }

    func askProvider() async {
        guard let session = manager?.connection as? NETunnelProviderSession else { record("No session"); return }
        do {
            try session.sendProviderMessage(Data("status".utf8)) { [weak self] reply in
                let text = reply.flatMap { String(data: $0, encoding: .utf8) } ?? "no reply"
                Task { @MainActor in
                    self?.providerReply = text
                    self?.record("Provider replied: \(text)")
                }
            }
        } catch {
            record("sendProviderMessage failed: \(error.localizedDescription)")
        }
    }

    /// Sends one UDP datagram into the claimed test range. The provider should count it as dropped.
    func sendTestPacket() {
        let connection = NWConnection(host: "198.51.100.7", port: 9, using: .udp)
        connection.stateUpdateHandler = { state in
            if case .ready = state {
                connection.send(content: Data("tunnel-lab".utf8), completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        connection.start(queue: .main)
        record("Sent a UDP packet to 198.51.100.7:9")
    }

    private func observeStatus() {
        guard statusObserver == nil, let connection = manager?.connection else { return }
        statusObserver = NotificationCenter.default.addObserver(
            forName: .NEVPNStatusDidChange, object: connection, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateConnectionState() }
        }
    }

    private func updateConnectionState() {
        guard let status = manager?.connection.status else { connectionState = "no configuration"; return }
        let name: String
        switch status {
        case .invalid: name = "invalid"
        case .disconnected: name = "disconnected"
        case .connecting: name = "connecting"
        case .connected: name = "connected"
        case .reasserting: name = "reasserting"
        case .disconnecting: name = "disconnecting"
        @unknown default: name = "unknown (\(status.rawValue))"
        }
        if name != connectionState { record("Status: \(name)") }
        connectionState = name
    }

    fileprivate func record(_ message: String) {
        let stamp = Date().formatted(date: .omitted, time: .standard)
        events.append("\(stamp)  \(message)")
    }
}

extension TunnelLab: OSSystemExtensionRequestDelegate {
    nonisolated func request(
        _ request: OSSystemExtensionRequest,
        actionForReplacingExtension existing: OSSystemExtensionProperties,
        withExtension ext: OSSystemExtensionProperties
    ) -> OSSystemExtensionRequest.ReplacementAction {
        let message = "Replacing installed version \(existing.bundleShortVersion) (\(existing.bundleVersion)) with \(ext.bundleShortVersion) (\(ext.bundleVersion))"
        Task { @MainActor in self.record(message) }
        return .replace
    }

    nonisolated func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        Task { @MainActor in
            self.extensionState = "waiting for your approval"
            self.record("Needs approval: System Settings → General → Login Items & Extensions → Network Extensions")
        }
    }

    nonisolated func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        Task { @MainActor in
            self.extensionState = result == .completed ? "active" : "will complete after restart"
            self.record("Request finished: \(result == .completed ? "completed" : "willCompleteAfterReboot")")
        }
    }

    nonisolated func request(_ request: OSSystemExtensionRequest, didFailWithError error: any Error) {
        let ns = error as NSError
        Task { @MainActor in
            self.extensionState = "failed"
            self.record("Request failed: \(ns.domain) \(ns.code) \(ns.localizedDescription)")
        }
    }
}
