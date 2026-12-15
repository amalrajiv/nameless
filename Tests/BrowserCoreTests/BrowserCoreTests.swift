import Foundation
import Testing
import WebKit
import GuardianTestSupport
import NetworkGuardian
import SessionIsolation
@testable import BrowserCore

@Suite("HostClassifier (CS-03)")
struct HostClassifierTests {
    @Test(arguments: [
        "localhost", "LOCALHOST", "localhost.", "foo.localhost", "127.0.0.1", "127.1", "127.255.255.254",
        "0x7f.1", "0x7f000001", "2130706433", "017700000001", "0177.0.0.1", "[::1]", "::1",
        "[::ffff:127.0.0.1]", "::ffff:7f00:1",
    ])
    func loopbackEncodings(host: String) {
        #expect(HostClassifier.classify(host) == .loopback)
    }

    @Test(arguments: ["0.0.0.0", "0", "0x0", "[::]"])
    func unspecified(host: String) {
        #expect(HostClassifier.classify(host) == .unspecified)
    }

    @Test(arguments: ["10.0.0.1", "10.1", "172.16.0.1", "172.31.255.255", "192.168.1.1", "0xc0a80101",
                      "3232235777", "fc00::1", "fd12:3456::1", "[::ffff:192.168.0.1]"])
    func privateRanges(host: String) {
        #expect(HostClassifier.classify(host) == .privateNetwork)
    }

    @Test(arguments: ["169.254.169.254", "fe80::1", "fe80::1%en0"])
    func linkLocal(host: String) {
        #expect(HostClassifier.classify(host) == .linkLocal)
    }

    @Test(arguments: ["100.64.0.1", "100.127.255.255", "10.64.0.1"])
    func mullvadInTunnelAddressesAreLocal(host: String) {
        #expect(HostClassifier.classify(host).isLocal)
    }

    @Test(arguments: ["printer.local", "router", "nas.lan", "box.home.arpa", "svc.internal"])
    func localNames(host: String) {
        #expect(HostClassifier.classify(host) == .localName)
    }

    @Test(arguments: ["example.com", "93.184.215.14", "1.1.1.1", "100.63.255.255", "100.128.0.1",
                      "172.32.0.1", "192.169.0.1", "xn--80ak6aa92e.com"])
    func publicHosts(host: String) {
        #expect(HostClassifier.classify(host) == .publicHost)
    }

    @Test(arguments: ["1.2.3.4.5", "256.0.0.1", "08.0.0.1", "1.2.3.0x100", "::g"])
    func invalidNumericHostsAreNotPublic(host: String) {
        #expect(HostClassifier.classify(host).isLocal)
    }

    /// One of these is this Mac's own public address, and it skips the private proxy.
    @Test(arguments: ["2606:4700:4700::1111", "[2606:4700:4700::1111]", "2a00::1", "2400:1234::dead:beef"])
    func everyIPv6AddressIsRefused(host: String) { #expect(HostClassifier.classify(host) == .ipv6Address && HostClassifier.classify(host).isLocal) }

    @Test(arguments: ["224.0.0.1", "239.255.255.250", "255.255.255.255", "ff02::1", "192.0.2.1", "2001:db8::1"])
    func multicastAndReservedAreBlocked(host: String) {
        #expect(HostClassifier.classify(host) == .multicastOrReserved)
    }
}

@Suite("NavigationPolicy (NET-02, PD-05, CS-03, TOR-04)")
struct NavigationPolicyTests {
    func decide(_ s: String, main: Bool = true, user: Bool = false, gate: Bool = true, active: Bool = true) -> NavigationDecision {
        NavigationPolicy.decide(NavigationRequest(url: URL(string: s)!, isMainFrame: main, isUserInitiated: user), gateOpen: gate, capsuleActive: active)
    }

    @Test func closedGateBlocksEverything() {
        #expect(decide("https://example.com", gate: false) == .block(.gateClosed))
        #expect(decide("about:blank", gate: false) == .block(.gateClosed))
        #expect(decide("https://example.com", active: false) == .block(.capsuleNotActive))
    }

