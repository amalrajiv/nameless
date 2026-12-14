public import Foundation

/// Nameless's built-in WebKit content rules. Pure data so the patterns are unit-tested.
///
/// WebKit's `url-filter` is a restricted regular expression matched against the canonical URL,
/// case-insensitively: no `|`, no `{n,m}`. WebKit's URL parser canonicalises hosts before
/// matching (`http://0x7f.1/` becomes `http://127.0.0.1/`), so patterns target canonical forms.
public enum BuiltInRules {
    public struct RuleList: Sendable, Hashable {
        public let identifier: String
        public let json: String
    }

    /// TLS-02: upgrade cleartext subresources and WebSockets; `.onion` is exempt (TOR-04).
    public static var upgradeInsecure: RuleList {
        RuleList(identifier: "nameless.builtin.upgrade-insecure.v1", json: encode([
            rule(filter: "^http://", action: "make-https"),
            rule(filter: "^ws://", action: "make-https"),
            // url-filter has no `|`: one exemption per scheme. Must follow the rules it negates.
            rule(filter: "^http://[^/]*\\.onion[:/]", action: "ignore-previous-rules"),
            rule(filter: "^ws://[^/]*\\.onion[:/]", action: "ignore-previous-rules"),
        ]))
    }

    /// ISO-04: third-party requests never carry or set cookies, whether or not ITP is active.
    public static var thirdPartyCookies: RuleList {
        RuleList(identifier: "nameless.builtin.third-party-cookies.v1", json: encode([
            ["trigger": ["url-filter": ".*", "load-type": ["third-party"]], "action": ["type": "block-cookies"]],
        ]))
    }

    /// CS-03 for everything a page loads (images, scripts, frames, fetch, WebSocket, beacons...), also
    /// after a redirect: local and private destinations are blocked. For this Mac's own addresses it is
    /// the only layer: macOS does not send those to the private proxy (`ThisMacTests`).
    public static var localNetwork: RuleList {
        RuleList(identifier: "nameless.builtin.local-network.v3",
                 json: encode(hostPrefixes.flatMap { prefix in
                     localNetworkHostPatterns.map { rule(filter: prefix + $0, action: "block") }
                 }))
    }

    public static var all: [RuleList] { [upgradeInsecure, thirdPartyCookies, localNetwork] }

    /// Network schemes only (http, https, ws, wss — no `|` in url-filter, so one prefix each), an
    /// optional userinfo, then the host. Other schemes are left alone: applying these rules to every
    /// scheme blocked the offline harness's own `nameless-harness://test/` pages (found 13 Dec 2026).
    static let hostPrefixes = ["^https?://([^/@]*@)?", "^wss?://([^/@]*@)?"]

    /// Host patterns (after `hostPrefix`). Kept in step with `HostClassifier`.
    static let localNetworkHostPatterns: [String] = [
        // IPv4: the whole dotted address, so hostnames such as 10.example.com are not caught.
        ipv4("0"), ipv4("127"), ipv4("10"), ipv4("192", "168"), ipv4("169", "254"),
        ipv4("172", "1[6-9]"), ipv4("172", "2[0-9]"), ipv4("172", "3[01]"),
        ipv4("100", "6[4-9]"), ipv4("100", "[7-9][0-9]"), ipv4("100", "1[01][0-9]"), ipv4("100", "12[0-7]"),
        ipv4("22[4-9]"), ipv4("23[0-9]"), ipv4("24[0-9]"), ipv4("25[0-5]"),
        // Names
        "localhost[:/.]", "[^/:@]*\\.localhost[:/.]",
        "[^/:@]*\\.local[:/]", "[^/:@]*\\.local\\.[:/]",
        "[^/:@]*\\.lan[:/]", "[^/:@]*\\.internal[:/]", "[^/:@]*\\.home\\.arpa[:/]",
        // Single-label names resolve through the local search domain.
        "[^/:.@\\[]+[:/]",
        // Every IPv6 address written as numbers. One of them is this Mac's own public address, which
        // skips the private proxy and looks like any other (found 15 Dec 2026). Sites use names.
        "\\[",
    ]

    /// A canonical dotted-quad IPv4 host starting with the given octet patterns, then a port or path.
    static func ipv4(_ leading: String...) -> String {
        let octet = "[0-9][0-9]?[0-9]?"
        let parts = leading + Array(repeating: octet, count: 4 - leading.count)
        return parts.joined(separator: "\\.") + "[:/]"
    }

    static func rule(filter: String, action: String) -> [String: Any] {
        ["trigger": ["url-filter": filter], "action": ["type": action]]
    }

    static func encode(_ rules: [[String: Any]]) -> String {
        let data = try! JSONSerialization.data(withJSONObject: rules, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }
}
