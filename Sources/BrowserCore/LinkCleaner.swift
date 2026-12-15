public import Foundation

/// Removes tags that only exist to follow people from site to site (CS-07, D-042): ad-click IDs and
/// campaign tags. Applied to every top-level address before its request is sent.
///
/// The list is deliberately short: tags that are known to do nothing for the page itself, gathered from
/// Firefox's and Brave's query-stripping lists. A tag that might carry meaning (a search term, a page
/// number, a share ID some sites need) is left alone, because removing it would break the page.
public enum LinkCleaner {
    static let names: Set<String> = [
        // Ad-click IDs: Facebook, Google, Microsoft, X, TikTok, LinkedIn, Instagram, Yandex, Pinterest.
        "fbclid", "gclid", "gclsrc", "dclid", "gbraid", "wbraid", "msclkid", "twclid", "ttclid", "li_fat_id",
        "igshid", "igsh", "yclid", "ysclid", "epik",
        // Mail and marketing platforms: Mailchimp, Marketo, HubSpot, Olytics, Vero, Wicked Reports, Rebuy, MailerLite.
        "mc_eid", "mkt_tok", "_hsenc", "_hsmi", "__hssc", "__hstc", "__hsfp", "oly_anon_id", "oly_enc_id",
        "vero_id", "vero_conv", "wickedid", "rb_clickid", "ml_subscriber", "ml_subscriber_hash", "_openstat",
    ]

    /// `nil` when there is nothing to remove, so the address is used exactly as it was.
    public static func clean(_ url: URL) -> URL? {
        // Only addresses with a host; which schemes may load at all is NavigationPolicy's business.
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false), components.host?.isEmpty == false,
              let items = components.percentEncodedQueryItems, !items.isEmpty else { return nil }
        let kept = items.filter { !isTracking($0.name) }
        guard kept.count < items.count else { return nil }
        components.percentEncodedQueryItems = kept.isEmpty ? nil : kept
        return components.url
    }

    static func isTracking(_ name: String) -> Bool {
        let name = name.lowercased()
        return names.contains(name) || name.hasPrefix("utm_")
    }
}
