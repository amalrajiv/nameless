import Foundation
import Testing
import WebKit
@testable import BrowserCore
@testable import ContentShield

/// Real sites with the real lists. Only when asked for, because it uses this Mac's own connection:
/// `NAMELESS_LIVE_LISTS=<folder with easylist.txt and easyprivacy.txt> swift test --filter LiveListTests`.
/// Always with blocking on, so the listed hosts are not contacted.
@Suite("Real sites with the real lists", .serialized, .enabled(if: ProcessInfo.processInfo.environment["NAMELESS_LIVE_LISTS"] != nil))
@MainActor
struct LiveListTests {
    @Test func sitesWorkAndTrackersStayAway() async throws {
        let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["NAMELESS_LIVE_LISTS"]!)
        let text = try ["easylist.txt", "easyprivacy.txt"].map { try String(contentsOf: folder.appendingPathComponent($0), encoding: .utf8) }.joined(separator: "\n")
        let converted = try #require(FilterConverter.convert(text, maxRules: TrackerShield.maxRules))
        let place = FileManager.default.temporaryDirectory.appendingPathComponent("nameless-live-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: place) }
        let store = try #require(WKContentRuleListStore(url: place))
        let shield = ContentShield()
        await shield.load()
        var lists = try #require(shield.ruleLists)
        for (index, json) in converted.lists.enumerated() { lists.append(try #require(await RuleCompiler(store: store).compile(json, identifier: "l\(index)"))) }

        let known = ["doubleclick.net", "googlesyndication.com", "google-analytics.com", "googletagmanager.com", "adnxs.com", "criteo.com", "taboola.com",
                     "outbrain.com", "scorecardresearch.com", "amazon-adsystem.com", "facebook.net", "hotjar.com", "chartbeat.com", "rubiconproject.com", "pubmatic.com"]
        for address in ["https://adblock-tester.com/", "https://www.bbc.com/news", "https://www.theguardian.com/international", "https://www.cnn.com/",
                        "https://en.wikipedia.org/wiki/Switzerland", "https://github.com/WebKit/WebKit", "https://stackoverflow.com/questions", "https://duckduckgo.com/?q=weather"] {
            let view = WebViewFactory.makeWebView(configuration: WebViewFactory.makeConfiguration(store: .nonPersistent(), ruleLists: lists))
            view.frame = CGRect(x: 0, y: 0, width: 1200, height: 900)
            view.load(URLRequest(url: URL(string: address)!))
            for _ in 0..<200 where view.isLoading || (view.title ?? "").isEmpty { try await Task.sleep(for: .milliseconds(100)) }
            try await Task.sleep(for: .seconds(4))
            func js(_ script: String) async -> String { (try? await view.evaluateJavaScript(script)) as? String ?? "" }
            let hosts = await js("[...new Set(performance.getEntriesByType('resource').map(e => new URL(e.name).host))].sort().join(' ')").split(separator: " ").map(String.init)
            let words = Int(await js("String(document.body.innerText.split(/\\s+/).length)")) ?? 0
            let reached = hosts.filter { host in known.contains { host == $0 || host.hasSuffix("." + $0) } }
            print("SITE \(address) | \(view.title ?? "") | \(words) words | hosts: \(hosts.joined(separator: " "))")
            if address.contains("adblock-tester") { print("TESTER", await js("document.body.innerText.slice(0, 2500)")) }
            #expect(words > 30, "\(address) shows nothing")
            #expect(reached.isEmpty, "\(address) reached \(reached)")
        }
    }
}
