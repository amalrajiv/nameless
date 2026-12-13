public import Foundation
public import NetworkExtension
import Network
public import WireGuardConfig
import WireGuardEngine

/// The Nameless packet-tunnel provider: a Mullvad-compatible WireGuard tunnel using GotaTun through
/// `WireGuardEngine`. The product extension subclasses it unchanged.
///
/// Enforcement does not live here: the app configures the tunnel with `includeAllNetworks` and no
/// exclusions (NET-01, NET-04), so macOS drops traffic whenever this provider is not connected.
/// This class's job is to bring the tunnel up correctly:
/// - It calls `setTunnelNetworkSettings` once it can forward packets (engine built, relay socket
///   ready), **without waiting for the relay to answer** (D-025). An unreachable relay then leaves
///   the tunnel up and dropping, instead of failing every start: while starts were failing, macOS
///   let sockets bound to Wi-Fi out directly (fail-closed self-test, 13 Dec 2026). The handshake is
///   retried for as long as the tunnel is up, and the app's gate stays closed until one completes.
/// - If it cannot start WireGuard at all (no or unreadable stored configuration, invalid
///   configuration, keys refused), it still brings the tunnel up, in a **blocking state** that drops
///   every packet, and reports why (D-026). A failed start would leave no tunnel, and macOS then
///   lets sockets bound to Wi-Fi out directly.
/// - Routes claim `0.0.0.0/0` and `::/0`; DNS is Mullvad's in-tunnel resolver (NET-03).
/// - `TunnelDataPlane` drops IPv6 without a tunnel address and local-network destinations.
///
/// Configuration custody (NET-07): a configuration supplied in the start options is validated, used,
/// and stored in the extension's keychain (`KeychainConfigurationVault`). A start without one — the
/// user pressing Connect later, or on-demand after sleep or a restart — uses the stored copy. The app
/// never holds the key after handing it over.
///
/// `@unchecked Sendable`: all mutable state is touched only on `queue`.
open class WireGuardTunnelProvider: NEPacketTunnelProvider, @unchecked Sendable {
    private let queue = DispatchQueue(label: "app.nameless.tunnel.dataplane")

    private var plan: TunnelNetworkPlan?
    private var dataPlane: TunnelDataPlane?
    private var connection: NWConnection?
    private var endpoint: NWEndpoint?
    private var relayDescription: String?
    private var timer: (any DispatchSourceTimer)?
    private var startCompletion: (@Sendable ((any Error)?) -> Void)?
    private var startDeadline: Date?
    private var socketReconnects = 0
    private var socketWatch = RelaySocketWatch()
    private var hasStoredConfiguration = false
    private var storeErrorCode: Int?
    /// Why the tunnel is in the blocking state (D-026), or nil when WireGuard is running.
    private var blockingReason: StartError?
    private var droppedWhileBlocking = 0
    #if DEBUG
    /// DEBUG only: until when datagrams to the relay are dropped (simulated relay outage).
    private var relayDroppedUntil: Date?
    #endif

    /// Where the configuration is kept between starts. Overridable for tests.
    open var configurationStore: any ConfigurationStore { KeychainConfigurationVault() }

    /// How long the start waits for the relay socket before bringing the tunnel up anyway. Nothing
    /// fails the start: a relay that cannot be reached leaves the tunnel up and dropping (D-025).
    open var socketReadyTimeout: TimeInterval { 10 }

    public enum StartError: LocalizedError {
        case noConfiguration
        case storedConfigurationUnreadable
        case invalidConfiguration(String)
        case engineRefusedKeys
        case handshakeTimedOut
        /// DEBUG builds only: a simulated outage is in progress (fail-closed self-test).
        case simulatedOutage

