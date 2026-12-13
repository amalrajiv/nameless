import Foundation
import Network
import NetworkExtension
import os
import WireGuardConfig
import WireGuardEngine

/// SPIKE (docs/EXPERIMENTS.md Q14/Q15). Not part of the Nameless product yet.
///
/// Two modes, chosen by the start options:
/// - **hello-world** (no options): claims only 198.51.100.0/24 and drops it.
/// - **WireGuard** (`options["wireguardConfig"]`): a real Mullvad-compatible tunnel using GotaTun
///   through `WireGuardEngine`, full routes (`0.0.0.0/0`, `::/0`) and in-tunnel DNS.
///
/// `includeAllNetworks` is never set by the lab, so if this provider fails, macOS falls back to the
/// normal network instead of cutting the Mac off. The fail-closed version belongs in the product
/// extension once this works.
///
/// The configuration (including the private key) arrives in the start options and is held in
/// memory only. Nothing is written to disk or to the VPN preferences.
///
/// `@unchecked Sendable`: all mutable state is touched only on `queue`.
final class PacketTunnelProvider: NEPacketTunnelProvider, @unchecked Sendable {
    private let queue = DispatchQueue(label: "app.nameless.tunnellab.dataplane")

    // hello-world mode
    private var helloPacketsDropped = 0
    private var startedAt: Date?

    // WireGuard mode
    private var plan: TunnelNetworkPlan?
    private var dataPlane: TunnelDataPlane?
    private var connection: NWConnection?
    private var endpoint: NWEndpoint?
    private var timer: DispatchSourceTimer?
    private var startCompletion: (((any Error)?) -> Void)?
    private var startDeadline: Date?
    private var reconnects = 0

    enum LabError: LocalizedError {
        case invalidConfiguration(String)
        case engineRefusedKeys
        case handshakeTimedOut
        var errorDescription: String? {
            switch self {
            case .invalidConfiguration(let why): return "Invalid WireGuard configuration: \(why)"
            case .engineRefusedKeys: return "The WireGuard engine refused the keys"
            case .handshakeTimedOut: return "No WireGuard handshake with the relay within 10 seconds"
            }
        }
    }

