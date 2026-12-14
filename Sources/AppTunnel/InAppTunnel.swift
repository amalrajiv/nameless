public import Foundation
public import Network
public import WireGuardConfig
import WireGuardEngine

/// Nameless-only mode (D-024): a WireGuard tunnel that exists only inside this app, reached through
/// a private SOCKS5 proxy on this Mac. WebKit and Nameless's own checks are told to use the proxy
/// and nothing else; every other app keeps its normal connection.
///
/// What keeps traffic inside:
/// - the proxy has no way out except the tunnel: with no tunnel it refuses every request;
/// - the proxy configuration never falls back to a direct connection (`allowFailover = false`);
/// - host names are resolved inside the tunnel;
/// - private and local addresses are refused after resolution, so DNS rebinding fails too.
///
/// What does not: macOS does not enforce any of this. A request that ignored the proxy would leave
/// on the normal connection (docs/experiments/S3.md).
public final class InAppTunnel: @unchecked Sendable {
    public struct Status: Sendable, Hashable {
        public var isRunning = false
        public var isProxyReady = false
        public var handshakeAge: Duration?
        public var openConnections = 0
        public var socketReconnects = 0
        public var droppedLocalDestination = 0
        public var cleartextHTTPConnections = 0
        public init() {}
    }

    public enum StartError: Error, Sendable, Equatable {
        case proxyUnavailable
        case keysRefused
    }

    private static let maxClients = 1024

    /// All state below is confined to this queue.
    private let queue = DispatchQueue(label: "app.nameless.in-app-tunnel", qos: .userInitiated)
    private let credentials = SOCKS5Handshake.Credentials.random()
    private var listener: NWListener?
    private var proxyPort: NWEndpoint.Port?
    private var proxyWaiters: [CheckedContinuation<NWEndpoint.Port?, Never>] = []
    private var proxyFailed = false
    private var session: TunnelSession?
    private var clients: [ObjectIdentifier: ProxyClient] = [:]
    private var changeHandler: (@Sendable () -> Void)?

    public init() {}

    deinit {
        listener?.cancel()
        session?.stop()
    }

    /// Called whenever the tunnel starts or stops or the proxy fails, so the gate can re-verify.
    public func onChange(_ handler: @escaping @Sendable () -> Void) {
        queue.async { self.changeHandler = handler }
    }

    // MARK: Proxy

    /// Opens the proxy on a random port of 127.0.0.1. It lives as long as this object, whether or
    /// not a tunnel is running, because web views keep the address they were created with.
    public func openProxy() async throws(StartError) -> PrivateProxy {
        let port: NWEndpoint.Port? = await withCheckedContinuation { continuation in
            queue.async {
                if self.proxyPort != nil || self.proxyFailed { return continuation.resume(returning: self.proxyPort) }
                self.proxyWaiters.append(continuation)
                guard self.listener == nil else { return } // already opening
                let parameters = NWParameters.tcp
                parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
                parameters.acceptLocalOnly = true
                parameters.includePeerToPeer = false
                guard let listener = try? NWListener(using: parameters) else { return self.proxyChanged(to: nil) }
                self.listener = listener
                listener.newConnectionHandler = { [weak self] in self?.accept($0) }
                listener.stateUpdateHandler = { [weak self, weak listener] state in
                    guard let self, let listener, self.listener === listener else { return }
                    switch state {
                    case .ready: self.proxyChanged(to: listener.port)
                    case .failed, .cancelled: self.proxyChanged(to: nil)
                    default: break
                    }
                }
                listener.start(queue: self.queue)
            }
        }
        guard let port else { throw .proxyUnavailable }
        return PrivateProxy(port: port, credentials: credentials)
    }

    /// The proxy opened (`port`) or is gone for good. A lost port may now belong to someone else, so
    /// no other one is opened under web views that use it: the gate stays closed until relaunch.
    private func proxyChanged(to port: NWEndpoint.Port?) {
        proxyPort = port
        proxyFailed = port == nil
        proxyWaiters.forEach { $0.resume(returning: port) }
        proxyWaiters = []
        changeHandler?()
    }

