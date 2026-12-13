import Foundation
import Testing
import WebKit
import GuardianTestSupport
import NetworkGuardian
import SessionIsolation
@testable import BrowserCore

final class StringSchemeHandler: NSObject, WKURLSchemeHandler {
    static let scheme = "nameless-test"
    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        let html = Data("<!doctype html><title>Scheme OK</title><p>hello</p>".utf8)
        task.didReceive(URLResponse(url: task.request.url!, mimeType: "text/html", expectedContentLength: html.count, textEncodingName: "utf-8"))
        task.didReceive(html)
        task.didFinish()
    }
    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}
}

@Suite("Custom-scheme load (offline harness path)")
@MainActor
struct TestSchemeLoadTests {
    @Test func harnessSchemePageCommitsAndGetsTitle() async throws {
        let guardian = NetworkGuardian.withFake(FakeTunnel())
        await guardian.refresh()
        let capsule = CapsuleRegistry(latch: guardian.latch).makeCapsule()
        let tab = try BrowserTabController(
            capsule: capsule, latch: guardian.latch, ruleLists: [],
            scope: .offlineHarness(scheme: StringSchemeHandler.scheme),
            schemeHandlers: [StringSchemeHandler.scheme: StringSchemeHandler()]
        )
        let url = URL(string: "\(StringSchemeHandler.scheme)://test/index.html")!
        #expect(tab.load(url) == .allow)
        for _ in 0..<100 where tab.title != "Scheme OK" {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(tab.committedURL == url)
        #expect(tab.title == "Scheme OK")
        #expect(tab.failure == nil)
    }
}

@Suite("HTTPS-only policy scope (TLS-01)")
struct HTTPSPolicyScopeTests {
    @Test func webSchemesGetErrorOnFailure() {
        #expect(BrowserTabController.httpsPolicy(for: URL(string: "http://example.com")!) == .errorOnFailure)
        #expect(BrowserTabController.httpsPolicy(for: URL(string: "HTTPS://example.com")!) == .errorOnFailure)
    }

    @Test func otherAllowedSchemesKeepTheirRequest() {
        #expect(BrowserTabController.httpsPolicy(for: URL(string: "about:blank")!) == .keepAsRequested)
        #expect(BrowserTabController.httpsPolicy(for: URL(string: "nameless-test://t/x")!) == .keepAsRequested)
    }
}
