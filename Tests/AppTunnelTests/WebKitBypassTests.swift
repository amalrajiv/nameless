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

    /// WebKit must fetch downloads through the proxy as well. The file exists only in `FakeInternet`.
    @Test func downloadsGoThroughTheTunnelAndStopWithIt() async throws {
        final class Receiver: NSObject, WKDownloadDelegate {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            var outcome: Bool?
            func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String) async -> URL? { file }
            func downloadDidFinish(_ download: WKDownload) { outcome = true }
            func download(_ download: WKDownload, didFailWithError error: any Error, resumeData: Data?) { outcome = false }
        }
        let internet = try await FakeInternet()
        let body = Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0 &* 17) })
        internet.pages["/file.bin"] = body
        let tunnel = InAppTunnel()
        let proxy = try await tunnel.openProxy()
        try await tunnel.start(internet.configuration)
        let view = webView(proxy.configuration())

        let good = Receiver()
        defer { try? FileManager.default.removeItem(at: good.file) }
        let first = await view.startDownload(using: URLRequest(url: URL(string: "http://site.example/file.bin")!))
        first.delegate = good
        for _ in 0..<500 where good.outcome == nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(good.outcome == true)
        #expect(try Data(contentsOf: good.file) == body)
        #expect(internet.pathsAsked.contains("/file.bin"))

        await tunnel.stop()
        for address in ["http://site.example/file.bin", "https://example.com/"] {
            let blocked = Receiver()
            let second = await view.startDownload(using: URLRequest(url: URL(string: address)!))
            second.delegate = blocked
            for _ in 0..<500 where blocked.outcome == nil { try await Task.sleep(for: .milliseconds(20)) }
            #expect(blocked.outcome == false, "no tunnel, no download")
            #expect(!FileManager.default.fileExists(atPath: blocked.file.path))
        }
    }

    /// The user may take minutes to answer. By then the site has often hung up, which WebKit reports
    /// either before the answer or just after it (found 14 Dec 2026: the file was silently not saved).
    @Test(arguments: [(wait: 1200, changes: false), (wait: 0, changes: false), (wait: 1200, changes: true)])
    func aLateYesStillSavesTheFile(wait: Int, changes: Bool) async throws {
        let internet = try await FakeInternet()
        let body = Data("%PDF-1.7 ".utf8) + Data((0..<600_000).map { UInt8(truncatingIfNeeded: $0 &* 17) })
        internet.pages["/file.pdf"] = body
        internet.cutOnce = ["/file.pdf"]
        let tunnel = InAppTunnel()
        let proxy = try await tunnel.openProxy()
        try await tunnel.start(internet.configuration)
        let view = webView(proxy.configuration())
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("nameless-late-yes-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let target = folder.appendingPathComponent("file.pdf")
        let center = DownloadCenter(stagingRoot: folder.appendingPathComponent("staging"))
        var questions = 0
        let first = await view.startDownload(using: URLRequest(url: URL(string: "http://site.example/file.pdf")!))
        let item = center.add(first, capsuleID: UUID(), vet: { $0?.host() == "site.example" }, respond: { _ in .performDefaultHandling }, ask: { _, _, _ in
            questions += 1
            try? await Task.sleep(for: .milliseconds(wait))
            #expect((try? FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("staging").path))?.isEmpty != false,
                    "nothing is written while the question is up")
            return target
        }, fetch: { request in
            var request = request
            if changes { request.url = URL(string: "http://site.example/other")! } // another type and name
            return await view.startDownload(using: request)
        })
        if changes { internet.pages["/other"] = Data("something else".utf8) }
        for _ in 0..<500 where !item.state.isTerminal { try await Task.sleep(for: .milliseconds(20)) }
        #expect(questions == 1, "asked once, however often it is fetched")
        if changes {
            #expect(item.state == .cancelled && item.problem != nil && center.attention == 1, "said out loud")
            #expect(!FileManager.default.fileExists(atPath: target.path))
        } else {
            #expect(item.state == .exported && item.problem == nil)
            #expect(try Data(contentsOf: target) == body)
            #expect(internet.pathsAsked == ["/file.pdf", "/file.pdf"])
        }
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
