public import Foundation

/// What the address bar shows for the committed top-level document (UI-01).
///
/// Built only from the committed URL, never from page content, so a page cannot change it.
/// v1 rules, stricter than the spec's minimum:
/// - Userinfo is never shown (and such URLs are refused by `NavigationPolicy` anyway).
/// - Any non-ASCII host is shown in its punycode (`xn--`) form, so mixed-script and whole-script
///   look-alikes are always visible as such. (No Unicode display until a confusables check exists.)
/// - The host is shown in full; the view elides from the left so the registrable end stays visible.
public struct OriginDisplay: Sendable, Hashable {
    public enum Security: Sendable, Hashable {
        /// `https` with no certificate or mixed-content failure observed.
        case secure
        /// Anything else that may legitimately be committed (e.g. `about:blank`).
        case neutral
        /// `http` committed (should not happen with HTTPS-only), or a trust failure was seen.
        case notSecure
    }

    public let scheme: String
    /// ASCII host, punycode for internationalised names. Empty for `about:` URLs.
    public let host: String
    public let port: Int?
    /// The host contained a punycode label, so the user may be looking at an internationalised
    /// (possibly look-alike) name.
    public let isInternationalized: Bool
    public let security: Security
    /// Full URL for editing, with userinfo removed and the host in ASCII form.
    public let editableText: String

    /// What the owner of the site controls (UI-01): `evil.example` in `paypal.com.evil.example`. `nil` for IP
    /// addresses, hosts that are only a public suffix, and non-web schemes.
    public var registrableDomain: String? { host.isEmpty ? nil : PublicSuffixList.bundled.registrableDomain(of: host) }

    /// The summary in two parts: what comes before the owner's part, and the owner's part. Shown with the
    /// first part quieter, so a long name cannot hide whose site it is.
    public var emphasis: (lead: String, owner: String) {
        let text = summary
        guard let domain = registrableDomain, host.hasSuffix(domain) else { return ("", text) }
        let lead = String(host.dropLast(domain.count))
        return (lead, String(text.dropFirst(lead.count)))
    }

    /// For questions about a site ("… wants to use your camera"): the owner first, and the full host only
    /// when it says more, so a look-alike name cannot pass for someone else's.
    public var named: String {
        guard let domain = registrableDomain, domain != host else { return summary }
        return "\(domain) (\(summary))"
    }

    /// Short form for the toolbar: host (and non-default port), or the URL for non-web schemes.
    public var summary: String {
        guard !host.isEmpty else { return editableText }
        if let port { return "\(host):\(port)" }
        return host
    }

    public static func make(for url: URL?, trustFailureSeen: Bool = false) -> OriginDisplay? {
        guard let url, let scheme = url.scheme?.lowercased() else { return nil }

        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.user = nil
        components?.password = nil

        // `host(percentEncoded: false)` returns the IDNA ASCII ("xn--") form, and IPv6 literals
        // without brackets. URLComponents traps on an unbracketed IPv6 host, so bracket it.
        var rawHost = (url.host(percentEncoded: false) ?? "").lowercased()
        // A host that is not printable ASCII after decoding (e.g. a percent-encoded bidi override
        // that IDNA rejected) is shown percent-encoded, so no invisible or reordering character
        // can reach the address bar.
        if !rawHost.unicodeScalars.allSatisfy({ $0.isASCII && $0.value >= 0x21 && $0.value < 0x7F }) {
            rawHost = (url.host(percentEncoded: true) ?? "").lowercased()
        }
        let host = rawHost.contains(":") && !rawHost.hasPrefix("[") ? "[\(rawHost)]" : rawHost
        // Rewrite the host only for internationalised names. Their punycode form is letters, digits,
        // hyphens and dots, which the setter always accepts; every other host is left as parsed.
        let isPunycodeName = host.split(separator: ".").contains { $0.hasPrefix("xn--") }
            && host.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == ".") }
        if isPunycodeName, components?.percentEncodedHost != host {
            components?.percentEncodedHost = host
        }
        let editable = components?.string ?? url.absoluteString

        let isInternationalized = host.split(separator: ".").contains { $0.hasPrefix("xn--") }
        let defaultPort = scheme == "https" ? 443 : (scheme == "http" ? 80 : nil)
        let port = (url.port != nil && url.port != defaultPort) ? url.port : nil

        let security: Security
        switch scheme {
        case "https": security = trustFailureSeen ? .notSecure : .secure
        case "http": security = .notSecure
        default: security = .neutral
        }

        return OriginDisplay(
            scheme: scheme, host: host, port: port,
            isInternationalized: isInternationalized, security: security, editableText: editable
        )
    }
}
