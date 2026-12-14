import CryptoKit
import Foundation
import Network
import WireGuardConfig
import WireGuardEngine

/// The other end of the tunnel, entirely on this Mac: a WireGuard relay on a loopback UDP port, and
/// behind it an in-tunnel DNS server and one web server. No packet leaves the machine, so a request
/// that gets an answer from here can only have come through the tunnel.
/// Network has a protocol of the same name.
typealias IPAddress = WireGuardConfig.IPAddress

final class FakeInternet: @unchecked Sendable {
    static let webAddress = IPAddress("93.184.215.14")!
    static let resolver = IPAddress("10.64.0.1")!

    private let queue = DispatchQueue(label: "fake-internet")
    private let engine: GotaTunEngine
    private let dns: NetStack
    private let web: NetStack
    private let udp: NWListener
    private var client: NWConnection?
    private var dnsSocket: UInt32 = 0
    private var requests: [UInt32: Data] = [:]
    private var outgoing: [UInt32: Data] = [:]
    private var timer: (any DispatchSourceTimer)?
    private let start = ContinuousClock.now
    private var _names: [String] = []
    private var _paths: [String] = []

    /// What the DNS server answers, by name. A missing name does not exist.
    var records: [String: IPAddress] = ["site.example": webAddress]
    /// Body for each path; `/echo` returns the request body.
    var pages: [String: Data] = ["/": Data("<title>through the tunnel</title>".utf8)]

    /// Paths that answer with a redirect (307) to another address.
    var redirects: [String: String] = [:]
    /// Paths whose first answer is cut off: the headers and half the body arrive, then a reset.
    var cutOnce: Set<String> = []
    private var cutting: Set<UInt32> = []

    let configuration: WireGuardConfiguration

