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
        let driveBy = "<a id=a download=drive-by.txt>x</a><script>a.href = URL.createObjectURL(new Blob(['x'])); a.click()</script>"
        let body = task.request.url?.path == "/drive-by.html" ? driveBy : "<p>hello</p>"
        let html = Data("<!doctype html><title>Scheme OK</title>\(body)".utf8)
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

@Suite("HTTP request memory across WebKit's upgrade (TLS-01)")
struct RequestedHTTPTests {
    let http = URL(string: "http://http.badssl.com/")!
    let https = URL(string: "https://http.badssl.com/")!

    @Test func anHTTPRequestIsRemembered() {
        #expect(BrowserTabController.requestedHTTP(after: nil, wasHTTP: false, next: http))
    }

    @Test func theUpgradedCopyOfTheSameAddressKeepsIt() {
        #expect(BrowserTabController.requestedHTTP(after: http, wasHTTP: true, next: https))
        #expect(BrowserTabController.requestedHTTP(after: URL(string: "http://a.example:80/x?q=1")!, wasHTTP: true,
                                                   next: URL(string: "https://a.example/x?q=1")!))
    }

    @Test func aDifferentAddressOrAPlainHTTPSRequestDoesNot() {
        #expect(!BrowserTabController.requestedHTTP(after: http, wasHTTP: true, next: URL(string: "https://other.example/")!))
        #expect(!BrowserTabController.requestedHTTP(after: http, wasHTTP: true, next: URL(string: "https://http.badssl.com/other")!))
        #expect(!BrowserTabController.requestedHTTP(after: https, wasHTTP: false, next: https))
        #expect(!BrowserTabController.requestedHTTP(after: nil, wasHTTP: false, next: https))
    }
}

@Suite("A page refused while the gate was closed")
@MainActor
struct ResumeAfterGateTests {
    @Test func loadsOnceTheGateReopensAndNotBefore() async throws {
        let fake = FakeTunnel()
        let guardian = NetworkGuardian.withFake(fake)
        let registry = CapsuleRegistry(latch: guardian.latch)
        registry.apply(await guardian.refresh())
        let capsule = registry.makeCapsule()
        let tab = try BrowserTabController(
            capsule: capsule, latch: guardian.latch, ruleLists: [],
            scope: .offlineHarness(scheme: StringSchemeHandler.scheme),
            schemeHandlers: [StringSchemeHandler.scheme: StringSchemeHandler()]
        )
        fake.update { $0.status = .disconnected }
        registry.apply(await guardian.refresh())
        let url = URL(string: "\(StringSchemeHandler.scheme)://test/index.html")!
        #expect(tab.load(url) != .allow)
        #expect(tab.failure != nil && tab.committedURL == nil)
        #expect(!tab.resumeIfAllowed(), "the gate is still closed")
        try await Task.sleep(for: .milliseconds(200))
        #expect(tab.committedURL == nil)

        fake.update { $0.status = .connected }
        registry.apply(await guardian.refresh())
        capsule.requireReverification()
        try capsule.activate()
        #expect(tab.resumeIfAllowed())
        for _ in 0..<100 where tab.title != "Scheme OK" { try await Task.sleep(for: .milliseconds(50)) }
        #expect(tab.committedURL == url && tab.failure == nil)
    }
}