    @Test func webSchemesAllowed() {
        #expect(decide("https://example.com/path?q=1") == .allow)
        #expect(decide("http://example.com") == .allow) // upgraded by preferredHTTPSNavigationPolicy
        #expect(decide("wss://example.com/socket", main: false) == .allow)
    }

    @Test func dangerousTopLevelSchemesBlocked() {
        #expect(decide("data:text/html,<h1>hi</h1>") == .block(.disallowedScheme))
        #expect(decide("javascript:alert(1)") == .block(.disallowedScheme))
        #expect(decide("javascript:alert(1)", main: false) == .block(.disallowedScheme))
        #expect(decide("file:///etc/passwd") == .block(.disallowedScheme))
        #expect(decide("blob:https://example.com/uuid") == .block(.disallowedScheme))
        #expect(decide("about:config") == .block(.disallowedScheme))
    }

    @Test func inPageSubframeSchemesAllowed() {
        #expect(decide("about:blank", main: false) == .allow)
        #expect(decide("about:srcdoc", main: false) == .allow)
        #expect(decide("data:text/html,x", main: false) == .allow)
        #expect(decide("blob:https://example.com/uuid", main: false) == .allow)
    }

    @Test func localNetworkBlockedInEveryFrame() {
        #expect(decide("http://192.168.1.1/admin") == .block(.localNetworkHost))
        #expect(decide("http://127.1:8080/", main: false) == .block(.localNetworkHost))
        #expect(decide("ws://localhost:9222/devtools", main: false) == .block(.localNetworkHost))
        #expect(decide("http://[::1]/") == .block(.localNetworkHost))
        #expect(decide("http://0x7f000001/") == .block(.localNetworkHost))
    }

    @Test func onionRefusedOutsideTorMode() {
        #expect(decide("http://duckduckgogg42xjoc72x3sjasowoarfbgcmvfimaftt6twagswzczad.onion/") == .block(.onionOutsideTorMode))
    }

    @Test func userInfoRefused() {
        #expect(decide("https://bank.com@evil.example/") == .block(.userInfoInURL))
    }

    @Test func externalSchemesNeedGestureAndConfirmation() {
        #expect(decide("mailto:a@example.com", user: true) == .confirmExternalScheme("mailto"))
        #expect(decide("mailto:a@example.com", user: false) == .block(.externalSchemeWithoutGesture))
        #expect(decide("zoommtg://join", main: false, user: true) == .block(.externalSchemeWithoutGesture))
    }
}

@Suite("URLIntake (APP-04)")
struct URLIntakeTests {
    @Test func typedBareHostBecomesHTTPS() throws {
        #expect(try URLIntake.parseTyped("example.com").get().absoluteString == "https://example.com")
        #expect(try URLIntake.parseTyped("  example.com/a?b=c  ").get().absoluteString == "https://example.com/a?b=c")
        #expect(try URLIntake.parseTyped("example.com:8443/x").get().absoluteString == "https://example.com:8443/x")
    }

    @Test(arguments: ["javascript:alert(1)", "file:///etc/passwd", "data:text/html,x", "ftp://example.com", "nameless://settings"])
    func dangerousSchemesRejected(input: String) {
        #expect(throws: URLIntake.Rejection.unsupportedScheme) { try URLIntake.parseExternal(input).get() }
        #expect(throws: URLIntake.Rejection.unsupportedScheme) { try URLIntake.parseTyped(input).get() }
    }

    @Test func otherRejections() {
        #expect(throws: URLIntake.Rejection.empty) { try URLIntake.parseTyped("   ").get() }
        #expect(throws: URLIntake.Rejection.malformed) { try URLIntake.parseTyped("how to bake bread").get() }
        #expect(throws: URLIntake.Rejection.containsUserInfo) { try URLIntake.parseExternal("https://user:pw@example.com/").get() }
        #expect(throws: URLIntake.Rejection.localNetworkHost) { try URLIntake.parseExternal("http://192.168.0.1/").get() }
        #expect(throws: URLIntake.Rejection.tooLong) { try URLIntake.parseExternal("https://e.com/" + String(repeating: "a", count: 9000)).get() }
        // External URLs never get a scheme added.
        #expect(throws: URLIntake.Rejection.self) { try URLIntake.parseExternal("example.com").get() }
    }