        public var errorDescription: String? {
            switch self {
            case .noConfiguration: return "No WireGuard configuration is stored. Choose your Mullvad configuration in Nameless and connect."
            case .storedConfigurationUnreadable: return "The stored WireGuard configuration could not be read. Choose it again in Nameless."
            case .invalidConfiguration(let why): return "The WireGuard configuration was refused: \(why)"
            case .engineRefusedKeys: return "The WireGuard engine refused the keys."
            case .handshakeTimedOut: return "The relay did not complete a WireGuard handshake in time."
            case .simulatedOutage: return "A simulated outage is in progress (Debug self-test)."
            }
        }
    }

    // MARK: Start / stop

    override open func startTunnel(options: [String: NSObject]?, completionHandler: @escaping @Sendable ((any Error)?) -> Void) {
        #if DEBUG
        // Like a start that cannot succeed: until the outage ends every start, including the ones
        // on-demand makes, takes the same path as a real fatal start error (D-026).
        if SimulatedOutageClock(defaults: .standard).isActive() {
            queue.async { self.startBlocking(.simulatedOutage, completion: completionHandler) }
            return
        }
        #endif
        let store = configurationStore
        // Resolve on the caller's thread so only Sendable values cross onto the queue.
        let (source, storeError) = StartConfigurationResolver.resolve(options: options, store: store)
        let failedStatus: Int? = (storeError as? KeychainConfigurationVault.VaultError).flatMap {
            if case .status(let code) = $0 { return Int(code) } else { return nil }
        }
        let storeFailed = storeError != nil
        queue.async {
            switch source {
            case .supplied(let text):
                self.start(with: text, storeAfterValidation: store, completion: completionHandler)
            case .stored(let text):
                self.hasStoredConfiguration = true
                self.start(with: text, storeAfterValidation: nil, completion: completionHandler)
            case .none:
                self.storeErrorCode = failedStatus
                self.startBlocking(storeFailed ? .storedConfigurationUnreadable : .noConfiguration, completion: completionHandler)
            }
        }
    }

