public import Foundation
public import NetworkGuardian
public import Network

/// NET-02 (f): can anything reach the internet **outside** the tunnel?
///
/// Makes an HTTPS request to Mullvad's exit check with `requiredInterface` set to each physical
/// interface (Wi-Fi, Ethernet), then judges **where it came out**, not whether it connected:
/// - the answer says the exit is Mullvad: macOS pulled the bound socket into the tunnel (pass);
/// - the kernel refuses to route the bound connection (`ENETUNREACH`, `EHOSTUNREACH`,
///   `ENETDOWN`): nothing can leave over that interface (pass, the strongest one available);
/// - any other exit: traffic left outside the tunnel (leak);
/// - no answer, a timeout or an unreadable answer: **unknown**, which keeps the gate closed.
///
/// Why not "the bound connection must fail" (spec NET-02 wording): on macOS 27.2.1 with
/// `includeAllNetworks`, a socket bound to the physical interface is routed into the tunnel and
/// succeeds through Mullvad (found 13 Dec 2026, docs/experiments/NET-01.md). Treating "connected"
/// as a leak reported a false positive and kept the gate closed on a correctly enforced tunnel.
///
/// Silence proves nothing on its own (hardening plan P0-5): a captive portal, a dead link, a
/// firewall drop and a bug in this probe all look the same. So every round runs a **control**
/// first, an unbound request that must come out at a Mullvad exit. Only if that control passed may
/// a bound probe's silence be judged, and even then a timeout is `unknown`, never a pass. An
/// answer from a non-Mullvad exit is a leak whatever the control says. Every physical interface
/// must be conclusive; one inconclusive interface makes the whole round `unknown` (D-022).
///
/// Not covered here: UDP 443 (QUIC) and UDP 53 (DNS). A UDP datagram carries no exit identity, so
/// this probe cannot tell a datagram the tunnel captured from one that leaked, and calling an
/// answer "captured" would pass a leaked DNS query. Those two need flow-level observation (the
/// per-tab proxy or a monitor-mode content filter, hardening plan P0-2), not this probe.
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
        // The control goes first and is bound to no interface, so it takes the same path as the
        // app's own traffic. Without a Mullvad answer here, silence on a bound socket may mean the
        // network is down rather than blocked, and the round has proved nothing either way.
        let control = await exit(via: nil)
        var results: [Exit] = []
        for interface in interfaces {
            results.append(await exit(via: interface))
        }
        return Self.decide(control: control, probes: results)
    }

    /// The round's verdict. Pure, so the whole outcome table is testable without a network.
    ///
    /// A bound probe that answered from a non-Mullvad exit is a leak whatever the control did: the
    /// answer itself is the evidence. Otherwise `unknown` is the default in both directions: no
    /// control, no interfaces, and silence or an unreadable answer on any interface.
    static func decide(control: Exit, probes: [Exit]) -> NegativeProbeResult {
        if probes.contains(.notMullvad) { return .reachedNetwork }
        guard control == .mullvad, !probes.isEmpty else { return .unknown }
        let inconclusive = probes.contains { $0 == .noAnswer || $0 == .unreadable }
        return inconclusive ? .unknown : .blockedAsExpected
    }

    enum Exit: Equatable { case mullvad, notMullvad, blocked, noAnswer, unreadable }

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

    /// One HTTP/1.0 request over TLS (system trust evaluation), bound to `interface` when one is
    /// given. `nil` is the unbound control.
    private func exit(via interface: NWInterface?) async -> Exit {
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
                case .failed(let error):
                    finish(Self.classify(failure: error))
                case .cancelled:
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

    /// A routing refusal is the strongest pass available: the kernel would not put this packet on
    /// the physical link, so there is nothing for it to leak through. Every other failure is
    /// `unknown`. A refused or timed-out connection means something answered or nothing did, and
    /// neither says where the packet went.
    static func classify(failure error: NWError) -> Exit {
        guard case .posix(let code) = error else { return .noAnswer }
        switch code {
        case .ENETUNREACH, .EHOSTUNREACH, .ENETDOWN:
            return .blocked
        default:
            return .noAnswer
        }
    }

    /// Reads `mullvad_exit_ip` from an HTTP response. Pure, for tests. An empty or truncated
    /// response is `noAnswer`, which the round verdict treats as unknown.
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

    /// - Parameter proxy: Nameless-only mode sends the check through its private proxy.
    public init(timeout: TimeInterval = 6, proxy: ProxyConfiguration? = nil) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.waitsForConnectivity = false
        if let proxy { configuration.proxyConfigurations = [proxy] }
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
