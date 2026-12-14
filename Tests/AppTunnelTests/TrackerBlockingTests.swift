import Foundation
import GuardianTestSupport
import NetworkGuardian
import SessionIsolation
import Testing
import WebKit
@testable import AppTunnel
@testable import BrowserCore
@testable import ContentShield

/// CS-01: with the rules on, nothing is sent to a listed host, whatever kind of request it is.
@Suite("Listed hosts get no requests (CS-01)", .serialized)
@MainActor
struct TrackerBlockingTests {
    private func rules(_ text: String) async throws -> [WKContentRuleList] {
        let converted = try #require(FilterConverter.convert(text, maxRules: 150_000))
        let store = try #require(WKContentRuleListStore(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)))
        var lists: [WKContentRuleList] = []
        for (index, json) in converted.lists.enumerated() { lists.append(try #require(await RuleCompiler(store: store).compile(json, identifier: "t\(index)"))) }
        return lists
    }

    private func visit(_ lists: [WKContentRuleList]) async throws -> Set<String> {
        let internet = try await FakeInternet()
        let hosts = ["spy.example", "sub.spy.example", "spy.example.org", "fine.example"]
        for host in hosts { internet.records[host] = FakeInternet.webAddress }
        internet.pages["/"] = Data(("<title>page</title>" + hosts.map { host in
            let base = "http://\(host)/"
            return "<img src='\(base)img'><script src='\(base)script'></script><iframe src='\(base)frame'></iframe><link rel=stylesheet href='\(base)css'>"
                + "<script>fetch('\(base)fetch').catch(() => {}); navigator.sendBeacon('\(base)beacon', 'x'); try { new WebSocket('ws://\(host)/socket') } catch (e) {}</script>"
        }.joined()).utf8)
        let tunnel = InAppTunnel()
        let proxy = try await tunnel.openProxy()
        try await tunnel.start(internet.configuration)
        let store = WKWebsiteDataStore.nonPersistent()
        store.proxyConfigurations = [proxy.configuration()]
        let configuration = WebViewFactory.makeConfiguration(store: store, ruleLists: lists)
        configuration.defaultWebpagePreferences.preferredHTTPSNavigationPolicy = .keepAsRequested
        let view = WebViewFactory.makeWebView(configuration: configuration)
        view.load(URLRequest(url: URL(string: "http://site.example/")!))
        for _ in 0..<150 where view.title != "page" || view.isLoading { try await Task.sleep(for: .milliseconds(20)) }
        try await Task.sleep(for: .milliseconds(700))
        await tunnel.stop()
        return Set(internet.namesAsked)
    }

    @Test func noRequestOfAnyKindReachesAListedHost() async throws {
        let asked = try await visit(try await rules("||spy.example^"))
        #expect(!asked.contains("spy.example") && !asked.contains("sub.spy.example"))
        #expect(asked.isSuperset(of: ["site.example", "fine.example", "spy.example.org"]), "and no other host is")
        let all = try await visit([])
        #expect(all.isSuperset(of: ["spy.example", "sub.spy.example"]), "the control: without rules they are asked")
    }

    // MARK: The switch for one site

    final class Pages: NSObject, WKURLSchemeHandler {
        var asked: [String] = []
        func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
            let url = task.request.url!
            asked.append(url.host()! + url.path)
            let data = Data((url.path == "/page" ? "<title>\(url.host()!)</title><script src='nameless-test://spy.example/s.js'></script>" : "1").utf8)
            task.didReceive(URLResponse(url: url, mimeType: url.path == "/page" ? "text/html" : "text/javascript", expectedContentLength: data.count, textEncodingName: "utf-8"))
            task.didReceive(data)
            task.didFinish()
        }
        func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}
    }

    @Test func blockingCanBeOffForOneSiteAndStaysOnForOthers() async throws {
        let guardian = NetworkGuardian.withFake(FakeTunnel())
        let registry = CapsuleRegistry(latch: guardian.latch)
        registry.apply(await guardian.refresh())
        let pages = Pages(), exceptions = SiteExceptions()
        let lists = try await rules("||spy.example^")
        let tab = try BrowserTabController(
            capsule: registry.makeCapsule(), latch: guardian.latch, ruleLists: [], scope: .offlineHarness(scheme: "nameless-test"),
            schemeHandlers: ["nameless-test": pages], trackerLists: lists, exceptions: exceptions
        )
        func spied(_ action: () -> Void, title: String) async throws -> Bool {
            pages.asked = []
            action()
            for _ in 0..<100 where pages.asked.isEmpty || tab.isLoading || tab.title != title { try await Task.sleep(for: .milliseconds(20)) }
            try await Task.sleep(for: .milliseconds(200))
            #expect(pages.asked.contains(title + "/page"))
            return pages.asked.contains("spy.example/s.js")
        }
        let one = URL(string: "nameless-test://one.example/page")!, two = URL(string: "nameless-test://two.example/page")!
        #expect(try await !spied({ tab.load(one) }, title: "one.example"))
        #expect(try await spied({ tab.setBlocking(false) }, title: "one.example"), "switched off for this site")
        #expect(try await !spied({ tab.load(two) }, title: "two.example"), "still on for the next one")
        tab.goBack() // shown from memory, so nothing is asked
        for _ in 0..<100 where tab.title != "one.example" { try await Task.sleep(for: .milliseconds(20)) }
        #expect(try await spied({ tab.reload() }, title: "one.example"), "and off again on the way back")
        #expect(try await !spied({ tab.setBlocking(true) }, title: "one.example"))
        // New lists while it is off must not switch it on.
        _ = try await spied({ tab.setBlocking(false) }, title: "one.example")
        tab.setTrackerLists(try await rules("||spy.example^\n||x.example^"))
        #expect(try await spied({ tab.reload() }, title: "one.example"))
    }
}
