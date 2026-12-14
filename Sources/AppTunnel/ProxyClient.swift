import Foundation
import Network
import WireGuardConfig
import WireGuardEngine

/// One connection from WebKit (or Nameless's own checks) to the private proxy: the SOCKS5
/// handshake, then bytes in both directions between it and a TCP connection inside the tunnel.
/// Confined to the tunnel's queue.
final class ProxyClient: @unchecked Sendable {
    private static let chunk = 64 * 1024
    private static let handshakeLimit: Duration = .seconds(10)
    /// How long one address may take to answer before the next is tried.
    private static let connectLimit: Int64 = 8000
    private static let maxAddresses = 3

    private enum State {
        case handshaking(SOCKS5Handshake)
        case resolving
        case connecting(UInt32, deadline: Int64)
        case relaying(UInt32)
        case closed
    }

    private let connection: NWConnection
    private let queue: DispatchQueue
    private let session: () -> TunnelSession?
    private let onClose: (ProxyClient) -> Void
    private var state: State
    /// The tunnel this connection runs through. It ends with it.
    private weak var tunnel: TunnelSession?
    private var addresses: [IPAddress] = []
    private var port: UInt16 = 0
    /// Data from the client not yet taken by the stack. Reading pauses while there is any.
    private var upload = Data()
    private var reading = false
    private var writing = false
    private var clientFinished = false
    private var clientFinishForwarded = false
    private var peerFinishForwarded = false