    override open func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping @Sendable () -> Void) {
        queue.async {
            self.blockingReason = nil
            self.tearDown()
            completionHandler()
        }
    }

    /// Closes this session's socket and timer. macOS keeps the extension process across restarts,
    /// so anything left open stays open next to the following session's.
    private func tearDown() {
        timer?.cancel()
        timer = nil
        connection?.cancel()
        connection = nil
        dataPlane = nil
    }

    deinit {
        timer?.cancel()
        connection?.cancel()
    }

    override open func wake() {
        // Sleep can leave a stale session and a dead socket: replace both (NET-05).
        queue.async {
            guard self.dataPlane != nil else { return }
            self.reopenConnection()
        }
    }

    private func start(with text: String, storeAfterValidation store: (any ConfigurationStore)?, completion: @escaping @Sendable ((any Error)?) -> Void) {
        let config: WireGuardConfiguration
        do {
            config = try WireGuardConfigParser.parse(text)
        } catch {
            startBlocking(.invalidConfiguration(error.userMessage), completion: completion)
            return
        }
        let violations = TunnelPolicy.violations(of: config)
        guard violations.isEmpty else {
            startBlocking(.invalidConfiguration("\(violations)"), completion: completion)
            return
        }
        let plan = TunnelNetworkPlan(config: config)
        guard let engine = GotaTunEngine(config: config, plan: plan) else {
            startBlocking(.engineRefusedKeys, completion: completion)
            return
        }
        // Only a configuration that passed every check is stored (NET-07).
        if let store {
            do {
                try store.save(text)
                hasStoredConfiguration = true
                storeErrorCode = nil
            } catch {
                hasStoredConfiguration = false
                if case .status(let code)? = error as? KeychainConfigurationVault.VaultError { storeErrorCode = Int(code) }
            }
        }
        self.plan = plan
        #if DEBUG
        relayDroppedUntil = SimulatedOutageClock(defaults: .standard, kind: .relayUnreachable).activeUntil()
        #endif
        relayDescription = config.peer.endpoint.description
        dataPlane = TunnelDataPlane(
            engine: engine, plan: plan,
            sendToRelay: { [weak self] datagram in
                guard let self else { return }
                #if DEBUG
                if let until = self.relayDroppedUntil, Date() < until { return }
                #endif
                // Not ready means no path yet. Drop rather than queue: the handshake restarts when
                // the socket becomes ready, and anything queued now would be stale by then.
                guard let connection = self.connection, connection.state == .ready else { return }
                connection.send(content: datagram, completion: .contentProcessed { [weak self] error in
                    guard let self, error != nil, self.connection === connection else { return }
                    self.socketWatch.socketIsUnusable()
                })
            },
            writeToTunnel: { [weak self] packets, families in
                self?.packetFlow.writePackets(packets, withProtocols: families)
            }
        )
        let address = config.peer.endpoint.address
        let host: NWEndpoint.Host = address.family == .ipv4 ? .ipv4(IPv4Address(address.text)!) : .ipv6(IPv6Address(address.text)!)
        endpoint = .hostPort(host: host, port: NWEndpoint.Port(rawValue: config.peer.endpoint.port)!)
        startCompletion = completion
        startDeadline = Date().addingTimeInterval(socketReadyTimeout)
        openConnection()
        startTimer()
    }

    // MARK: Blocking state (D-026)

    /// Brings the tunnel up with no WireGuard behind it: every route and all DNS go into the tunnel
    /// and every packet is dropped. Called on `queue`.
    private func startBlocking(_ reason: StartError, completion: @escaping @Sendable ((any Error)?) -> Void) {
        blockingReason = reason
        setTunnelNetworkSettings(Self.blockingNetworkSettings()) { error in
            self.queue.async {
                completion(error)
                if error == nil { self.dropPackets() }
            }
        }
    }

    private func dropPackets() {
        packetFlow.readPackets { [weak self] packets, _ in
            guard let self else { return }
            self.queue.async {
                guard self.blockingReason != nil else { return }
                self.droppedWhileBlocking += packets.count
                self.dropPackets()
            }
        }
    }

    /// Settings for the blocking state: the same routes as a working tunnel (`0.0.0.0/0`, `::/0`,
    /// DNS for every domain), on documentation-range placeholder addresses that lead nowhere.
    public static func blockingNetworkSettings() -> NEPacketTunnelNetworkSettings {
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "192.0.2.1")
        let ipv4 = NEIPv4Settings(addresses: ["192.0.2.2"], subnetMasks: ["255.255.255.255"])
        ipv4.includedRoutes = [NEIPv4Route.default()]
        settings.ipv4Settings = ipv4
        let ipv6 = NEIPv6Settings(addresses: ["fd6e:616d:656c:6573::1"],
                                  networkPrefixLengths: [NSNumber(value: TunnelNetworkPlan.maxIPv6InterfacePrefix)])
        ipv6.includedRoutes = [NEIPv6Route.default()]
        settings.ipv6Settings = ipv6
        let dns = NEDNSSettings(servers: ["192.0.2.3"])
        dns.matchDomains = [""]
        settings.dnsSettings = dns
        settings.mtu = 1280
        return settings
    }

    // MARK: Relay socket

    private func openConnection() {
        guard let endpoint else { return }
        connection?.cancel()
        let connection = NWConnection(to: endpoint, using: .udp)
        self.connection = connection
        socketWatch.opened(at: .now)
        // Every handler ignores a connection that has been replaced.
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection, self.connection === connection else { return }
            switch state {
            case .ready:
                // A handshake started while there was no path never left: start over.
                self.dataPlane?.engine.reset()
                self.dataPlane?.startHandshake()
                self.receive(on: connection)
                self.completeStartIfPending()
            case .failed:
                self.socketWatch.socketIsUnusable()
            default:
                break
            }
        }
        connection.viabilityUpdateHandler = { [weak self, weak connection] viable in
            guard let self, let connection, self.connection === connection, !viable else { return }
            self.socketWatch.socketIsUnusable()
        }
        connection.betterPathUpdateHandler = { [weak self, weak connection] better in
            guard let self, let connection, self.connection === connection, better else { return }
            self.socketWatch.socketIsUnusable()
        }
        connection.start(queue: queue)
    }

    /// Replaces the relay socket and drops the session (NET-05). The tunnel stays up meanwhile, so
    /// macOS keeps capturing traffic, and the handshake age is unknown until the relay answers on
    /// the new socket, so the app's gate cannot open on the old session.
    private func reopenConnection() {
        socketReconnects += 1
        dataPlane?.engine.reset()
        openConnection()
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
        if socketWatch.shouldReopen(now: .now, handshakeAge: dataPlane.engine.handshakeAge) { reopenConnection() }
        dataPlane.tick()
        // A relay socket that is still not usable (no path to the relay yet) does not fail the
        // start either: the tunnel comes up and drops, and the socket keeps retrying (D-025, D-026).
        if startCompletion != nil, let deadline = startDeadline, Date() > deadline {
            completeStartIfPending()
        }
    }

    /// The provider can forward packets: hand the routes to macOS now (spec §8.4 as read in D-025).
    /// Packets that arrive before the handshake completes stay inside the tunnel: the engine queues
    /// or drops them, and nothing leaves except encrypted datagrams to the relay.
    private func completeStartIfPending() {
        guard let completion = startCompletion else { return }
        startCompletion = nil
        applySettings { error in
            completion(error)
            if error == nil { self.readPackets() }
        }
    }

    // MARK: Network settings

    private func applySettings(_ done: @escaping @Sendable ((any Error)?) -> Void) {
        guard let plan else { return }
        setTunnelNetworkSettings(Self.networkSettings(for: plan)) { error in
            self.queue.async { done(error) }
        }
    }

    /// `NEPacketTunnelNetworkSettings` for a plan: full routes for both families, in-tunnel DNS for
    /// every domain, IPv6 interface prefix at most /120 (D-016).
    public static func networkSettings(for plan: TunnelNetworkPlan) -> NEPacketTunnelNetworkSettings {
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: plan.tunnelRemoteAddress)

        let ipv4 = NEIPv4Settings(addresses: plan.ipv4Addresses.map(\.address), subnetMasks: plan.ipv4Addresses.map(\.subnetMask))
        ipv4.includedRoutes = [NEIPv4Route(destinationAddress: "0.0.0.0", subnetMask: "0.0.0.0")]
            + plan.ipv4Addresses.map { address in
                let route = NEIPv4Route(destinationAddress: address.address, subnetMask: address.subnetMask)
                route.gatewayAddress = address.address
                return route
            }
        settings.ipv4Settings = ipv4

        // Without a tunnel IPv6 address, a unique-local placeholder still lets ::/0 be claimed so
        // IPv6 enters the tunnel, where the data plane drops it (NET-03).
        let v6 = plan.ipv6Addresses.isEmpty
            ? [(address: "fd6e:616d:656c:6573::1", prefixLength: TunnelNetworkPlan.maxIPv6InterfacePrefix)]
            : plan.ipv6Addresses
        let ipv6 = NEIPv6Settings(addresses: v6.map(\.address), networkPrefixLengths: v6.map { NSNumber(value: $0.prefixLength) })
        ipv6.includedRoutes = [NEIPv6Route(destinationAddress: "::", networkPrefixLength: 0)]
            + v6.map { address in
                let route = NEIPv6Route(destinationAddress: address.address, networkPrefixLength: NSNumber(value: address.prefixLength))
                route.gatewayAddress = address.address
                return route
            }
        settings.ipv6Settings = ipv6

        let dns = NEDNSSettings(servers: plan.dnsServers)
        dns.matchDomains = plan.dnsMatchDomains
        settings.dnsSettings = dns
        settings.mtu = NSNumber(value: plan.mtu)
        return settings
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

    // MARK: App messages

    override open func handleAppMessage(_ messageData: Data, completionHandler: (@Sendable (Data?) -> Void)?) {
        // Untrusted input (APP-02): only exact, known requests are accepted.
        guard let request = ProviderRequest(data: messageData) else {
            completionHandler?(nil)
            return
        }
        queue.async {
            switch request {
            case .status:
                completionHandler?(try? JSONEncoder().encode(self.statusReport()))
            case .forgetStoredConfiguration:
                do {
                    try self.configurationStore.delete()
                    self.hasStoredConfiguration = false
                    completionHandler?(Data("ok".utf8))
                } catch {
                    completionHandler?(nil)
                }
            case .simulateFailure:
                #if DEBUG
                SimulatedOutageClock(defaults: .standard).begin()
                completionHandler?(Data("ok".utf8))
                self.tearDown()
                self.cancelTunnelWithError(StartError.handshakeTimedOut)
                #else
                completionHandler?(nil)
                #endif
            case .simulateRelayOutage:
                #if DEBUG
                // Restart through on-demand so the start path itself meets the dead relay.
                SimulatedOutageClock(defaults: .standard, kind: .relayUnreachable).begin()
                completionHandler?(Data("ok".utf8))
                self.tearDown()
                self.cancelTunnelWithError(StartError.handshakeTimedOut)
                #else
                completionHandler?(nil)
                #endif
            }
        }
    }

    private func statusReport() -> TunnelStatusReport {
        let counters = dataPlane?.counters ?? TunnelDataPlane.Counters()
        let age = dataPlane?.engine.handshakeAge.map { Int($0 / .milliseconds(1)) }
        return TunnelStatusReport(
            handshakeAgeMs: age,
            packetsFromTunnel: counters.packetsFromTunnel, packetsToTunnel: counters.packetsToTunnel,
            datagramsSent: counters.datagramsSent, datagramsReceived: counters.datagramsReceived,
            droppedIPv6: counters.droppedIPv6, droppedLocalDestination: counters.droppedLocalDestination,
            droppedMalformed: counters.droppedMalformed, rejectedByEngine: dataPlane?.engine.rejectedCount ?? 0,
            socketReconnects: socketReconnects, relayEndpoint: relayDescription,
            hasStoredConfiguration: hasStoredConfiguration, storeErrorCode: storeErrorCode,
            cleartextHTTPConnections: counters.cleartextHTTPConnections,
            blockingReason: blockingReason.map { $0.errorDescription ?? "\($0)" }
        )
    }
}