    @Test func queueHoldsUntilGateOpens() {
        var queue = PendingURLQueue()
        queue.enqueue(URL(string: "https://example.com")!)
        #expect(queue.drain(gateOpen: false).isEmpty)
        #expect(queue.urls.count == 1)
        #expect(queue.drain(gateOpen: true).count == 1)
        #expect(queue.urls.isEmpty)
    }

    @Test func queueIsBounded() {
        var queue = PendingURLQueue()
        for i in 0..<100 { queue.enqueue(URL(string: "https://example.com/\(i)")!) }
        #expect(queue.urls.count == PendingURLQueue.capacity)
    }
}

@Suite("TrustDecision (TLS-03)")
struct TrustDecisionTests {
    @Test func failedTrustCancels() {
        #expect(TrustDecision.serverTrustDisposition(evaluationPassed: false) == .cancelAuthenticationChallenge)
    }

    @Test func passedTrustNeverUsesCredentialDirectly() {
        #expect(TrustDecision.serverTrustDisposition(evaluationPassed: true) == .performDefaultHandling)
    }

    @Test func deprecatedTLSRefused() {
        #expect(TrustDecision.allowsDeprecatedTLS == false)
    }

    @Test func clientCertificatesRejected() {
        let space = URLProtectionSpace(host: "example.com", port: 443, protocol: "https", realm: nil,
                                       authenticationMethod: NSURLAuthenticationMethodClientCertificate)
        let challenge = URLAuthenticationChallenge(protectionSpace: space, proposedCredential: nil,
                                                   previousFailureCount: 0, failureResponse: nil, error: nil,
                                                   sender: NoopSender())
        #expect(TrustDecision.disposition(for: challenge) == .rejectProtectionSpace)
    }

    @Test func serverTrustWithoutTrustObjectCancels() {
        let space = URLProtectionSpace(host: "example.com", port: 443, protocol: "https", realm: nil,
                                       authenticationMethod: NSURLAuthenticationMethodServerTrust)
        let challenge = URLAuthenticationChallenge(protectionSpace: space, proposedCredential: nil,
                                                   previousFailureCount: 0, failureResponse: nil, error: nil,
                                                   sender: NoopSender())
        #expect(TrustDecision.disposition(for: challenge) == .cancelAuthenticationChallenge)
    }
}

final class NoopSender: NSObject, URLAuthenticationChallengeSender {
    func use(_ credential: URLCredential, for challenge: URLAuthenticationChallenge) {}
    func continueWithoutCredential(for challenge: URLAuthenticationChallenge) {}
    func cancel(_ challenge: URLAuthenticationChallenge) {}
}

@Suite("WebViewFactory (NET-02, ISO-01, ISO-03, APP-03)")
@MainActor
struct WebViewFactoryTests {
    @Test func refusesToCreateWebViewWhileGateClosed() {
        let registry = CapsuleRegistry(latch: GateLatch())
        let capsule = registry.makeCapsule()
        #expect(throws: WebViewFactory.FactoryError.gateClosed) { try WebViewFactory.makeWebView(for: capsule, ruleLists: []) }
        #expect(capsule.dataStore == nil)
    }

    @Test func tabControllerRefusedWhileGateClosed() {
        let latch = GateLatch()
        let capsule = CapsuleRegistry(latch: latch).makeCapsule()
        #expect(throws: WebViewFactory.FactoryError.self) { try BrowserTabController(capsule: capsule, latch: latch, ruleLists: []) }
    }

