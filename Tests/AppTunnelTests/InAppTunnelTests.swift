import Foundation
import Network
import NetworkGuardian
import Testing
import WebKit
import WireGuardConfig
@testable import AppTunnel

/// End to end on this Mac: proxy, DNS, TCP/IP, WireGuard and a UDP socket, against `FakeInternet`.
@Suite("In-app tunnel, end to end", .serialized)
struct InAppTunnelTests {
    private func running() async throws -> (InAppTunnel, PrivateProxy, FakeInternet) {
        let internet = try await FakeInternet()
        let tunnel = InAppTunnel()
        let proxy = try await tunnel.openProxy()
        try await tunnel.start(internet.configuration)
        for _ in 0..<100 where await tunnel.status().handshakeAge == nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(await tunnel.status().handshakeAge != nil, "the handshake must complete")
        return (tunnel, proxy, internet)
    }

    private func session(_ proxy: ProxyConfiguration, timeout: Double = 15) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.proxyConfigurations = [proxy]
        configuration.timeoutIntervalForRequest = timeout
        return URLSession(configuration: configuration)
    }

    @Test func aRequestGoesThroughTheTunnelAndItsNameIsResolvedThere() async throws {
        let (tunnel, proxy, internet) = try await running()
        let (data, _) = try await session(proxy.configuration()).data(from: URL(string: "http://site.example/")!)
        #expect(String(decoding: data, as: UTF8.self).contains("through the tunnel"))
        #expect(internet.namesAsked.contains("site.example"))
        #expect(await tunnel.status().cleartextHTTPConnections > 0, "the counter sees it")
        await tunnel.stop()
    }

    @Test func largeTransfersArriveWhole() async throws {
        let (tunnel, proxy, internet) = try await running()
        let big = Data((0..<8_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31 ^ $0 >> 8) })
        internet.pages["/big"] = big
        let client = session(proxy.configuration())
        let started = ContinuousClock.now
        let (down, _) = try await client.data(from: URL(string: "http://site.example/big")!)
        print("in-app tunnel: 8 MB down in \(ContinuousClock.now - started)")
        #expect(down == big)
        var upload = URLRequest(url: URL(string: "http://site.example/echo")!)
        upload.httpMethod = "POST"
        let (up, _) = try await client.upload(for: upload, from: big.prefix(2_000_000))
        #expect(up == big.prefix(2_000_000))
        await tunnel.stop()
    }

    @Test func manyRequestsAtOnceAllFinishAndNothingPilesUp() async throws {
        let (tunnel, proxy, internet) = try await running()
        for i in 0..<60 { internet.pages["/\(i)"] = Data("page \(i)".utf8) }
        let client = session(proxy.configuration())
        try await withThrowingTaskGroup(of: Bool.self) { group in
            for i in 0..<60 {
                group.addTask {
                    let (data, _) = try await client.data(from: URL(string: "http://site.example/\(i)")!)
                    return data == Data("page \(i)".utf8)
                }
            }
            for try await ok in group { #expect(ok) }
        }
        client.invalidateAndCancel()
        for _ in 0..<100 where await tunnel.status().openConnections > 0 { try await Task.sleep(for: .milliseconds(50)) }
        #expect(await tunnel.status().openConnections == 0)
        await tunnel.stop()
    }

    /// Fail closed: without a tunnel the proxy answers nothing, for a running web view or a new one.
    @Test func withoutATunnelNothingGetsOut() async throws {
        let (tunnel, proxy, internet) = try await running()
        await tunnel.stop()
        await #expect(throws: (any Error).self) {
            _ = try await session(proxy.configuration(), timeout: 5).data(from: URL(string: "http://site.example/")!)
        }
        // A real, public site: an answer would mean a direct connection.
        await #expect(throws: (any Error).self) {
            _ = try await session(proxy.configuration(), timeout: 5).data(from: URL(string: "https://example.com/")!)
        }
        #expect(internet.pathsAsked.isEmpty)
        #expect(await !tunnel.status().isRunning)
    }

    /// The gate's check that "no fallback" holds: a refused login must fail, not go direct.
    @Test func aRefusedProxyDoesNotFallBackToADirectConnection() async throws {
        let (tunnel, proxy, _) = try await running()
        await #expect(throws: (any Error).self) {
            _ = try await session(proxy.refusedConfiguration(), timeout: 5).data(from: URL(string: "https://example.com/")!)
        }
        await tunnel.stop()
    }

    /// Not this Mac's own addresses: macOS never sends those to a proxy. `ThisMacTests` covers them.
    /// (127.0.0.1 used to be in this list and passed only because nothing was listening.)
    @Test(arguments: ["http://192.168.1.1/", "http://10.64.0.1/", "http://router/", "http://printer.local/", "http://rebound.example/"])
    func localDestinationsAreRefused(url: String) async throws {
        let (tunnel, proxy, internet) = try await running()
        internet.records["rebound.example"] = IPAddress("192.168.1.1")! // DNS rebinding
        let started = ContinuousClock.now
        await #expect(throws: (any Error).self) {
            _ = try await session(proxy.configuration(), timeout: 6).data(from: URL(string: url)!)
        }
        #expect(ContinuousClock.now - started < .seconds(5), "refused at once, not timed out")
        #expect(!internet.namesAsked.contains { $0 == "router" || $0 == "printer.local" }, "local names stay off the resolver")
        await tunnel.stop()
    }

    @Test func aRestartedTunnelServesTheSameProxy() async throws {
        let (tunnel, proxy, internet) = try await running()
        await tunnel.stop()
        try await tunnel.start(internet.configuration)
        let again = try await tunnel.openProxy()
        #expect(again.port == proxy.port && again.credentials == proxy.credentials)
        let (data, _) = try await session(proxy.configuration()).data(from: URL(string: "http://site.example/")!)
        #expect(!data.isEmpty)
        await tunnel.stop()
    }

    @Test func theProxyListensOnlyOnThisMac() async throws {
        let tunnel = InAppTunnel()
        let proxy = try await tunnel.openProxy()
        for interface in hostAddresses() {
            #expect(await !canConnect(to: interface, port: proxy.port), "reachable at \(interface)")
        }
        #expect(await canConnect(to: "127.0.0.1", port: proxy.port))
    }

    @Test func confinementIsJudgedOnWhatIsReadBack() async throws {
        let proxy = try await InAppTunnel().openProxy()
        #expect(PrivateProxy.isConfined([proxy.configuration()]))
        #expect(!PrivateProxy.isConfined([]))
        var leaky = proxy.configuration()
        leaky.allowFailover = true
        #expect(!PrivateProxy.isConfined([leaky]))
        var partial = proxy.configuration()
        partial.matchDomains = ["example.com"]
        #expect(!PrivateProxy.isConfined([partial]))
        #expect(!PrivateProxy.isConfined([proxy.configuration(), proxy.configuration()]))
        let store = await WKWebsiteDataStore.nonPersistent()
        await MainActor.run { store.proxyConfigurations = [proxy.configuration()] }
        #expect(await PrivateProxy.isConfined(store.proxyConfigurations), "WebKit's store must read back the same")
    }

    @Test func theBypassProbeNeedsAWorkingControl() {
        #expect(ProxyBypassProbe.decide(refused: .unknown, control: .mullvadExit) == .blockedAsExpected)
        #expect(ProxyBypassProbe.decide(refused: .unknown, control: .unknown) == .unknown, "silence alone proves nothing")
        #expect(ProxyBypassProbe.decide(refused: .unknown, control: .notMullvadExit) == .unknown)
        for control in [ExitVerification.mullvadExit, .notMullvadExit, .unknown] {
            #expect(ProxyBypassProbe.decide(refused: .notMullvadExit, control: control) == .reachedNetwork)
            #expect(ProxyBypassProbe.decide(refused: .mullvadExit, control: control) == .reachedNetwork)
        }
    }

    @Test func theGateSeesTheTunnelStartAndStop() async throws {
        let (tunnel, _, _) = try await running()
        let source = AppTunnelStatusSource(tunnel: tunnel)
        #expect(await source.connectionStatus() == .connected)
        #expect(await source.configurationReadBack() == .matches)
        #expect(await source.handshakeAge() != nil)
        await tunnel.stop()
        #expect(await source.connectionStatus() == .disconnected)
        #expect(await source.handshakeAge() == nil)
    }

    private func hostAddresses() -> [String] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return [] }
        defer { freeifaddrs(list) }
        return sequence(first: list, next: { $0?.pointee.ifa_next }).compactMap { entry -> String? in
            guard let address = entry?.pointee.ifa_addr, address.pointee.sa_family == AF_INET else { return nil }
            var name = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            getnameinfo(address, socklen_t(address.pointee.sa_len), &name, socklen_t(name.count), nil, 0, NI_NUMERICHOST)
            let text = String(cString: name)
            return text.hasPrefix("127.") ? nil : text
        }
    }

    private func canConnect(to host: String, port: NWEndpoint.Port) async -> Bool {
        let connection = NWConnection(host: .init(host), port: port, using: .tcp)
        defer { connection.cancel() }
        connection.start(queue: .global())
        for _ in 0..<20 {
            if connection.state == .ready { return true }
            if case .failed = connection.state { return false }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }
}
