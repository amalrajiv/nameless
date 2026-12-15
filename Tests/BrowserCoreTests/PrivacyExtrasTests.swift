import AppKit
import ContentShield
import GuardianTestSupport
import NetworkGuardian
import SessionIsolation
import Testing
import WebKit
@testable import BrowserCore

/// Link clean-up, Global Privacy Control and JavaScript per site (CS-06, CS-07), offline. Never shown.
@Suite("Privacy extras in a real page", .serialized)
@MainActor
struct PrivacyExtrasTests {
    /// Remembers what each request looked like when it reached the "server".
    @MainActor final class Pages: NSObject, WKURLSchemeHandler {
        var requests: [URLRequest] = []
        func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
            requests.append(task.request)
            let url = task.request.url!
            let html = url.path == "/script.html"
                ? #"<title>Ready</title><script>document.title = 'ran'</script><a id=go href="javascript:document.title='link ran'">go</a>"#
                : "<title>Ready</title><a id=out href='\(StringSchemeHandler.scheme)://shop/page.html?id=7&utm_source=news&fbclid=abc#top'>out</a>"
            let data = Data(html.utf8)
            task.didReceive(URLResponse(url: url, mimeType: "text/html", expectedContentLength: data.count, textEncodingName: "utf-8"))
            task.didReceive(data)
            task.didFinish()
        }
        func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}
    }

    private let pages = Pages()
    private let tab: BrowserTabController
    private let scriptless = SiteExceptions()
    private let guardian = NetworkGuardian.withFake(FakeTunnel())
    private let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.borderless], backing: .buffered, defer: false)

    init() async throws {
        _ = NSApplication.shared
        let registry = CapsuleRegistry(latch: guardian.latch)
        registry.apply(await guardian.refresh())
        tab = try BrowserTabController(
            capsule: registry.makeCapsule(), latch: guardian.latch, ruleLists: [],
            scope: .offlineHarness(scheme: StringSchemeHandler.scheme), schemeHandlers: [StringSchemeHandler.scheme: pages],
            scriptlessSites: scriptless
        )
        window.isReleasedWhenClosed = false
        window.contentView = tab.webView
    }

    private func wait(_ done: () -> Bool) async throws {
        for _ in 0..<200 where !done() { try await Task.sleep(for: .milliseconds(20)) }
    }

    private func open(_ path: String) async throws {
        tab.load(URL(string: "\(StringSchemeHandler.scheme)://site/\(path)")!)
        try await wait { tab.committedURL?.path == "/" + path && !tab.isLoading }
    }

    @Test func pagesHearThePrivacySignal() async throws {
        try await open("index.html")
        #expect(try await tab.webView.evaluateJavaScript("navigator.globalPrivacyControl") as? Bool == true)
        #expect(pages.requests.last?.value(forHTTPHeaderField: "DNT") == nil, "no Do Not Track")
    }

    @Test func aDecoratedLinkArrivesClean() async throws {
        try await open("index.html")
        _ = try await tab.webView.evaluateJavaScript("document.getElementById('out').click(); 1")
        try await wait { tab.committedURL?.host() == "shop" && !tab.isLoading }
        #expect(pages.requests.last?.url?.absoluteString == "\(StringSchemeHandler.scheme)://shop/page.html?id=7#top"
                || pages.requests.last?.url?.absoluteString == "\(StringSchemeHandler.scheme)://shop/page.html?id=7")
        #expect(tab.committedURL?.query() == "id=7")
    }

    @Test func javaScriptCanBeTurnedOffForASite() async throws {
        try await open("script.html")
        #expect(tab.title == "ran")
        #expect(tab.runsScripts)
        tab.setScripts(false)
        try await wait { tab.title == "Ready" && !tab.isLoading }
        #expect(tab.title == "Ready", "the page's script did not run")
        #expect(!tab.runsScripts)
        _ = try? await tab.webView.evaluateJavaScript("document.getElementById('go').click(); 1", in: nil, contentWorld: .defaultClient)
        try await Task.sleep(for: .milliseconds(300))
        #expect(tab.title == "Ready", "nor a javascript: link")
        scriptless.clear()
        tab.reload()
        try await wait { tab.title == "ran" }
        #expect(tab.title == "ran")
    }
}
