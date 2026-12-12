import Foundation
import NetworkExtension
import os

/// THROWAWAY SPIKE (docs/EXPERIMENTS.md Q15). Not part of the Nameless product.
///
/// A hello-world packet tunnel with no VPN server. It claims only the documentation range
/// 198.51.100.0/24 (TEST-NET-2), reads the packets sent there and drops them, and reports a count.
/// The rest of the Mac's traffic is not touched: `includeAllNetworks` is never set here.
///
/// What it proves: the System Extension activates, the VPN configuration saves, the provider
/// starts and stops, and app ↔ provider messaging works.
/// `@unchecked Sendable`: the framework calls the provider from its own queues; mutable state is
/// behind `state`'s lock and `log` is thread-safe.
final class PacketTunnelProvider: NEPacketTunnelProvider, @unchecked Sendable {
    private let log = Logger(subsystem: "app.nameless.tunnellab", category: "provider")
    private let state = OSAllocatedUnfairLock(initialState: Counters())

    private struct Counters {
        var packetsDropped = 0
        var startedAt: Date?
    }

    static let claimedRoute = "198.51.100.0"
    static let claimedMask = "255.255.255.0"

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping @Sendable ((any Error)?) -> Void) {
        Task {
            do {
                try await self.applySettings()
                completionHandler(nil)
            } catch {
                self.log.error("setTunnelNetworkSettings failed")
                completionHandler(error)
            }
        }
    }

    private func applySettings() async throws {
        log.log("startTunnel")
        // 192.0.2.1 is TEST-NET-1: there is no server; the address only labels the tunnel.
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "192.0.2.1")
        let ipv4 = NEIPv4Settings(addresses: ["10.255.255.2"], subnetMasks: ["255.255.255.255"])
        ipv4.includedRoutes = [NEIPv4Route(destinationAddress: Self.claimedRoute, subnetMask: Self.claimedMask)]
        settings.ipv4Settings = ipv4
        settings.mtu = 1280

        // DTS guidance: only apply settings once the provider can handle packets (spec §8.4).
        try await setTunnelNetworkSettings(settings)
        state.withLock { $0.startedAt = Date(); $0.packetsDropped = 0 }
        readAndDrop()
    }

    override func stopTunnel(with reason: NEProviderStopReason) async {
        log.log("stopTunnel reason=\(reason.rawValue, privacy: .public)")
    }

    override func handleAppMessage(_ messageData: Data) async -> Data? {
        // Every message is untrusted input (APP-02). The only accepted request is the literal "status".
        guard messageData == Data("status".utf8) else { return nil }
        let snapshot = state.withLock { $0 }
        let reply: [String: Any] = [
            "packetsDropped": snapshot.packetsDropped,
            "uptimeSeconds": snapshot.startedAt.map { Int(Date().timeIntervalSince($0)) } ?? -1,
        ]
        return try? JSONSerialization.data(withJSONObject: reply)
    }

    private func readAndDrop() {
        packetFlow.readPackets { [weak self] packets, _ in
            guard let self else { return }
            self.state.withLock { $0.packetsDropped += packets.count }
            self.readAndDrop()
        }
    }
}
