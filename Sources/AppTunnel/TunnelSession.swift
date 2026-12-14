import Foundation
import Network
import WireGuardConfig
import WireGuardEngine

/// One running tunnel: the UDP socket to the relay, the WireGuard session, and the TCP/IP stack
/// whose packets go through it. Confined to `queue`.
///
/// The relay side follows the same rules as the tunnel extension (NET-05): a socket that dies is
/// replaced with a fresh handshake, while the stack and its connections stay.
final class TunnelSession: @unchecked Sendable {
    private let queue: DispatchQueue
    private let relay: NWEndpoint
    private let engine: any WireGuardEngine
    private var dataPlane: TunnelDataPlane!
    let stack: NetStack
    let resolver: TunnelResolver

    private var connection: NWConnection?
    private var watch = RelaySocketWatch()
    private(set) var socketReconnects = 0
    private var tickTimer: (any DispatchSourceTimer)?
    private var pollTimer: (any DispatchSourceTimer)?
    private var pumpScheduled = false
    private var stopped = false
    private let started = ContinuousClock.now

    /// Called on every pump, so proxied connections can move their data.
    var serviceStreams: () -> Void = {}

    init?(relay: NWEndpoint, engine: any WireGuardEngine, plan: TunnelNetworkPlan, queue: DispatchQueue) {
        guard let stack = NetStack(ipv4: plan.ipv4Addresses.first.flatMap { IPAddress($0.address) },
                                   ipv6: plan.ipv6Addresses.first.flatMap { IPAddress($0.address) }, mtu: plan.mtu) else { return nil }
        self.relay = relay
        self.engine = engine
        self.stack = stack
        self.queue = queue
        resolver = TunnelResolver(stack: stack, servers: plan.dnsServers.compactMap(IPAddress.init), ipv6: !plan.dropsIPv6)
        dataPlane = TunnelDataPlane(
            engine: engine, plan: plan,
            sendToRelay: { [weak self] datagram in self?.send(datagram) },
            writeToTunnel: { [stack] packets, _ in packets.forEach(stack.input) }
        )
    }

    deinit { stop() }

    var now: Int64 { Int64((ContinuousClock.now - started) / .milliseconds(1)) }
    var handshakeAge: Duration? { engine.handshakeAge }
    var counters: TunnelDataPlane.Counters { dataPlane.counters }

    func start() {
        openConnection()
        let tick = DispatchSource.makeTimerSource(queue: queue)
        tick.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(250), leeway: .milliseconds(25))
        tick.setEventHandler { [weak self] in self?.onTick() }
        tick.resume()
        tickTimer = tick
        let poll = DispatchSource.makeTimerSource(queue: queue)
        poll.schedule(deadline: .distantFuture)
        poll.setEventHandler { [weak self] in self?.pump() }
        poll.resume()
        pollTimer = poll
    }

    func stop() {
        stopped = true
        tickTimer?.cancel(); tickTimer = nil
        pollTimer?.cancel(); pollTimer = nil
        connection?.cancel(); connection = nil
        serviceStreams = {}
    }

    // MARK: Moving data

    /// Runs the stack soon. Many events in a row cause one run.
    func schedulePump() {
        guard !pumpScheduled, !stopped else { return }
        pumpScheduled = true
        queue.async { [weak self] in
            guard let self else { return }
            self.pumpScheduled = false
            self.pump()
        }
    }

    private func pump() {
        guard !stopped else { return }
        // First pass takes in what arrived; the second sends what that made possible (answers,
        // window updates for data just read).
        _ = runStack()
        resolver.service(now: now)
        serviceStreams()
        let next = runStack()
        pollTimer?.schedule(deadline: next.map { .now() + .milliseconds(Int(clamping: max($0, 1))) } ?? .distantFuture)
    }

    private func runStack() -> Int64? {
        let next = stack.poll(atMilliseconds: now)
        var packets: [Data] = []
        while let packet = stack.output() { packets.append(packet) }
        if !packets.isEmpty { dataPlane.handleTunnelPackets(packets) }
        return next
    }

    private func onTick() {
        if watch.shouldReopen(now: .now, handshakeAge: engine.handshakeAge) { reopenConnection() }
        dataPlane.tick()
        pump()
    }

    // MARK: Relay socket

    private func send(_ datagram: Data) {
        // Not ready means no path yet: drop, as in the extension.
        guard let connection, connection.state == .ready else { return }
        connection.send(content: datagram, completion: .contentProcessed { [weak self] error in
            guard let self, error != nil, self.connection === connection else { return }
            self.watch.socketIsUnusable()
        })
    }

    /// Replaces the socket and the WireGuard session; also used after waking from sleep.
    func reopenConnection() {
        guard !stopped else { return }
        socketReconnects += 1
        engine.reset()
        openConnection()
    }

    private func openConnection() {
        connection?.cancel()
        let connection = NWConnection(to: relay, using: .udp)
        self.connection = connection
        watch.opened(at: .now)
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection, self.connection === connection else { return }
            switch state {
            case .ready:
                self.engine.reset()
                self.dataPlane.startHandshake()
                self.receive(on: connection)
            case .failed:
                self.watch.socketIsUnusable()
            default:
                break
            }
        }
        connection.viabilityUpdateHandler = { [weak self, weak connection] viable in
            guard let self, let connection, self.connection === connection, !viable else { return }
            self.watch.socketIsUnusable()
        }
        connection.betterPathUpdateHandler = { [weak self, weak connection] better in
            guard let self, let connection, self.connection === connection, better else { return }
            self.watch.socketIsUnusable()
        }
        connection.start(queue: queue)
    }

    private func receive(on connection: NWConnection) {
        connection.receiveMessage { [weak self, weak connection] data, _, _, error in
            guard let self, let connection, self.connection === connection else { return }
            if let data, !data.isEmpty {
                self.dataPlane.handleDatagram(data)
                self.schedulePump()
            }
            if error == nil { self.receive(on: connection) }
        }
    }
}
