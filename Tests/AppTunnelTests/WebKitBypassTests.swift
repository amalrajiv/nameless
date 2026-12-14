import Foundation
import Network
import Testing
import WebKit
@testable import AppTunnel
@testable import BrowserCore

/// Can a page make WebKit go around the private proxy? Uses the production WebKit configuration.
///
/// Connections: every host below exists only inside `FakeInternet`, so an answer proves the tunnel
/// was used. DNS lookups leave no answer to look at, so `scripts/webkit-dns-check.sh` runs this with
/// `NAMELESS_DNS_CHECK` set and reads macOS's resolver log for lookups made by WebKit.
@Suite("WebKit stays inside the in-app tunnel", .serialized)
@MainActor
struct WebKitBypassTests {
    private func webView(_ proxy: ProxyConfiguration?) -> WKWebView {
        let store = WKWebsiteDataStore.nonPersistent()
        if let proxy { store.proxyConfigurations = [proxy] }
        let webView = WebViewFactory.makeWebView(configuration: WebViewFactory.makeConfiguration(store: store, ruleLists: []))
        webView.frame = CGRect(x: 0, y: 0, width: 800, height: 600)
        return webView
    }

    @Test func aPageLoadsItsPartsThroughTheTunnel() async throws {
        let internet = try await FakeInternet()
        internet.pages["/data"] = Data("inside".utf8)
        let tunnel = InAppTunnel()
        let proxy = try await tunnel.openProxy()
        try await tunnel.start(internet.configuration)
        let view = webView(proxy.configuration())
        view.loadHTMLString("<script src='http://site.example/data'></script><img src='http://site.example/pixel'>", baseURL: nil)
        for _ in 0..<100 where internet.pathsAsked.count < 2 { try await Task.sleep(for: .milliseconds(50)) }
        #expect(Set(internet.pathsAsked) == ["/data", "/pixel"])
        #expect(Set(internet.namesAsked) == ["site.example"], "names are resolved inside the tunnel")
        await tunnel.stop()
    }

    /// Loads a page full of hints to look names up early. `proxy` or `direct` (the control).
    @Test(.enabled(if: ProcessInfo.processInfo.environment["NAMELESS_DNS_CHECK"] != nil))
    func pageWithNameHints() async throws {
        let internet = try await FakeInternet()
        let tunnel = InAppTunnel()
        let proxy = try await tunnel.openProxy()
        try await tunnel.start(internet.configuration)
        let confined = ProcessInfo.processInfo.environment["NAMELESS_DNS_CHECK"] == "proxy"
        let view = webView(confined ? proxy.configuration() : nil)
        let run = UUID().uuidString.prefix(8).lowercased()
        view.loadHTMLString("""
        <meta http-equiv="x-dns-prefetch-control" content="on">
        <link rel="dns-prefetch" href="https://prefetch-\(run).example.com/">
        <link rel="preconnect" href="https://preconnect-\(run).example.com/">
        <link rel="prefetch" href="https://fetch-\(run).example.com/x">
        <a href="https://anchor-\(run).example.com/">link</a>
        <img src="https://image-\(run).example.com/x.png">
        <script>
          const late = document.createElement('link'); late.rel = 'dns-prefetch';
          late.href = 'https://late-\(run).example.com/'; document.head.appendChild(late);
          fetch('https://script-\(run).example.com/').catch(() => {});
          try { new WebSocket('wss://socket-\(run).example.com/'); } catch (e) {}
        </script>
        """, baseURL: URL(string: "https://example.com/")!)
        try await Task.sleep(for: .seconds(8))
        print("inside the tunnel:", Set(internet.namesAsked.map { $0.split(separator: "-").first.map(String.init) ?? $0 }).sorted())
        await tunnel.stop()
    }
}