    init(connection: NWConnection, credentials: SOCKS5Handshake.Credentials, queue: DispatchQueue,
         session: @escaping () -> TunnelSession?, onClose: @escaping (ProxyClient) -> Void) {
        self.connection = connection
        self.queue = queue
        self.session = session
        self.onClose = onClose
        state = .handshaking(SOCKS5Handshake(credentials: credentials))
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.close(abruptly: true)
            default: break
            }
        }
        connection.start(queue: queue)
        read()
        queue.asyncAfter(deadline: .now() + .seconds(Int(Self.handshakeLimit.components.seconds))) { [weak self] in
            if let self, case .handshaking = self.state { self.close(abruptly: true) }
        }
    }

    // MARK: Client side

    private func read() {
        guard !reading, !clientFinished, upload.isEmpty else { return }
        switch state {
        case .handshaking, .relaying: break
        case .resolving, .connecting, .closed: return
        }
        reading = true
        connection.receive(minimumIncompleteLength: 1, maximumLength: Self.chunk) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            self.reading = false
            if case .closed = self.state { return }
            if error != nil { return self.close(abruptly: true) }
            if isComplete { self.clientFinished = true }
            switch self.state {
            case .handshaking(var handshake):
                if self.clientFinished { return self.close(abruptly: true) }
                let step = handshake.receive(data ?? Data())
                self.state = .handshaking(handshake)
                self.perform(step)
            default:
                if let data { self.upload.append(data) }
                self.tunnel?.schedulePump()
            }
        }
    }

    private func perform(_ step: SOCKS5Handshake.Step) {
        guard case .handshaking(var handshake) = state else { return }
        switch step {
        case .needMore:
            read()
        case .reply(let data):
            write(data)
            let next = handshake.next()
            state = .handshaking(handshake)
            perform(next)
        case .refuse(let data):
            refuse(data)
        case .connect(let destination, let port, let rest):
            self.port = port
            upload = rest
            open(destination)
        }
    }

    private func write(_ data: Data) {
        guard !data.isEmpty else { return }
        connection.send(content: data, completion: .contentProcessed { _ in })
    }

    /// Says why, then closes.
    private func refuse(_ data: Data) {
        guard !data.isEmpty else { return close(abruptly: true) }
        connection.send(content: data, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] _ in
            self?.close(abruptly: false)
        })
    }

    // MARK: Tunnel side

    private func open(_ destination: SOCKS5Handshake.Destination) {
        // No tunnel: refuse. There is no other way out of here.
        guard let tunnel = session() else { return refuse(SOCKS5Handshake.Reply.failed.message) }
        self.tunnel = tunnel
        state = .resolving
        switch destination {
        case .address(let address):
            connect(to: [address])
        case .host(let host):
            guard !Self.isLocalName(host) else { return refuse(SOCKS5Handshake.Reply.notAllowed.message) }
            tunnel.resolver.resolve(host, now: tunnel.now) { [weak self] addresses in self?.connect(to: addresses) }
            tunnel.schedulePump()
        }
    }

    /// Names that only mean something on a local network are not sent to the resolver.
    static func isLocalName(_ host: String) -> Bool {
        var name = host.lowercased()
        if name.hasSuffix(".") { name.removeLast() }
        guard name.contains(".") else { return true }
        return [".local", ".localhost", ".lan", ".internal", ".home.arpa"].contains(where: name.hasSuffix)
    }

    private func connect(to candidates: [IPAddress]) {
        guard case .resolving = state else { return }
        guard !candidates.isEmpty else { return refuse(SOCKS5Handshake.Reply.hostUnreachable.message) }
        // CS-03: checked on the address itself, so a public name that points at a private address
        // (DNS rebinding) is refused too. Not even the in-tunnel resolver is reachable from a page.
        let filter = DestinationFilter(allowed: [])
        addresses = Array(candidates.filter { !filter.blocks($0) }.prefix(Self.maxAddresses))
        guard !addresses.isEmpty else { return refuse(SOCKS5Handshake.Reply.notAllowed.message) }
        tryNextAddress()
    }

    private func tryNextAddress() {
        while !addresses.isEmpty {
            guard let tunnel else { return close(abruptly: true) }
            if let id = tunnel.stack.connect(to: addresses.removeFirst(), port: port) {
                state = .connecting(id, deadline: tunnel.now + Self.connectLimit)
                tunnel.schedulePump()
                return
            }
        }
        state = .resolving
        refuse(SOCKS5Handshake.Reply.hostUnreachable.message)
    }

    /// Moves data between the two sides. Runs on every pump of the tunnel.
    func service() {
        guard let tunnel else { return }
        switch state {
        case .handshaking, .resolving, .closed:
            return
        case .connecting(let id, let deadline):
            switch tunnel.stack.state(of: id) {
            case .open, .peerFinished:
                state = .relaying(id)
                write(SOCKS5Handshake.Reply.succeeded.message)
                relay(id, tunnel.stack)
            case .closed:
                tunnel.stack.release(id, reset: false)
                tryNextAddress()
            case .connecting where tunnel.now >= deadline:
                tunnel.stack.release(id, reset: true)
                tryNextAddress()
            case .connecting:
                return
            }
        case .relaying(let id):
            relay(id, tunnel.stack)
        }
    }

    private func relay(_ id: UInt32, _ stack: NetStack) {
        if !upload.isEmpty {
            let sent = stack.send(upload, on: id)
            upload = sent == upload.count ? Data() : Data(upload.dropFirst(sent))
        }
        if upload.isEmpty {
            if clientFinished {
                if !clientFinishForwarded { clientFinishForwarded = true; stack.finish(id) }
            } else {
                read()
            }
        }

        // One write at a time: the stack's receive window then follows the speed of the client.
        guard !writing else { return }
        if let data = stack.receive(on: id) {
            writing = true
            connection.send(content: data, completion: .contentProcessed { [weak self] error in
                guard let self else { return }
                self.writing = false
                if error != nil { self.close(abruptly: true) } else { self.tunnel?.schedulePump() }
            })
            return
        }
        switch stack.state(of: id) {
        case .connecting, .open:
            return
        case .peerFinished:
            guard !peerFinishForwarded else { return }
            peerFinishForwarded = true
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
        case .closed:
            // Finished on our side first, or already told the client: an orderly end. Anything else
            // is a reset, and the client must see it as one.
            close(abruptly: !(peerFinishForwarded || clientFinishForwarded))
        }
    }

    func close(abruptly: Bool) {
        switch state {
        case .closed: return
        case .connecting(let id, _), .relaying(let id): tunnel?.stack.release(id, reset: abruptly)
        case .handshaking, .resolving: break
        }
        state = .closed
        upload = Data()
        tunnel?.schedulePump()
        if abruptly {
            connection.forceCancel()
        } else {
            if !peerFinishForwarded {
                connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
            }
            connection.cancel()
        }
        onClose(self)
    }
}