    private func accept(_ connection: NWConnection) {
        guard clients.count < Self.maxClients else { return connection.forceCancel() }
        let client = ProxyClient(connection: connection, credentials: credentials, queue: queue,
                                 session: { [weak self] in self?.session },
                                 onClose: { [weak self] in self?.clients[ObjectIdentifier($0)] = nil })
        clients[ObjectIdentifier(client)] = client
        client.start()
    }

    // MARK: Tunnel

    /// Starts (or replaces) the tunnel. The configuration must already have passed `TunnelPolicy`.
    public func start(_ config: WireGuardConfiguration) async throws(StartError) {
        let started = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            queue.async {
                self.endSession()
                let plan = TunnelNetworkPlan(config: config)
                let address = config.peer.endpoint.address
                let host: NWEndpoint.Host? = address.family == .ipv4
                    ? IPv4Address(address.text).map { .ipv4($0) } : IPv6Address(address.text).map { .ipv6($0) }
                guard let host, let port = NWEndpoint.Port(rawValue: config.peer.endpoint.port),
                      let engine = GotaTunEngine(config: config, plan: plan),
                      let session = TunnelSession(relay: .hostPort(host: host, port: port), engine: engine, plan: plan, queue: self.queue) else {
                    return continuation.resume(returning: false)
                }
                session.serviceStreams = { [weak self] in
                    guard let self else { return }
                    for client in Array(self.clients.values) { client.service() }
                }
                self.session = session
                session.start()
                continuation.resume(returning: true)
                self.changeHandler?()
            }
        }
        if !started { throw .keysRefused }
    }

    /// Stops the tunnel and every connection through it. The proxy stays and refuses everything.
    public func stop() async {
        await withCheckedContinuation { continuation in
            queue.async {
                self.endSession()
                continuation.resume()
                self.changeHandler?()
            }
        }
    }

    private func endSession() {
        guard let session else { return }
        self.session = nil
        for client in Array(clients.values) { client.close(abruptly: true) }
        session.stop()
    }

    /// After waking: the socket and the session are probably dead.
    public func wake() {
        queue.async { self.session?.reopenConnection() }
    }

    public func status() async -> Status {
        await withCheckedContinuation { continuation in
            queue.async {
                var status = Status()
                status.isProxyReady = self.proxyPort != nil
                status.openConnections = self.clients.count
                if let session = self.session {
                    let counters = session.counters
                    status.isRunning = true
                    status.handshakeAge = session.handshakeAge
                    status.socketReconnects = session.socketReconnects
                    status.droppedLocalDestination = counters.droppedLocalDestination
                    status.cleartextHTTPConnections = counters.cleartextHTTPConnections
                }
                continuation.resume(returning: status)
            }
        }
    }
}

/// How to reach the in-app tunnel. Holds the proxy's password: keep it in this process.
public struct PrivateProxy: Sendable {
    let port: NWEndpoint.Port
    let credentials: SOCKS5Handshake.Credentials

    /// For every WebKit data store and URL session in Nameless-only mode. No fallback, no exceptions.
    public func configuration() -> ProxyConfiguration { make(password: credentials.password) }

    /// The same proxy with a password it refuses: whatever answers a request sent this way got there
    /// without the proxy. Used by the gate to check that "no fallback" is still true.
    public func refusedConfiguration() -> ProxyConfiguration { make(password: "refused") }

    private func make(password: String) -> ProxyConfiguration {
        var proxy = ProxyConfiguration(socksv5Proxy: .hostPort(host: .ipv4(.loopback), port: port))
        proxy.allowFailover = false
        proxy.applyCredential(username: credentials.username, password: password)
        return proxy
    }

    /// True if `configurations` is exactly one proxy, for every host, with no fallback. Checked on
    /// what a data store reads back, not on what was asked for. `excludedDomains` is not part of it:
    /// macOS 27.2.1 always reads it back as empty, so it would prove nothing. Nameless never sets it.
    public static func isConfined(_ configurations: [ProxyConfiguration]) -> Bool {
        guard configurations.count == 1, let proxy = configurations.first else { return false }
        return !proxy.allowFailover && proxy.matchDomains.isEmpty
    }
}
