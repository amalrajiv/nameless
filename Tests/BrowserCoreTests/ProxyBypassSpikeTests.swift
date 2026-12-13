import AppKit
import Foundation
import Network
import Testing
import WebKit
@testable import BrowserCore

/// Spike S1 (docs/design/NAMELESS_ONLY_TUNNEL.md): does WebKit send every request through
/// `proxyConfigurations` with failover off?
///
/// Runs only when `NAMELESS_S1_PORT` is set, against `scripts/spikes/socks_probe.py` (or any SOCKS5
/// proxy that needs a username and password). Two modes:
/// - `deny`: the proxy refuses every request, so **any probe that still succeeds went direct**.
/// - `forward`: the proxy forwards; used to read which requests went through it, whether host names
///   reach it (remote DNS) and whether HTTP/3 is used (UDP cannot go through this proxy).
/// Uses the production WebKit configuration (Lockdown, HTTPS-only) without content rules, so the
/// result is about WebKit itself.
@Suite("S1 proxy bypass spike", .enabled(if: ProcessInfo.processInfo.environment["NAMELESS_S1_PORT"] != nil))
@MainActor
struct ProxyBypassSpikeTests {
    let env = ProcessInfo.processInfo.environment
    var mode: String { env["NAMELESS_S1_MODE"] ?? "deny" }

    @Test func subresourcesAndAPIs() async throws {
        let webView = makeWebView()
        webView.loadHTMLString(Self.probePage, baseURL: URL(string: "https://example.com/")!)
        var report = ""
        for _ in 0..<160 {
            try await Task.sleep(for: .milliseconds(250))
            if let done = try? await webView.evaluateJavaScript("window.__s1 || ''") as? String, !done.isEmpty {
                report = done
                break
            }
        }
        print("S1[\(mode)] probes: \(report)")
        #expect(!report.isEmpty, "the probe page did not finish")
        if mode == "deny" {
            // In deny mode nothing can succeed through the proxy.
            #expect(!report.contains(#""ok":true"#), "a request succeeded although the proxy refused everything: it went direct")
        }
    }

    @Test func mainFrameNavigation() async throws {
        let webView = makeWebView()
        let url = URL(string: "https://cloudflare-quic.com/?s1=\(UUID().uuidString.prefix(8))")!
        var protocols: [String] = []
        for _ in 0..<2 {   // twice: HTTP/3 is only tried after an Alt-Svc header from the first load
            webView.load(URLRequest(url: url))
            try await Task.sleep(for: .milliseconds(500))
            for _ in 0..<60 where webView.isLoading { try await Task.sleep(for: .milliseconds(250)) }
            let proto = try? await webView.evaluateJavaScript(
                "performance.getEntriesByType('navigation').map(e => e.nextHopProtocol).join(',') + '|' + document.title") as? String
            protocols.append(proto ?? "<no page>")
        }
        print("S1[\(mode)] main frame (protocol|title): \(protocols)")
        if mode == "deny" {
            #expect(protocols.allSatisfy { $0 == "<no page>" || $0.hasPrefix("|") }, "a page loaded although the proxy refused everything")
        } else {
            #expect(!protocols.contains { $0.hasPrefix("h3") }, "HTTP/3 runs over UDP, which this proxy cannot carry: it bypassed the proxy")
        }
    }

    /// Media can be fetched outside WebKit's own loader (AVFoundation, especially for HLS), so it
    /// gets its own probe. Production blocks playback without a user gesture, which also stopped
    /// any media request in the main probe; here autoplay is allowed so the media stack runs.
    @Test(arguments: [
        "https://test-videos.co.uk/vids/bigbuckbunny/mp4/h264/360/Big_Buck_Bunny_360_10s_1MB.mp4",
        "https://test-streams.mux.dev/x36xhzz/x36xhzz.m3u8",
    ])
    func media(source: String) async throws {
        let webView = makeWebView(allowAutoplay: true)
        let window = NSWindow(contentRect: webView.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = webView
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        let html = """
        <video id="v" muted autoplay playsinline src="\(source)"></video>
        <script>
        const v = document.getElementById('v'); window.__m = '';
        const done = s => { if (!window.__m) window.__m = s; };
        v.addEventListener('loadedmetadata', () => done('loaded duration=' + v.duration));
        v.addEventListener('error', () => done('error ' + (v.error && v.error.code)));
        setTimeout(() => done('timeout readyState=' + v.readyState + ' networkState=' + v.networkState), 15000);
        v.play().catch(e => {});
        </script>
        """
        webView.loadHTMLString(html, baseURL: URL(string: "https://example.com/")!)
        var result = ""
        for _ in 0..<80 {
            try await Task.sleep(for: .milliseconds(250))
            if let m = try? await webView.evaluateJavaScript("window.__m || ''") as? String, !m.isEmpty { result = m; break }
        }
        print("S1[\(mode)] media \(URL(string: source)!.pathExtension): \(result)")
        if mode == "deny" {
            #expect(!result.hasPrefix("loaded"), "media loaded although the proxy refused everything: it went direct")
        }
    }

    // MARK: - Setup

    private func makeWebView(allowAutoplay: Bool = false) -> WKWebView {
        let store = WKWebsiteDataStore.nonPersistent()
        var proxy = ProxyConfiguration(socksv5Proxy: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(env["NAMELESS_S1_PORT"]!)!))
        proxy.allowFailover = false
        proxy.applyCredential(username: env["NAMELESS_S1_USER"] ?? "", password: env["NAMELESS_S1_PASSWORD"] ?? "")
        store.proxyConfigurations = [proxy]
        let configuration = WebViewFactory.makeConfiguration(store: store, ruleLists: [])
        if allowAutoplay { configuration.mediaTypesRequiringUserActionForPlayback = [] }
        let webView = WebViewFactory.makeWebView(configuration: configuration)
        webView.frame = CGRect(x: 0, y: 0, width: 800, height: 600)
        return webView
    }

