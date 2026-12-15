import AppKit
import ContentShield
import GuardianTestSupport
import NetworkGuardian
import SessionIsolation
import Testing
import WebKit
@testable import BrowserCore

/// Strict mode per site (ISO-03, CS-05, D-037), in a real web view, offline. The window is never shown.
@Suite("A site out of strict mode", .serialized)
@MainActor
struct RelaxedSiteTests {
    @MainActor final class Pages: NSObject, WKURLSchemeHandler {
        func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
            let url = task.request.url!
            let html = url.path == "/frame.html" ? Self.runner(name: "otherSite") : "<title>Ready</title><body>"
            let data = Data(html.utf8)
            task.didReceive(URLResponse(url: url, mimeType: "text/html", expectedContentLength: data.count, textEncodingName: "utf-8"))
            task.didReceive(data)
            task.didFinish()
        }
        func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}

        /// A frame's own attempt, told to the page above.
        static func runner(name: String) -> String {
            "<script>parent.postMessage([\(name.debugDescription), typeof RTCPeerConnection + '/' + typeof webkitRTCPeerConnection + '/' + typeof WebTransport], '*')</script>"
        }
    }

    private let tab: BrowserTabController
    private let relaxed = SiteExceptions()
    private let guardian = NetworkGuardian.withFake(FakeTunnel())
    private let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.borderless], backing: .buffered, defer: false)

    init() async throws {
        _ = NSApplication.shared
        let registry = CapsuleRegistry(latch: guardian.latch)
        registry.apply(await guardian.refresh())
        tab = try BrowserTabController(
            capsule: registry.makeCapsule(), latch: guardian.latch, ruleLists: [],
            scope: .offlineHarness(scheme: StringSchemeHandler.scheme), schemeHandlers: [StringSchemeHandler.scheme: Pages()],
            relaxedSites: relaxed
        )
        window.isReleasedWhenClosed = false
        window.contentView = tab.webView
    }

    private func open(_ host: String) async throws {
        let before = tab.committedURL
        tab.load(URL(string: "\(StringSchemeHandler.scheme)://\(host)/page.html")!)
        for _ in 0..<200 where tab.committedURL == before || tab.title.isEmpty || tab.isLoading { try await Task.sleep(for: .milliseconds(20)) }
    }

    private func has(_ feature: String) async -> Bool {
        (try? await tab.webView.evaluateJavaScript("typeof \(feature) !== 'undefined'") as? Bool) ?? false
    }

    /// The page has these features (true) or none of them (false); a mix fails.
    private func all(_ features: String...) async -> Bool? {
        var found = Set<Bool>()
        for feature in features { found.insert(await has(feature)) }
        return found.count == 1 ? found.first : nil
    }

    @Test func strictIsTheDefault() async throws {
        try await open("one")
        #expect(!tab.isRelaxed)
        #expect(await all("indexedDB", "FileReader", "WebAssembly") == false)
    }

    @Test func switchingItOffBringsTheMissingFeaturesBackForThatSiteOnly() async throws {
        try await open("one")
        tab.setStrict(false)
        try await Task.sleep(for: .milliseconds(600))
        #expect(tab.isRelaxed)
        #expect(await all("indexedDB", "FileReader", "WebAssembly") == true)

        try await open("two")
        #expect(!tab.isRelaxed)
        #expect(await all("indexedDB", "FileReader") == false, "another site in the same tab is strict again")

        try await open("one")
        #expect(await has("indexedDB"))
        tab.setStrict(true)
        try await Task.sleep(for: .milliseconds(600))
        #expect(await !has("indexedDB"))
    }

    /// Measured 15 Dec 2026: without this, a relaxed page's WebRTC sent UDP from this Mac's own address,
    /// past the private proxy. Every way a page can get a fresh copy is tried.
    @Test func aRelaxedPageHasNoPeerConnectionsInAnyFrame() async throws {
        try await open("one")
        tab.setStrict(false)
        try await Task.sleep(for: .milliseconds(600))
        #expect(await has("indexedDB"), "the page is relaxed")
        let script = """
            const r = {};
            const kinds = w => typeof w.RTCPeerConnection + '/' + typeof w.webkitRTCPeerConnection + '/' + typeof w.WebTransport;
            r.main = kinds(window);
            const blank = document.createElement('iframe'); document.body.append(blank); r.blank = kinds(blank.contentWindow); r.indexed = kinds(window[0]);
            const written = document.createElement('iframe'); document.body.append(written); written.contentDocument.write('<p>x'); written.contentDocument.close(); r.written = kinds(written.contentWindow);
            const sandboxed = document.createElement('iframe'); sandboxed.sandbox = 'allow-same-origin'; document.body.append(sandboxed); r.sandboxed = kinds(sandboxed.contentWindow);
            const told = new Promise(ok => { const got = {}; addEventListener('message', e => { got[e.data[0]] = e.data[1]; if (Object.keys(got).length === 5) ok(got); }); setTimeout(() => ok(got), 3000); });
            const runner = name => \(Pages.runner(name: "NAME").debugDescription).replace('"NAME"', JSON.stringify(name));
            const add = set => { const f = document.createElement('iframe'); set(f); document.body.append(f); };
            add(f => f.srcdoc = runner('srcdoc'));
            add(f => { f.sandbox = 'allow-scripts'; f.srcdoc = runner('sandboxScripts'); });
            add(f => f.src = 'data:text/html,' + encodeURIComponent(runner('dataFrame')));
            add(f => f.src = URL.createObjectURL(new Blob([runner('blobFrame')], { type: 'text/html' })));
            add(f => f.src = '\(StringSchemeHandler.scheme)://other/frame.html');
            Object.assign(r, await told);
            const worker = new Worker(URL.createObjectURL(new Blob(['postMessage(typeof self.RTCPeerConnection)'])));
            r.worker = await new Promise(ok => { worker.onmessage = e => ok(e.data); setTimeout(() => ok('no answer'), 2000); });
            document.open(); document.write('<p>gone'); document.close();
            r.rewritten = kinds(window);
            return r;
            """
        let found = try #require(try await tab.webView.callAsyncJavaScript(script, contentWorld: .page) as? [String: String])
        #expect(found.count == 12, "\(found)")
        for (frame, kinds) in found where frame != "worker" {
            #expect(kinds == "undefined/undefined/undefined", "\(frame): \(kinds)")
        }
        #expect(found["worker"] == "undefined")
    }

    @Test func theSwitchHoldsOnlyUntilTheListIsCleared() async throws {
        try await open("one")
        tab.setStrict(false)
        #expect(tab.isRelaxed)
        relaxed.clear()
        #expect(!tab.isRelaxed)
    }
}
