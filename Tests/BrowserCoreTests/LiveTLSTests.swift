import Foundation
import Testing
import WebKit
import GuardianTestSupport
import NetworkGuardian
import SessionIsolation
@testable import BrowserCore

/// Live TLS checks (TLS-01, TLS-03) against badssl.com, through the real `BrowserTabController`
/// (navigation policy, HTTPS-only per navigation, `TrustDecision`, failure classification) and the
/// production WebKit configuration. Runs only with `NAMELESS_LIVE_TLS=1`; the latch is opened by a
/// fake tunnel, and the traffic itself goes wherever this Mac routes it (on the project Mac, Mullvad).
@Suite("TLS on live sites", .enabled(if: ProcessInfo.processInfo.environment["NAMELESS_LIVE_TLS"] == "1"))
@MainActor
struct LiveTLSTests {
    struct Outcome: CustomStringConvertible {
        var failure: NavigationFailure?
        var committed: URL?
        var title: String
        var description: String {
            "failure=\(failure.map { "\($0)" } ?? "none") committed=\(committed?.absoluteString ?? "none") title=\"\(title)\""
        }
        /// A page was shown: something committed and no failure replaced it.
        var loaded: Bool { failure == nil && committed != nil }
    }

    /// Broken TLS must never show the page: a hard failure, classified as an insecure connection.
    @Test(arguments: [
        "https://expired.badssl.com/",
        "https://wrong.host.badssl.com/",
        "https://self-signed.badssl.com/",
        "https://untrusted-root.badssl.com/",
        "https://tls-v1-0.badssl.com:1010/",
        "https://tls-v1-1.badssl.com:1011/",
        "https://rc4.badssl.com/",
        "https://rc4-md5.badssl.com/",
        "https://3des.badssl.com/",
        "https://null.badssl.com/",
        "https://dh480.badssl.com/",
        "https://dh512.badssl.com/",
        "https://dh1024.badssl.com/",
    ])
    func brokenTLSHardFails(url: String) async throws {
        let outcome = try await load(url)
        print("TLS \(url): \(outcome)")
        #expect(!outcome.loaded, "\(url) must not load")
        #expect(outcome.committed == nil, "nothing from \(url) may be committed")
        #expect(outcome.failure != nil, "\(url) must end on the error page")
    }

    /// Measured, not asserted: revocation, SHA-1, certificate transparency and fetching a missing
    /// intermediate (AIA) belong to macOS's trust policy, which `TrustDecision` defers to.
    @Test(arguments: [
        "https://incomplete-chain.badssl.com/",
        "https://revoked.badssl.com/",
        "https://sha1-intermediate.badssl.com/",
        "https://no-sct.badssl.com/",
    ])
    func measuredTrustPolicy(url: String) async throws {
        print("TLS (measured) \(url): \(try await load(url))")
    }

    /// TLS-01: an http:// address for a host without working HTTPS ends on the error page, never
    /// on a page loaded in the clear. http.badssl.com redirects its HTTPS back to HTTP.
    @Test func httpOnlySiteIsNotLoadedInTheClear() async throws {
        let outcome = try await load("http://http.badssl.com/")
        print("TLS-01 http://http.badssl.com/: \(outcome)")
        #expect(!outcome.loaded)
        #expect(outcome.committed?.scheme != "http", "a cleartext page was committed")
        #expect(outcome.failure == .httpsUnavailable, "the user must be told the site does not offer HTTPS")
    }

    /// Controls: good TLS loads, and an http:// address with working HTTPS is upgraded.
    @Test(arguments: [
        ("https://badssl.com/", "https"),
        ("https://sha256.badssl.com/", "https"),
        ("https://tls-v1-2.badssl.com:1012/", "https"),
        ("http://example.com/", "https"),
    ])
    func goodSitesLoad(url: String, scheme: String) async throws {
        let outcome = try await load(url)
        print("TLS control \(url): \(outcome)")
        #expect(outcome.loaded, "\(url) should load")
        #expect(outcome.committed?.scheme == scheme)
    }

    // MARK: -

    private func load(_ address: String) async throws -> Outcome {
        let guardian = NetworkGuardian.withFake(FakeTunnel())
        await guardian.refresh()
        let capsule = CapsuleRegistry(latch: guardian.latch).makeCapsule()
        let tab = try BrowserTabController(capsule: capsule, latch: guardian.latch, ruleLists: [], scope: .production)
        let decision = tab.load(URL(string: address)!)
        guard decision == .allow else { return Outcome(failure: nil, committed: nil, title: "refused by policy: \(decision)") }
        try await Task.sleep(for: .milliseconds(500))
        for _ in 0..<80 where tab.isLoading && tab.failure == nil { try await Task.sleep(for: .milliseconds(250)) }
        try await Task.sleep(for: .milliseconds(500))
        return Outcome(failure: tab.failure, committed: tab.committedURL, title: tab.title)
    }
}
