import Foundation
import Testing
@testable import BrowserCore

@Suite("OriginDisplay (UI-01)")
struct OriginDisplayTests {
    func display(_ s: String, trustFailure: Bool = false) -> OriginDisplay {
        OriginDisplay.make(for: URL(string: s)!, trustFailureSeen: trustFailure)!
    }

    @Test func secureHost() {
        let d = display("https://www.example.com/path?q=1")
        #expect(d.summary == "www.example.com")
        #expect(d.security == .secure)
        #expect(!d.isInternationalized)
        #expect(d.editableText == "https://www.example.com/path?q=1")
    }

    @Test func userInfoNeverShown() {
        let d = display("https://bank.example@evil.example/login")
        #expect(d.summary == "evil.example")
        #expect(!d.editableText.contains("bank.example"))
        #expect(!d.editableText.contains("@"))
    }

    @Test func lookalikeHostShownAsPunycode() {
        // Cyrillic "а" in place of Latin "a".
        let d = display("https://аpple.com/")
        #expect(d.summary == "xn--pple-43d.com")
        #expect(d.isInternationalized)
        #expect(d.editableText.hasPrefix("https://xn--pple-43d.com"))
    }

    @Test func ipv6HostsAreBracketedAndDoNotCrash() {
        let d = display("http://[::1]/")
        #expect(d.summary == "[::1]")
        #expect(d.editableText == "http://[::1]/")
        #expect(display("https://[2606:4700:4700::1111]:8443/x").summary == "[2606:4700:4700::1111]:8443")
        #expect(display("http://[fe80::1%25en0]/").summary.hasPrefix("[fe80::1"))
    }

    @Test func encodedBidiOverrideIsShownEncoded() {
        let d = display("https://%E2%80%AEevil.com/")
        #expect(!d.summary.unicodeScalars.contains("\u{202E}"))
        #expect(d.summary.contains("%e2%80%ae"))
    }

    @Test func nonDefaultPortShown() {
        #expect(display("https://example.com:8443/").summary == "example.com:8443")
        #expect(display("https://example.com:443/").summary == "example.com")
    }

    @Test func securityStates() {
        #expect(display("http://example.com/").security == .notSecure)
        #expect(display("https://example.com/", trustFailure: true).security == .notSecure)
        #expect(display("about:blank").security == .neutral)
        #expect(display("about:blank").summary == "about:blank")
    }
}

@Suite("NavigationFailure (TLS-01, TLS-03)")
struct NavigationFailureTests {
    func urlError(_ code: Int) -> NSError { NSError(domain: NSURLErrorDomain, code: code) }

    @Test func certificateErrorsAreInsecure() {
        for code in [NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasBadDate,
                     NSURLErrorServerCertificateHasUnknownRoot, NSURLErrorSecureConnectionFailed] {
            #expect(NavigationFailure.classify(urlError(code), requestedHTTP: false, trustFailureSeen: false) == .insecureConnection)
        }
    }

    @Test func cancelledTrustChallengeWinsOverPlainCancellation() {
        #expect(NavigationFailure.classify(urlError(NSURLErrorCancelled), requestedHTTP: false, trustFailureSeen: true) == .insecureConnection)
        #expect(NavigationFailure.classify(urlError(NSURLErrorCancelled), requestedHTTP: false, trustFailureSeen: false) == nil)
    }

    @Test func failedUpgradeIsHTTPSUnavailable() {
        #expect(NavigationFailure.classify(urlError(NSURLErrorCannotConnectToHost), requestedHTTP: true, trustFailureSeen: false) == .httpsUnavailable)
    }

    @Test func unreachableAndPolicyInterruption() {
        #expect(NavigationFailure.classify(urlError(NSURLErrorCannotFindHost), requestedHTTP: false, trustFailureSeen: false) == .unreachable(code: NSURLErrorCannotFindHost))
        #expect(NavigationFailure.classify(NSError(domain: "WebKitErrorDomain", code: 102), requestedHTTP: false, trustFailureSeen: false) == nil)
    }
}

@Suite("PromptActivationGate (PD-01)")
struct PromptActivationGateTests {
    let clock = ContinuousClock()