    // MARK: Start / stop

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping @Sendable ((any Error)?) -> Void) {
        if let text = options?["wireguardConfig"] as? String {
            queue.async { self.startWireGuard(text, completion: completionHandler) }
        } else {
            startHelloWorld(completionHandler)
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping @Sendable () -> Void) {
        queue.async {
            self.timer?.cancel()
            self.timer = nil
            self.connection?.cancel()
            self.connection = nil
            self.dataPlane = nil
            completionHandler()
        }
    }

    override func wake() {
        // After sleep the old session may be stale: start a fresh handshake (NET-05).
        queue.async {
            guard let dataPlane = self.dataPlane else { return }
            dataPlane.engine.reset()
            dataPlane.startHandshake()
        }
    }

    // MARK: WireGuard mode

    private func startWireGuard(_ text: String, completion: @escaping ((any Error)?) -> Void) {
        let config: WireGuardConfiguration
        do {
            config = try WireGuardConfigParser.parse(text)
        } catch {
            completion(LabError.invalidConfiguration("\(error)"))
            return
        }
        let violations = TunnelPolicy.violations(of: config)
        guard violations.isEmpty else {
            completion(LabError.invalidConfiguration("\(violations)"))
            return
        }
        let plan = TunnelNetworkPlan(config: config)
        guard let engine = GotaTunEngine(config: config, plan: plan) else {
            completion(LabError.engineRefusedKeys)
            return
        }
        self.plan = plan
        dataPlane = TunnelDataPlane(
            engine: engine, plan: plan,
            sendToRelay: { [weak self] datagram in
                self?.connection?.send(content: datagram, completion: .contentProcessed { _ in })
            },
            writeToTunnel: { [weak self] packets, families in
                self?.packetFlow.writePackets(packets, withProtocols: families)
            }
        )
        let address = config.peer.endpoint.address
        endpoint = .hostPort(host: address.family == .ipv4 ? .ipv4(IPv4Address(address.text)!) : .ipv6(IPv6Address(address.text)!),
                             port: NWEndpoint.Port(rawValue: config.peer.endpoint.port)!)
        startCompletion = completion
        startDeadline = Date().addingTimeInterval(10)
        openConnection()
        startTimer()
    }

    private func openConnection() {
        guard let endpoint else { return }
        connection?.cancel()
        let connection = NWConnection(to: endpoint, using: .udp)
        self.connection = connection
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.dataPlane?.startHandshake()
                self.receive(on: connection)
            case .failed:
                // Path changed or the socket died: reopen on the same endpoint (NET-05).
                self.reconnects += 1
                self.queue.asyncAfter(deadline: .now() + 1) { self.openConnection() }
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func receive(on connection: NWConnection) {
        connection.receiveMessage { [weak self] data, _, _, error in
            guard let self, self.connection === connection else { return }
            if let data, !data.isEmpty { self.dataPlane?.handleDatagram(data) }
            if error == nil { self.receive(on: connection) }
        }
    }

    private func startTimer() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(250))
        timer.setEventHandler { [weak self] in self?.onTick() }
        timer.resume()
        self.timer = timer
    }

    private func onTick() {
        guard let dataPlane else { return }
        dataPlane.tick()
        guard let completion = startCompletion else { return }

        if dataPlane.engine.handshakeAge != nil {
            // The relay answered: only now hand the routes to macOS.
            startCompletion = nil
            applySettings { error in
                completion(error)
                if error == nil { self.readPackets() }
            }
        } else if let deadline = startDeadline, Date() > deadline {
            startCompletion = nil
            timer?.cancel()
            connection?.cancel()
            completion(LabError.handshakeTimedOut)
        }
    }

    private func applySettings(_ done: @escaping ((any Error)?) -> Void) {
        guard let plan else { return }
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: plan.tunnelRemoteAddress)
        let ipv4 = NEIPv4Settings(addresses: plan.ipv4Addresses.map(\.address), subnetMasks: plan.ipv4Addresses.map(\.subnetMask))
        // Default route plus a route to each tunnel address with the address as gateway
        // (the layout wireguard-apple uses, which macOS reliably installs).
        ipv4.includedRoutes = [NEIPv4Route(destinationAddress: "0.0.0.0", subnetMask: "0.0.0.0")]
            + plan.ipv4Addresses.map { address in
                let route = NEIPv4Route(destinationAddress: address.address, subnetMask: address.subnetMask)
                route.gatewayAddress = address.address
                return route
            }
        settings.ipv4Settings = ipv4
        // Always claim ::/0 (NET-03). Without a tunnel IPv6 address, use a unique-local placeholder
        // so IPv6 enters the tunnel, where the data plane drops it. Prefixes are at most /120
        // (see TunnelNetworkPlan.ipv6Addresses).
        let v6Addresses = plan.ipv6Addresses.isEmpty ? [("fd6e:616d:656c:6573::1", 120)] : plan.ipv6Addresses.map { ($0.address, $0.prefixLength) }
        let ipv6 = NEIPv6Settings(addresses: v6Addresses.map(\.0), networkPrefixLengths: v6Addresses.map { NSNumber(value: $0.1) })
        ipv6.includedRoutes = [NEIPv6Route(destinationAddress: "::", networkPrefixLength: 0)]
            + v6Addresses.map { address in
                let route = NEIPv6Route(destinationAddress: address.0, networkPrefixLength: NSNumber(value: address.1))
                route.gatewayAddress = address.0
                return route
            }
        settings.ipv6Settings = ipv6
        let dns = NEDNSSettings(servers: plan.dnsServers)
        dns.matchDomains = plan.dnsMatchDomains
        settings.dnsSettings = dns
        settings.mtu = NSNumber(value: plan.mtu)
        setTunnelNetworkSettings(settings) { error in
            self.queue.async { done(error) }
        }
    }

    private func readPackets() {
        packetFlow.readPackets { [weak self] packets, _ in
            guard let self else { return }
            self.queue.async {
                self.dataPlane?.handleTunnelPackets(packets)
                self.readPackets()
            }
        }
    }

    // MARK: Hello-world mode

    private func startHelloWorld(_ completion: @escaping @Sendable ((any Error)?) -> Void) {
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "192.0.2.1")
        let ipv4 = NEIPv4Settings(addresses: ["10.255.255.2"], subnetMasks: ["255.255.255.255"])
        ipv4.includedRoutes = [NEIPv4Route(destinationAddress: "198.51.100.0", subnetMask: "255.255.255.0")]
        settings.ipv4Settings = ipv4
        settings.mtu = 1280
        setTunnelNetworkSettings(settings) { error in
            self.queue.async {
                self.startedAt = Date()
                completion(error)
                if error == nil { self.readAndDrop() }
            }
        }
    }

    private func readAndDrop() {
        packetFlow.readPackets { [weak self] packets, _ in
            guard let self else { return }
            self.queue.async {
                self.helloPacketsDropped += packets.count
                self.readAndDrop()
            }
        }
    }

    // MARK: App messages

    override func handleAppMessage(_ messageData: Data, completionHandler: (@Sendable (Data?) -> Void)?) {
        // Untrusted input (APP-02): the only accepted request is the literal "status".
        guard messageData == Data("status".utf8) else { completionHandler?(nil); return }
        queue.async {
            var reply: [String: Any]
            if let dataPlane = self.dataPlane {
                let c = dataPlane.counters
                reply = [
                    "mode": "wireguard",
                    "handshakeAgeMs": dataPlane.engine.handshakeAge.map { Int($0.components.seconds * 1000 + $0.components.attoseconds / 1_000_000_000_000_000) } ?? -1,
                    "packetsFromTunnel": c.packetsFromTunnel, "packetsToTunnel": c.packetsToTunnel,
                    "datagramsSent": c.datagramsSent, "datagramsReceived": c.datagramsReceived,
                    "droppedIPv6": c.droppedIPv6, "droppedLocal": c.droppedLocalDestination,
                    "droppedMalformed": c.droppedMalformed, "rejected": dataPlane.engine.rejectedCount,
                    "reconnects": self.reconnects,
                ]
            } else {
                reply = [
                    "mode": "hello-world", "packetsDropped": self.helloPacketsDropped,
                    "uptimeSeconds": self.startedAt.map { Int(Date().timeIntervalSince($0)) } ?? -1,
                ]
            }
            completionHandler?(try? JSONSerialization.data(withJSONObject: reply, options: [.sortedKeys]))
        }
    }
}
