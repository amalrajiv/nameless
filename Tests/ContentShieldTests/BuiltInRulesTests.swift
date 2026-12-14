import Foundation
import Testing
import WebKit
@testable import ContentShield

/// Approximates WebKit's matching (case-insensitive regex on the canonical URL).
func matchesLocalRule(_ url: String) -> Bool {
    BuiltInRules.hostPrefixes.contains { prefix in
        BuiltInRules.localNetworkHostPatterns.contains { pattern in
            let regex = try! NSRegularExpression(pattern: prefix + pattern, options: [.caseInsensitive])
            return regex.firstMatch(in: url, range: NSRange(url.startIndex..., in: url)) != nil
        }
    }
}

@Suite("Local-network content rules (CS-03)")
struct LocalNetworkRuleTests {
    @Test(arguments: [
        "http://127.0.0.1/", "http://127.0.0.1:8765/probe.png", "ws://127.0.0.1:9222/devtools", "https://10.0.0.1/",
        "http://192.168.1.1/admin", "http://172.16.0.1/", "http://172.31.255.254/", "http://169.254.169.254/latest/meta-data",
        "http://100.64.0.1/", "http://100.127.0.1/", "http://0.0.0.0/", "http://224.0.0.251/", "http://255.255.255.255/",
        "http://localhost/", "http://localhost:3000/", "http://localhost./", "http://app.localhost/",
        "http://printer.local/", "http://printer.local:631/", "http://printer.local./", "http://nas.lan/",
        "http://svc.internal/", "http://box.home.arpa/", "http://router/", "http://router:8080/x",
        "http://[::1]/", "http://[::]/", "http://[fd12:3456::1]/", "http://[fc00::1]:80/", "http://[fe80::1]/",
        "http://[ff02::fb]/", "http://[::ffff:127.0.0.1]/", "http://user:pw@127.0.0.1/", "http://x@192.168.0.1/",
        "https://[2606:4700:4700::1111]/", "wss://[2a00:1450::1]:8443/x", "http://u@[2400::1]/",
    ])
    func localDestinationsAreBlocked(url: String) {
        #expect(matchesLocalRule(url), "\(url) must be blocked")
    }

    @Test(arguments: [
        "https://example.com/", "https://www.local-news.com/", "https://localhosting.com/", "https://my.lan.example.com/",
        "https://printer.local.example.com/", "https://110.0.0.1/", "https://127example.com/", "https://1.1.1.1/",
        "https://100.63.0.1/", "https://100.128.0.1/", "https://172.15.0.1/", "https://172.32.0.1/", "https://192.169.0.1/",
        "https://internal.example.com/", "https://10.example.com/",
        "https://127.example.com/", "https://10.1x.example.com/", "https://192.168.example.com/", "https://0.example.org/",
        "https://224.example.net/", "https://10.0.0.1.example.com/",
    ])
    func publicDestinationsAreNotBlocked(url: String) {
        #expect(!matchesLocalRule(url), "\(url) must load")
    }

    @Test(arguments: ["nameless-harness://test/index.html", "about:blank", "blob:https://example.com/uuid",
                      "data:text/html,x", "file:///etc/hosts", "mailto:router@example.com"])
    func nonNetworkSchemesAreLeftAlone(url: String) {
        #expect(!matchesLocalRule(url), "\(url) is not a network request; navigation policy handles it")
    }

    @Test(arguments: ["wss://127.0.0.1/", "ws://localhost:9222/", "https://router/"])
    func everyNetworkSchemeIsCovered(url: String) {
        #expect(matchesLocalRule(url))
    }
}

@Suite("Content rule compilation (WebKit)")
@MainActor
struct ContentRuleCompilationTests {
    @Test(arguments: BuiltInRules.all.map(\.identifier))
    func everyBuiltInListCompiles(identifier: String) async throws {
        let list = try #require(BuiltInRules.all.first { $0.identifier == identifier })
        let compiled = try await WKContentRuleListStore.default()!
            .compileContentRuleList(forIdentifier: "test." + identifier, encodedContentRuleList: list.json)
        #expect(compiled != nil)
    }

    @Test func shieldBecomesReady() async {
        let shield = ContentShield()
        #expect(shield.ruleLists == nil, "no rule lists before loading: no tabs can be created")
        await shield.load()
        #expect(shield.state == .ready)
        #expect(shield.ruleLists?.count == BuiltInRules.all.count)
    }

    @Test func aBrokenListFailsClosed() async {
        let broken = BuiltInRules.RuleList(identifier: "test.broken", json: #"[{"trigger":{"url-filter":"(a|b)"},"action":{"type":"block"}}]"#)
        let shield = ContentShield(lists: [BuiltInRules.upgradeInsecure, broken])
        await shield.load()
        #expect(shield.state == .failed(identifier: "test.broken"))
        #expect(shield.ruleLists == nil, "no partial rule set")
    }
}

@Suite("HTTPS upgrade and cookie rules (TLS-02, ISO-04)")
struct UpgradeAndCookieRuleTests {
    @Test func upgradeRulesCoverHTTPAndWebSocketAndExemptOnion() throws {
        let rules = try JSONSerialization.jsonObject(with: Data(BuiltInRules.upgradeInsecure.json.utf8)) as! [[String: [String: String]]]
        let pairs = rules.map { ($0["trigger"]!["url-filter"]!, $0["action"]!["type"]!) }
        #expect(pairs.contains { $0 == ("^http://", "make-https") })
        #expect(pairs.contains { $0 == ("^ws://", "make-https") })
        // The onion exemptions must come after the upgrades they cancel.
        let lastUpgrade = pairs.lastIndex { $0.1 == "make-https" }!
        let firstExemption = pairs.firstIndex { $0.1 == "ignore-previous-rules" }!
        #expect(firstExemption > lastUpgrade)
    }

    @Test func thirdPartyCookieRule() throws {
        let rules = try JSONSerialization.jsonObject(with: Data(BuiltInRules.thirdPartyCookies.json.utf8)) as! [[String: Any]]
        let trigger = rules[0]["trigger"] as! [String: Any]
        #expect(trigger["load-type"] as? [String] == ["third-party"])
        #expect((rules[0]["action"] as! [String: String])["type"] == "block-cookies")
    }
}