#if DEBUG
/// DEBUG ONLY: when a simulated outage ends. Kept in the extension's own (root) defaults so it
/// survives the provider being torn down and started again by on-demand.
struct SimulatedOutageClock {
    enum Kind: String {
        /// The provider refuses to start (models a fatal start error or a crashed provider).
        case providerDown = "nameless.debug.simulated-outage-until.v1"
        /// The provider runs but every datagram to the relay is dropped (models an unreachable relay).
        case relayUnreachable = "nameless.debug.simulated-relay-outage-until.v1"
    }

    let defaults: UserDefaults
    var kind: Kind = .providerDown

    func begin(now: Date = Date()) {
        defaults.set(now.addingTimeInterval(TimeInterval(ProviderRequest.simulatedOutageSeconds)), forKey: kind.rawValue)
    }

    /// When the outage ends, if one is in progress.
    func activeUntil(now: Date = Date()) -> Date? {
        isActive(now: now) ? defaults.object(forKey: kind.rawValue) as? Date : nil
    }

    /// True while the outage lasts; clears the marker once it is over.
    func isActive(now: Date = Date()) -> Bool {
        guard let until = defaults.object(forKey: kind.rawValue) as? Date else { return false }
        if now < until { return true }
        defaults.removeObject(forKey: kind.rawValue)
        return false
    }
}
#endif
