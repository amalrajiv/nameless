import ContentShield
import Foundation
import Network
import Testing
import WebKit
@testable import AppTunnel
@testable import BrowserCore

/// CS-03. macOS's networking does not send requests for this Mac's own addresses to a proxy, whatever
/// the proxy configuration says (measured 15 Dec 2026). So the tunnel does not stand between a page and
/// the services on this Mac: the content rules and the navigation policy have to.
@Suite("Pages cannot reach this Mac (CS-03)", .serialized)
@MainActor
struct ThisMacTests {
    /// Something listening on this Mac. Notes the first line of everything that arrives.
    final class Service: @unchecked Sendable {
        private let queue = DispatchQueue(label: "service")
        private let listener: NWListener
        private var _seen: [String] = []
        var seen: [String] { queue.sync { _seen } }
        var port: UInt16 { listener.port!.rawValue }

        init(_ host: NWEndpoint.Host, port: NWEndpoint.Port = .any) async throws {
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: host, port: port)
            parameters.allowLocalEndpointReuse = true
            listener = try NWListener(using: parameters)
            listener.newConnectionHandler = { [weak self] connection in
                guard let self else { return }
                connection.start(queue: self.queue)
                connection.receive(minimumIncompleteLength: 1, maximumLength: 2000) { [weak self] data, _, _, _ in
                    let line = String(decoding: data ?? Data(), as: UTF8.self).split(separator: "\r\n").first.map(String.init) ?? "(no text)"
                    self?._seen.append(line)
                    connection.send(content: Data("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nAccess-Control-Allow-Origin: *\r\nConnection: close\r\n\r\nhi".utf8), isComplete: true, completion: .contentProcessed { _ in })
                }
            }
            await withCheckedContinuation { (ready: CheckedContinuation<Void, Never>) in
                nonisolated(unsafe) var waiting: CheckedContinuation<Void, Never>? = ready
                listener.stateUpdateHandler = { if case .ready = $0 { waiting?.resume(); waiting = nil } }
                listener.start(queue: queue)
            }
        }

        deinit { listener.cancel() }
    }

    /// A page that tries everything, directly and through a redirect by a public site.
    private func attack(_ port: UInt16, _ view: WKWebView, _ internet: FakeInternet) async throws {
        let hosts = ["127.0.0.1", "localhost", "localhost.", "2130706433", "0x7f.1", "0177.0.0.1", "127.1", "127.9.9.9", "0.0.0.0", "user@127.0.0.1",
                     "[::1]", "[::]", "[0:0:0:0:0:0:0:1]", "[::ffff:127.0.0.1]", "[::127.0.0.1]"]
        var html = "<title>attack</title>"
        for (index, host) in hosts.enumerated() {
            let direct = "http://\(host):\(port)/direct-\(index)"
            internet.redirects["/to-\(index)"] = "http://\(host):\(port)/redirected-\(index)"
            for address in [direct, "http://site.example/to-\(index)"] {
                html += "<img src='\(address)-img'><script src='\(address)-script'></script><iframe src='\(address)-frame'></iframe><link rel=stylesheet href='\(address)-css'>"
                html += "<script>fetch('\(address)-fetch').catch(() => {}); fetch('\(address)-post', {method: 'POST', mode: 'no-cors', body: 'x'}).catch(() => {}); navigator.sendBeacon('\(address)-beacon', 'x');"
                html += "try { new EventSource('\(address)-events') } catch (e) {} try { new WebSocket('\(address)-socket'.replace('http', 'ws')) } catch (e) {}</script>"
            }
            for kind in ["img", "script", "frame", "css", "fetch", "post", "beacon", "events"] {
                internet.redirects["/to-\(index)-\(kind)"] = "http://\(host):\(port)/redirected-\(index)-\(kind)"
            }
        }
        internet.pages["/"] = Data(html.utf8)
        view.load(URLRequest(url: URL(string: "http://site.example/")!))
        for _ in 0..<200 where view.title != "attack" { try await Task.sleep(for: .milliseconds(20)) }
        #expect(view.title == "attack")
        for _ in 0..<150 where view.isLoading { try await Task.sleep(for: .milliseconds(20)) }
        try await Task.sleep(for: .seconds(1))
    }

    private func run(_ lists: [BuiltInRules.RuleList]) async throws -> (seen: [String], asked: [String]) {
        let v4 = try await Service("127.0.0.1")
        let v6 = try await Service("::1", port: NWEndpoint.Port(rawValue: v4.port)!)
        let internet = try await FakeInternet()
        let tunnel = InAppTunnel()
        let proxy = try await tunnel.openProxy()
        try await tunnel.start(internet.configuration)
        let shield = ContentShield(lists: lists)
        await shield.load()
        let store = WKWebsiteDataStore.nonPersistent()
        store.proxyConfigurations = [proxy.configuration()]
        let configuration = WebViewFactory.makeConfiguration(store: store, ruleLists: try #require(shield.ruleLists))
        configuration.defaultWebpagePreferences.preferredHTTPSNavigationPolicy = .keepAsRequested // FakeInternet has no TLS
        let view = WebViewFactory.makeWebView(configuration: configuration)
        try await attack(v4.port, view, internet)
        await tunnel.stop()
        return (v4.seen + v6.seen, internet.pathsAsked)
    }

    @Test func theRulesKeepEveryRequestAway() async throws {
        let result = try await run([BuiltInRules.localNetwork])
        #expect(result.seen.isEmpty, "reached this Mac: \(result.seen.sorted())")
        #expect(result.asked.filter { $0.hasPrefix("/to-") }.count > 50, "the redirects must have been tried")
    }

    /// The control: without the rules the same page does get through. If this ever fails, the test
    /// above has stopped proving anything.
    @Test func withoutTheRulesTheyArrive() async throws {
        let result = try await run([])
        #expect(result.seen.contains { $0.contains("/direct-") })
        #expect(result.seen.contains { $0.contains("/redirected-") })
        print("CONTROL", result.seen.count, "requests arrived;", Set(result.seen.compactMap { $0.split(separator: "-").last?.split(separator: " ").first.map(String.init) }).sorted())
    }
}