    @Test func hardenedConfiguration() async throws {
        let guardian = NetworkGuardian.withFake(FakeTunnel())
        await guardian.refresh()
        let capsule = CapsuleRegistry(latch: guardian.latch).makeCapsule()
        let webView = try WebViewFactory.makeWebView(for: capsule, ruleLists: [])
        let config = webView.configuration

        #expect(config.websiteDataStore.isPersistent == false)
        #expect(config.websiteDataStore === capsule.dataStore)
        // Lockdown comes with each navigation (`RelaxedSiteTests.strictIsTheDefault`); a Lockdown default would
        // make relaxing a site impossible.
        #expect(config.defaultWebpagePreferences.securityRestrictionMode == .maximizeCompatibility)
        #expect(config.userContentController.userScripts.contains { $0.source == WebViewFactory.noPeerConnections && !$0.isForMainFrameOnly && $0.injectionTime == .atDocumentStart })
        #expect(config.defaultWebpagePreferences.preferredHTTPSNavigationPolicy == .errorOnFailure)
        #expect(config.preferences.javaScriptCanOpenWindowsAutomatically == false)
        #expect(config.preferences.isFraudulentWebsiteWarningEnabled == false)
        #expect(config.preferences.isElementFullscreenEnabled, "only after the user's click, which WebKit enforces (D-043)")
        #expect(config.upgradeKnownHostsToHTTPS)
        #expect(config.allowsAirPlayForMediaPlayback == false)
        #expect(webView.allowsLinkPreview == false)
        #expect(webView.isInspectable == false)
        #expect(webView.customUserAgent == nil || webView.customUserAgent == "")
        // The same name as Safari on this Mac: "… (KHTML, like Gecko) Version/27.2 Safari/605.1.15".
        let name = try #require(try await webView.evaluateJavaScript("navigator.userAgent") as? String)
        #expect(name.hasSuffix(") " + WebViewFactory.safariName))
        #expect(name.hasPrefix("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko)"))
    }

    @Test func tabStopsLoadingWhenGateCloses() async throws {
        let guardian = NetworkGuardian.withFake(FakeTunnel())
        await guardian.refresh()
        let registry = CapsuleRegistry(latch: guardian.latch)
        let tab = try BrowserTabController(capsule: registry.makeCapsule(), latch: guardian.latch, ruleLists: [])

        await guardian.invalidate(.systemWillSleep)
        #expect(tab.load(URL(string: "https://example.com")!) == .block(.gateClosed))

        registry.apply(await guardian.state)
        #expect(tab.isSuspended)
        #expect(tab.webView.isHidden)
    }
}

@Suite("Links from other apps (APP-04)")
struct IncomingLinksTests {
    @Test func onlyPlainWebAddressesBecomeCards() {
        var links = IncomingLinks()
        #expect(links.receive(URL(string: "https://example.com/a")!) == nil)
        #expect(links.receive(URL(string: "file:///etc/passwd")!) == .unsupportedScheme)
        #expect(links.receive(URL(string: "javascript:alert(1)")!) == .unsupportedScheme)
        #expect(links.receive(URL(string: "https://user:pass@example.com/")!) == .containsUserInfo)
        #expect(links.receive(URL(string: "http://192.168.1.1/")!) == .localNetworkHost)
        #expect(links.waiting == [URL(string: "https://example.com/a")!])
    }

    @Test func theSameLinkTwiceIsOneCard() {
        var links = IncomingLinks()
        links.receive(URL(string: "https://example.com/")!)
        links.receive(URL(string: "https://example.com/")!)
        #expect(links.waiting.count == 1)
    }

    @Test func aFloodOfLinksIsCapped() {
        var links = IncomingLinks()
        for index in 0..<100 { links.receive(URL(string: "https://example.com/\(index)")!) }
        #expect(links.waiting.count == PendingURLQueue.capacity)
    }

    @Test func openingOrIgnoringRemovesTheCard() {
        var links = IncomingLinks()
        let url = URL(string: "https://example.com/")!
        links.receive(url)
        links.remove(url)
        #expect(links.waiting.isEmpty)
    }
}