    init() async throws {
        let clientKey = Self.makeKey(), relayKey = Self.makeKey()
        udp = try NWListener(using: .udp, on: .any)
        engine = GotaTunEngine(privateKey: relayKey.secret, peerPublicKey: clientKey.publicKey, presharedKey: nil, persistentKeepalive: 0, mtu: 1280)!
        dns = NetStack(ipv4: Self.resolver, ipv6: nil, mtu: 1280)!
        web = NetStack(ipv4: Self.webAddress, ipv6: nil, mtu: 1280)!
        let port: NWEndpoint.Port = await withCheckedContinuation { [udp, queue] continuation in
            nonisolated(unsafe) var waiting: CheckedContinuation<NWEndpoint.Port, Never>? = continuation
            udp.stateUpdateHandler = { if case .ready = $0 { waiting?.resume(returning: udp.port!); waiting = nil } }
            udp.newConnectionHandler = { _ in }
            udp.start(queue: queue)
        }
        configuration = try WireGuardConfigParser.parse("""
        [Interface]
        PrivateKey = \(clientKey.secret.rawValue.base64EncodedString())
        Address = 10.64.0.2/32
        DNS = 10.64.0.1
        [Peer]
        PublicKey = \(relayKey.publicKey.rawValue.base64EncodedString())
        AllowedIPs = 0.0.0.0/0, ::/0
        Endpoint = 127.0.0.1:\(port.rawValue)
        """)
        queue.sync {
            dnsSocket = dns.openUDP(port: 53)!
            for _ in 0..<64 { listen() }
            udp.newConnectionHandler = { [weak self] connection in
                guard let self else { return }
                self.client?.cancel()
                self.client = connection
                connection.start(queue: self.queue)
                self.receive(connection)
            }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(2))
            timer.setEventHandler { [weak self] in self?.pump() }
            timer.resume()
            self.timer = timer
        }
    }

    deinit { timer?.cancel(); client?.cancel(); udp.cancel() }

    var namesAsked: [String] { queue.sync { _names } }
    var pathsAsked: [String] { queue.sync { _paths } }

    private static func makeKey() -> (secret: WireGuardKey, publicKey: WireGuardKey) {
        let secret = Curve25519.KeyAgreement.PrivateKey()
        return (WireGuardKey(rawValue: secret.rawRepresentation)!, WireGuardKey(rawValue: secret.publicKey.rawRepresentation)!)
    }

    private func listen() { if let id = web.listen(port: 80) { requests[id] = Data() } }

    private func receive(_ connection: NWConnection) {
        connection.receiveMessage { [weak self] data, _, _, error in
            guard let self else { return }
            if let data { self.perform(self.engine.incoming(data)) }
            if error == nil { self.receive(connection) }
        }
    }

    private func perform(_ actions: [EngineAction]) {
        for action in actions {
            switch action {
            case .sendToRelay(let datagram): client?.send(content: datagram, completion: .contentProcessed { _ in })
            case .deliverToTunnel(let packet):
                let length = Int(packet[packet.startIndex + 2]) << 8 | Int(packet[packet.startIndex + 3])
                let destination = [UInt8](packet.prefix(20))[16..<20]
                if Array(destination) == Self.resolver.bytes { dns.input(packet.prefix(length)) }
                if Array(destination) == Self.webAddress.bytes { web.input(packet.prefix(length)) }
            }
        }
    }

    private func pump() {
        let now = Int64((ContinuousClock.now - start) / .milliseconds(1))
        perform(engine.tick())
        for stack in [dns, web] { _ = stack.poll(atMilliseconds: now) }
        answerDNS()
        serveWeb()
        for stack in [dns, web] {
            _ = stack.poll(atMilliseconds: now)
            while let packet = stack.output() { perform(engine.outgoing(packet)) }
        }
    }

    private func answerDNS() {
        while let (query, from, port) = dns.receiveDatagram(on: dnsSocket) {
            var offset = query.startIndex + 12
            var labels: [String] = []
            while query[offset] != 0 {
                let length = Int(query[offset])
                labels.append(String(decoding: query[(offset + 1)...(offset + length)], as: UTF8.self))
                offset += length + 1
            }
            let name = labels.joined(separator: ".")
            let type = UInt16(query[offset + 1]) << 8 | UInt16(query[offset + 2])
            _names.append(name)
            let question = query[(query.startIndex + 12)...(offset + 4)]
            let record = type == 1 ? records[name] : nil
            let code: UInt8 = records[name] == nil ? 3 : 0
            var answer = Data(query.prefix(2)) + Data([0x81, 0x80 | code, 0, 1, 0, record == nil ? 0 : 1, 0, 0, 0, 0]) + question
            if let record { answer += Data([0xC0, 12, 0, 1, 0, 1, 0, 0, 0, 60, 0, 4] + record.bytes) }
            dns.send(answer, on: dnsSocket, to: from, port: port)
        }
    }

    private func serveWeb() {
        for id in Array(requests.keys) {
            while let data = web.receive(on: id) { requests[id]!.append(data) }
            let request = requests[id]!
            if outgoing[id] == nil, let end = request.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: request[..<end.lowerBound], as: UTF8.self)
                let path = head.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
                let expected = head.lowercased().components(separatedBy: "content-length: ").dropFirst().first.flatMap { Int($0.prefix { $0.isNumber }) } ?? 0
                let body = request[end.upperBound...]
                guard body.count >= expected else { continue }
                _paths.append(path)
                let page = path == "/echo" ? Data(body) : pages[path] ?? Data()
                outgoing[id] = Data("HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: \(page.count)\r\nConnection: close\r\n\r\n".utf8) + page
                if let target = redirects[path] {
                    outgoing[id] = Data("HTTP/1.1 307 Temporary Redirect\r\nLocation: \(target)\r\nAccess-Control-Allow-Origin: *\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
                }
                if cutOnce.remove(path) != nil {
                    outgoing[id]!.removeLast(page.count / 2)
                    cutting.insert(id)
                }
            }
            if let pending = outgoing[id] {
                let sent = web.send(pending, on: id)
                outgoing[id] = Data(pending.dropFirst(sent))
                if sent == pending.count {
                    if cutting.remove(id) != nil {
                        // Let it arrive first.
                        queue.asyncAfter(deadline: .now() + .milliseconds(200)) { [self] in web.release(id, reset: true) }
                    } else {
                        web.release(id, reset: false)
                    }
                    requests[id] = nil; outgoing[id] = nil
                    listen()
                }
            }
        }
    }
}
