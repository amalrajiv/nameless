public import Foundation
public import NetworkGuardian
import Network

/// NET-02 (f): can anything reach the internet **outside** the tunnel?
///
/// Makes an HTTPS request to Mullvad's exit check with `requiredInterface` set to each physical
/// interface (Wi-Fi, Ethernet), then judges **where it came out**, not whether it connected:
/// - no connection or no answer: nothing left directly (pass);
/// - the answer says the exit is Mullvad: macOS pulled the bound socket into the tunnel (pass);
/// - any other exit: traffic left outside the tunnel (leak).
///
/// Why not "the bound connection must fail" (spec NET-02 wording): on macOS 27.2.1 with
/// `includeAllNetworks`, a socket bound to the physical interface is routed into the tunnel and
/// succeeds through Mullvad (found 13 Dec 2026, docs/experiments/NET-01.md). Treating "connected"
/// as a leak reported a false positive and kept the gate closed on a correctly enforced tunnel.
public struct PhysicalInterfaceExitProbe: PhysicalInterfaceProbe {
    static let host = "ipv4.am.i.mullvad.net"
    public let timeout: Duration

    public init(timeout: Duration = .seconds(5)) {
        self.timeout = timeout
    }

    public func probe() async -> NegativeProbeResult {
        let interfaces = await Self.physicalInterfaces()
        // No physical interface: nothing to test, and the tunnel could not work either.
        guard !interfaces.isEmpty else { return .unknown }
        var sawUnreadableAnswer = false
        for interface in interfaces {
            switch await exit(via: interface) {
            case .notMullvad: return .reachedNetwork
            case .unreadable: sawUnreadableAnswer = true
            case .mullvad, .noAnswer: continue
            }
        }
        return sawUnreadableAnswer ? .unknown : .blockedAsExpected
    }

    enum Exit: Equatable { case mullvad, notMullvad, noAnswer, unreadable }

    /// Wi-Fi and wired interfaces currently present (utun and loopback are excluded).
    static func physicalInterfaces() async -> [NWInterface] {
        await withCheckedContinuation { continuation in
            let monitor = NWPathMonitor()
            let once = OnceFlag()
            monitor.pathUpdateHandler = { path in
                guard once.claim() else { return }
                monitor.cancel()
                continuation.resume(returning: path.availableInterfaces.filter { $0.type == .wifi || $0.type == .wiredEthernet })
            }
            monitor.start(queue: DispatchQueue(label: "app.nameless.probe.path"))
        }
    }

    /// One HTTP/1.0 request over TLS (system trust evaluation), bound to `interface`.
    private func exit(via interface: NWInterface) async -> Exit {
        await withCheckedContinuation { continuation in
            let parameters = NWParameters(tls: NWProtocolTLS.Options(), tcp: NWProtocolTCP.Options())
            parameters.requiredInterface = interface
            parameters.preferNoProxies = true
            let connection = NWConnection(host: NWEndpoint.Host(Self.host), port: 443, using: parameters)
            let once = OnceFlag()
            let finish: @Sendable (Exit) -> Void = { result in
                guard once.claim() else { return }
                connection.cancel()
                continuation.resume(returning: result)
            }
            let request = Data("GET /json HTTP/1.0\r\nHost: \(Self.host)\r\nUser-Agent: nameless-probe\r\nConnection: close\r\n\r\n".utf8)
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    connection.send(content: request, completion: .contentProcessed { _ in })
                    Self.readAll(connection, into: Data()) { data in finish(Self.classify(response: data)) }
                case .failed, .cancelled:
                    finish(.noAnswer)
                default:
                    break // .waiting: unusable path; the timeout decides.
                }
            }
            connection.start(queue: DispatchQueue(label: "app.nameless.probe.exit"))
            let timeout = self.timeout
            Task {
                try? await Task.sleep(for: timeout)
                finish(.noAnswer)
            }
        }
    }

    private static func readAll(_ connection: NWConnection, into buffer: Data, done: @escaping @Sendable (Data) -> Void) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, isComplete, error in
            var buffer = buffer
            if let data { buffer.append(data) }
            if isComplete || error != nil || buffer.count > 64_000 {
                done(buffer)
            } else {
                readAll(connection, into: buffer, done: done)
            }
        }
    }

    /// Reads `mullvad_exit_ip` from an HTTP response. Pure, for tests.
    static func classify(response: Data) -> Exit {
        guard let text = String(data: response, encoding: .utf8), !text.isEmpty else { return .noAnswer }
        guard text.hasPrefix("HTTP/1."), text.contains(" 200 "),
              let split = text.range(of: "\r\n\r\n"),
              let body = text[split.upperBound...].data(using: .utf8),
              let answer = try? JSONDecoder().decode(MullvadExitVerifier.Answer.self, from: body) else { return .unreadable }
        return answer.mullvadExitIP ? .mullvad : .notMullvad
    }
}

/// NET-02 (d) and (e): does traffic exit through Mullvad, over IPv4 and over IPv6?
///
/// Uses Mullvad's public check (`am.i.mullvad.net`) over TLS with an ephemeral session: no cookies,
/// no cache, no credentials. Called by the Guardian only while the VPN reports connected, so these
/// requests always go through the tunnel (APP-03).
/// Not yet done: certificate pinning for the check endpoint (spec NET-02 "appropriately pinned").
public struct MullvadExitVerifier: ExitVerifier {
    public static let ipv4URL = URL(string: "https://ipv4.am.i.mullvad.net/json")!
    public static let ipv6URL = URL(string: "https://ipv6.am.i.mullvad.net/json")!

    private let session: URLSession

    public init(timeout: TimeInterval = 6) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.waitsForConnectivity = false
        session = URLSession(configuration: configuration)
    }

    struct Answer: Decodable {
        let mullvadExitIP: Bool
        enum CodingKeys: String, CodingKey { case mullvadExitIP = "mullvad_exit_ip" }
    }

    public func verifyExit() async -> ExitVerification {
        switch await fetch(Self.ipv4URL) {
        case .some(true): return .mullvadExit
        case .some(false): return .notMullvadExit
        case nil: return .unknown
        }
    }

    /// Reachable and Mullvad: routed. Reachable but not Mullvad: native IPv6 escaped the tunnel.
    /// Unreachable: no IPv6 egress at all, which is acceptable (nothing leaves).
    public func verifyIPv6() async -> IPv6Verification {
        switch await fetch(Self.ipv6URL) {
        case .some(true): return .routedThroughMullvad
        case .some(false): return .nativeEgress
        case nil: return .noEgress
        }
    }

    private func fetch(_ url: URL) async -> Bool? {
        var request = URLRequest(url: url)
        request.httpShouldHandleCookies = false
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let answer = try? JSONDecoder().decode(Answer.self, from: data) else { return nil }
        return answer.mullvadExitIP
    }
}