    @Test func disabledForDelayAfterShowing() {
        let shown = clock.now
        let gate = PromptActivationGate(shownAt: shown)
        #expect(!gate.isEnabled(at: shown))
        #expect(!gate.isEnabled(at: shown.advanced(by: .milliseconds(499))))
        #expect(gate.isEnabled(at: shown.advanced(by: .milliseconds(500))))
    }

    @Test func focusChangeRestartsTheDelay() {
        let shown = clock.now
        var gate = PromptActivationGate(shownAt: shown)
        gate.focusChanged(at: shown.advanced(by: .milliseconds(450)))
        #expect(!gate.isEnabled(at: shown.advanced(by: .milliseconds(900))))
        #expect(gate.isEnabled(at: shown.advanced(by: .milliseconds(950))))
    }
}

@Suite("NavigationScope (offline harness)")
struct NavigationScopeTests {
    func decide(_ s: String, scope: NavigationScope, main: Bool = true) -> NavigationDecision {
        NavigationPolicy.decide(NavigationRequest(url: URL(string: s)!, isMainFrame: main, isUserInitiated: true),
                                gateOpen: true, capsuleActive: true, scope: scope)
    }

    @Test func harnessAllowsOnlyItsSchemeAndNeverTheWeb() {
        let harness = NavigationScope.offlineHarness(scheme: "nameless-harness")
        #expect(decide("nameless-harness://test/index.html", scope: harness) == .allow)
        #expect(decide("https://example.com/", scope: harness) == .block(.webDisabled))
        #expect(decide("wss://example.com/", scope: harness, main: false) == .block(.webDisabled))
        // Specific reasons still win in the harness.
        #expect(decide("http://192.168.1.1/", scope: harness) == .block(.localNetworkHost))
        #expect(decide("http://x.onion/", scope: harness) == .block(.onionOutsideTorMode))
    }

    @Test func productionHasNoTestScheme() {
        #expect(decide("nameless-harness://test/index.html", scope: .production) == .confirmExternalScheme("nameless-harness"))
        #expect(decide("https://example.com/", scope: .production) == .allow)
    }

    @Test func closedGateStillBlocksTheHarnessScheme() {
        let harness = NavigationScope.offlineHarness(scheme: "nameless-harness")
        let d = NavigationPolicy.decide(NavigationRequest(url: URL(string: "nameless-harness://test/")!, isMainFrame: true, isUserInitiated: true),
                                        gateOpen: false, capsuleActive: true, scope: harness)
        #expect(d == .block(.gateClosed))
    }
}

@Suite("OriginDisplay robustness (UI-01 fuzz corpus)")
struct OriginDisplayFuzzTests {
    static let corpus = [
        "http://[::1]/", "http://[::ffff:127.0.0.1]:80/", "http://[fe80::1%25en0]/", "http://[fe80::1%en0]/",
        "https://xn--80ak6aa92e.com/", "https://пример.рф/", "https://a.b.c.d.e.f.g.example.co.uk/",
        "https://example.com:0/", "https://example.com:65535/", "https://user@example.com/", "https://:@example.com/",
        "https://exa%20mple.com/", "https://%E2%80%AEevil.com/", "https://\u{202E}moc.evil/", "https://example.com./",
        "about:blank", "about:srcdoc", "data:text/html,x", "blob:https://example.com/uuid", "mailto:a@b.c",
        "nameless-harness://test/index.html", "https://" + String(repeating: "a", count: 300) + ".com/",
        "https://0x7f.1/", "http://2130706433/", "https://example.com/" + String(repeating: "%", count: 50),
    ]

    @Test(arguments: corpus)
    func neverCrashesAndNeverShowsUserInfo(_ string: String) {
        guard let url = URL(string: string) else { return } // Unparseable input never reaches the display.
        let display = OriginDisplay.make(for: url)
        if let display, ["http", "https"].contains(display.scheme) {
            #expect(!display.editableText.contains("user@"))
            #expect(!display.summary.contains("@"))
            #expect(display.summary.unicodeScalars.allSatisfy { $0.isASCII && $0.value >= 0x21 },
                    "web host summary is printable ASCII: no bidi, invisible or look-alike characters")
        }
    }
}