    /// Every probe resolves to {type, ok, detail}. `ok` means the network answered.
    /// Hosts are chosen so each probe type is identifiable in the proxy log.
    static let probePage = #"""
    <!doctype html><meta charset="utf-8"><title>S1</title>
    <link rel="dns-prefetch" href="https://www.iana.org/">
    <link rel="preconnect" href="https://www.wikipedia.org/">
    <link rel="prefetch" href="https://example.net/?s1-prefetch">
    <body><script>
    const r = () => Math.random().toString(36).slice(2);
    const timeout = (ms) => new Promise(res => setTimeout(() => res({ ok: false, detail: 'timeout' }), ms));
    const probe = (type, fn, ms = 12000) =>
      Promise.race([Promise.resolve().then(fn).then(v => ({ ok: true, ...(v || {}) }), e => ({ ok: false, detail: String(e) })), timeout(ms)])
        .then(v => ({ type, ...v }));
    const element = (tag, attrs, okEvent, failEvent) => new Promise((res, rej) => {
      const el = document.createElement(tag);
      el.addEventListener(okEvent, () => res({}));
      el.addEventListener(failEvent, () => rej('error event'));
      Object.assign(el, attrs); document.body.appendChild(el);
    });
    const probes = [
      probe('img', () => element('img', { src: 'https://httpbin.org/image/png?' + r() }, 'load', 'error')),
      probe('script', () => element('script', { src: 'https://cdnjs.cloudflare.com/ajax/libs/lodash.js/4.17.21/lodash.min.js?' + r() }, 'load', 'error')),
      probe('fetch-cors', () => fetch('https://httpbin.org/get?' + r()).then(x => ({ detail: x.status }))),
      probe('fetch-no-cors', () => fetch('https://example.org/?' + r(), { mode: 'no-cors' }).then(() => ({}))),
      probe('fetch-keepalive', () => fetch('https://httpbin.org/post?' + r(), { method: 'POST', body: 'x', keepalive: true }).then(x => ({ detail: x.status }))),
      probe('xhr', () => new Promise((res, rej) => { const x = new XMLHttpRequest(); x.onload = () => res({ detail: x.status }); x.onerror = () => rej('xhr error'); x.open('GET', 'https://httpbin.org/get?xhr=' + r()); x.send(); })),
      probe('websocket', () => new Promise((res, rej) => { const w = new WebSocket('wss://ws.postman-echo.com/raw'); w.onopen = () => { w.close(); res({}); }; w.onerror = () => rej('ws error'); })),
      probe('eventsource', () => new Promise((res, rej) => { const s = new EventSource('https://stream.wikimedia.org/v2/stream/recentchange'); s.onopen = () => { s.close(); res({}); }; s.onerror = () => { s.close(); rej('es error'); }; })),
      probe('font', () => new FontFace('s1', 'url(https://fonts.gstatic.com/s/roboto/v30/KFOmCnqEu92Fr1Mu4mxK.woff2)').load().then(() => ({}))),
      probe('video-mp4', () => element('video', { preload: 'auto', muted: true, src: 'https://test-videos.co.uk/vids/bigbuckbunny/mp4/h264/360/Big_Buck_Bunny_360_10s_1MB.mp4' }, 'loadedmetadata', 'error'), 15000),
      probe('video-hls', () => element('video', { preload: 'auto', muted: true, src: 'https://test-streams.mux.dev/x36xhzz/x36xhzz.m3u8' }, 'loadedmetadata', 'error'), 15000),
      probe('webrtc-stun', () => {
        if (typeof RTCPeerConnection === 'undefined') return Promise.reject('RTCPeerConnection unavailable');
        return new Promise((res, rej) => {
          const pc = new RTCPeerConnection({ iceServers: [{ urls: 'stun:stun.l.google.com:19302' }] });
          const kinds = [];
          pc.onicecandidate = e => { if (e.candidate) kinds.push(e.candidate.type || '?'); else { pc.close(); kinds.includes('srflx') ? res({ detail: kinds.join(',') }) : rej('no server-reflexive candidate: ' + kinds.join(',')); } };
          pc.createDataChannel('s1');
          pc.createOffer().then(o => pc.setLocalDescription(o)).catch(rej);
        });
      }),
      probe('beacon-queued', () => navigator.sendBeacon('https://postman-echo.com/post?' + r(), 'x') ? Promise.reject('queued; outcome only visible in the proxy log') : Promise.reject('refused')),
    ];
    Promise.all(probes).then(results => { window.__s1 = JSON.stringify(results); });
    </script>
    """#
}
