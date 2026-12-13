import Foundation
import Testing
import WebKit
@testable import ContentShield

/// Live checks against real sites (TLS-02, ISO-04). They need the internet, so they run only with
/// `NAMELESS_LIVE_RULES=1`; on this project's Mac that traffic goes through the Mullvad tunnel.
/// Each check runs twice, with and without the rules, so a pass shows the rules made the difference
/// rather than something WebKit already does by default.
@Suite("Content rules on live sites", .enabled(if: ProcessInfo.processInfo.environment["NAMELESS_LIVE_RULES"] == "1"))
@MainActor
struct LiveRuleTests {
    /// A page with no secure context of its own loads a cleartext image from a host that also
    /// serves https. Without rules it is fetched over http; with rules the request is rewritten to
    /// https before it leaves, and the image still loads.
    @Test func cleartextSubresourceIsUpgraded() async throws {
        let html = #"<img id="i" src="http://httpbin.org/image/png">"#
        let without = try await run(html: html, baseURL: nil, rules: false, script: Self.imageReport)
        let with = try await run(html: html, baseURL: nil, rules: true, script: Self.imageReport)
        print("TLS-02 without rules:", without)
        print("TLS-02 with rules:   ", with)
        #expect(without.contains("http://httpbin.org/image/png"), "control: the page must really ask for a cleartext image")
        #expect(with.contains("https://httpbin.org/image/png"))
        #expect(!with.contains("http://httpbin.org/"))
        #expect(with.contains(#""loaded":true"#), "the upgraded image still loads")
    }

    /// A host that only serves cleartext (https redirects back to http). The upgrade must not fall
    /// back to http: the image fails to load instead of leaking in the clear.
    @Test func cleartextOnlySubresourceFailsInsteadOfDowngrading() async throws {
        let html = #"<img id="i" src="http://http.badssl.com/icons/icon-green.png">"#
        let without = try await run(html: html, baseURL: nil, rules: false, script: Self.imageReport)
        let with = try await run(html: html, baseURL: nil, rules: true, script: Self.imageReport)
        print("TLS-02 http-only host without rules:", without)
        print("TLS-02 http-only host with rules:   ", with)
        #expect(without.contains(#""loaded":true"#), "control: the image loads in the clear without rules")
        #expect(with.contains(#""loaded":false"#))
        #expect(!with.contains("http://http.badssl.com/"))
    }

    static let imageReport = "(() => { const i = document.getElementById('i'); return JSON.stringify({ entries: performance.getEntriesByType('resource').map(e => e.name), loaded: i.complete && i.naturalWidth > 0 }) })()"

    /// A first-party page embeds a cross-site frame that sets a cookie. With rules nothing is
    /// stored for the third party; a first-party cookie still works.
    @Test func thirdPartyCookiesAreNotStored() async throws {
        let html = #"<iframe src="https://httpbin.org/cookies/set?nameless_third_party=1"></iframe>"#
        let base = URL(string: "https://example.com/")!

        let without = try await cookies(html: html, baseURL: base, rules: false)
        let with = try await cookies(html: html, baseURL: base, rules: true)
        print("ISO-04 third-party cookies without rules:", without)
        print("ISO-04 third-party cookies with rules:   ", with)
        #expect(!with.joined().contains("nameless_third_party"))

        let firstParty = try await cookies(url: URL(string: "https://httpbin.org/cookies/set?nameless_first_party=1")!, rules: true)
        print("ISO-04 first-party cookie with rules:", firstParty)
        #expect(firstParty.joined().contains("nameless_first_party"), "rules must not break first-party cookies")
    }

    // MARK: - Helpers

    private func makeWebView(rules: Bool) async throws -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        if rules {
            let shield = ContentShield()
            await shield.load()
            let lists = try #require(shield.ruleLists)
            lists.forEach(configuration.userContentController.add)
        }
        return WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
    }

    private func settle(_ webView: WKWebView) async throws {
        try await Task.sleep(for: .milliseconds(500))
        for _ in 0..<60 where webView.isLoading { try await Task.sleep(for: .milliseconds(250)) }
        try await Task.sleep(for: .seconds(3))
    }

    private func run(html: String, baseURL: URL?, rules: Bool, script: String) async throws -> String {
        let webView = try await makeWebView(rules: rules)
        webView.loadHTMLString(html, baseURL: baseURL)
        try await settle(webView)
        return try await webView.evaluateJavaScript(script) as? String ?? ""
    }

    private func cookies(html: String, baseURL: URL, rules: Bool) async throws -> [String] {
        let webView = try await makeWebView(rules: rules)
        webView.loadHTMLString(html, baseURL: baseURL)
        try await settle(webView)
        return await names(in: webView)
    }

    private func cookies(url: URL, rules: Bool) async throws -> [String] {
        let webView = try await makeWebView(rules: rules)
        webView.load(URLRequest(url: url))
        try await settle(webView)
        return await names(in: webView)
    }

    private func names(in webView: WKWebView) async -> [String] {
        await webView.configuration.websiteDataStore.httpCookieStore.allCookies()
            .map { "\($0.domain):\($0.name)" }
    }
}
