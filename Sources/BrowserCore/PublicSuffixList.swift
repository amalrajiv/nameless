public import Foundation

/// Which part of a host name someone actually owns (UI-01), from the Public Suffix List
/// (publicsuffix.org, MPL-2.0, bundled: `Resources/public_suffix_list.dat`).
///
/// In `accounts.google.com.evil.example` the owner is `evil.example`, and that is what the address bar
/// must make plain. Private suffixes count too: on `evil.github.io` the owner is `evil.github.io`, not
/// GitHub.
public struct PublicSuffixList: Sendable {
    private let rules: Set<String>
    private let wildcards: Set<String>
    private let exceptions: Set<String>

    /// The list in the app. Loaded once; Nameless does not start without it (see `PublicSuffixListTests`).
    public static let bundled: PublicSuffixList = {
        guard let url = Bundle.module.url(forResource: "public_suffix_list", withExtension: "dat"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return PublicSuffixList(text: "") }
        return PublicSuffixList(text: text)
    }()

    /// Rules in the list's own format: one per line, `//` comments, `*.` wildcards, `!` exceptions.
    public init(text: String) {
        var rules = Set<String>(), wildcards = Set<String>(), exceptions = Set<String>()
        for line in text.split(whereSeparator: \.isNewline) {
            let rule = line.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
            guard !rule.isEmpty, !rule.hasPrefix("//") else { continue }
            if rule.hasPrefix("!") { exceptions.insert(Self.ascii(String(rule.dropFirst()))) }
            else if rule.hasPrefix("*.") { wildcards.insert(Self.ascii(String(rule.dropFirst(2)))) }
            else { rules.insert(Self.ascii(rule)) }
        }
        (self.rules, self.wildcards, self.exceptions) = (rules, wildcards, exceptions)
    }

    public var isEmpty: Bool { rules.isEmpty }

    /// The suffix nobody owns, such as `co.uk`, for a host in ASCII (punycode) form.
    public func suffix(of host: String) -> String {
        let labels = Self.labels(host)
        // Longest match wins; an exception rule beats the wildcard it carves out of.
        for start in labels.indices {
            let candidate = labels[start...].joined(separator: ".")
            if exceptions.contains(candidate) { return labels[(start + 1)...].joined(separator: ".") }
            if rules.contains(candidate) { return candidate }
            if start + 1 < labels.count, wildcards.contains(labels[(start + 1)...].joined(separator: ".")) { return candidate }
        }
        // Not on the list: its last label, as browsers do.
        return labels.last ?? ""
    }

    /// The owner's part: the suffix and one label before it. `nil` for a host that is only a suffix, an
    /// IP address or empty.
    public func registrableDomain(of host: String) -> String? {
        let labels = Self.labels(host)
        guard !labels.isEmpty, !Self.isIPAddress(host) else { return nil }
        let suffixCount = Self.labels(suffix(of: host)).count
        guard labels.count > suffixCount else { return nil }
        return labels.suffix(suffixCount + 1).joined(separator: ".")
    }

    private static func labels(_ host: String) -> [String] {
        host.lowercased().split(separator: ".", omittingEmptySubsequences: true).map(String.init)
    }

    static func isIPAddress(_ host: String) -> Bool {
        host.hasPrefix("[") || host.split(separator: ".").count == 4 && host.split(separator: ".").allSatisfy { UInt8($0) != nil }
    }

    /// The list writes international names in Unicode; addresses arrive in punycode.
    private static func ascii(_ rule: String) -> String {
        let lowered = rule.lowercased()
        guard !lowered.allSatisfy(\.isASCII) else { return lowered }
        return URL(string: "https://\(lowered)/")?.host(percentEncoded: false)?.lowercased() ?? lowered
    }
}
