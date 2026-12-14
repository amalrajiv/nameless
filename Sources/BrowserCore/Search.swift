public import Foundation

/// Search engines for words typed in the address bar. Nothing is sent until the user presses Return:
/// there are no suggestions (APP-03). All of them say they do not keep a profile of who searches.
public enum SearchEngine: String, CaseIterable, Sendable, Identifiable {
    case duckDuckGo = "duckduckgo"
    case brave
    case startpage
    case mojeek

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .duckDuckGo: return "DuckDuckGo"
        case .brave: return "Brave Search"
        case .startpage: return "Startpage"
        case .mojeek: return "Mojeek"
        }
    }

    private var prefix: String {
        switch self {
        case .duckDuckGo: return "https://duckduckgo.com/?q="
        case .brave: return "https://search.brave.com/search?q="
        case .startpage: return "https://www.startpage.com/sp/search?query="
        case .mojeek: return "https://www.mojeek.com/search?q="
        }
    }

    /// Everything but letters, digits and `-._~` is escaped, so "C++" and "a&b" arrive as typed.
    public func url(for words: String) -> URL? {
        var unreserved = CharacterSet(charactersIn: "-._~")
        unreserved.insert(charactersIn: "a"..."z")
        unreserved.insert(charactersIn: "A"..."Z")
        unreserved.insert(charactersIn: "0"..."9")
        return words.addingPercentEncoding(withAllowedCharacters: unreserved).flatMap { URL(string: prefix + $0) }
    }
}

extension URLIntake {
    static let maxSearchLength = 1_000

    /// Address-bar text: an address if it is one, otherwise a search.
    ///
    /// Anything that looks like an address but is refused (a local address, a user name in it, another
    /// scheme) is never sent to the search engine: it can say something about the user's network or
    /// contain a password. Starting with `?` always searches.
    public static func interpretTyped(_ text: String, engine: SearchEngine?) -> Result<URL, Rejection> {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        func search(_ words: String) -> Result<URL, Rejection> {
            let words = words.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard !words.isEmpty else { return .failure(.empty) }
            guard words.count <= maxSearchLength else { return .failure(.tooLong) }
            guard let url = engine?.url(for: words) else { return .failure(.searchIsOff) }
            return .success(url)
        }
        if trimmed.hasPrefix("?") { return search(String(trimmed.dropFirst())) }

        let hasWebScheme = trimmed.range(of: "^https?://", options: [.regularExpression, .caseInsensitive]) != nil
        if !hasWebScheme, trimmed.contains(where: \.isWhitespace) { return search(trimmed) }

        let parsed = parseTyped(trimmed)
        guard case .failure(let rejection) = parsed, !hasWebScheme else { return parsed }
        switch rejection {
        case .localNetworkHost:
            // A single word, such as "weather". `localhost` and names with a dot stay refused.
            let isWord = !trimmed.contains { ".:/@[]".contains($0) } && trimmed.lowercased() != "localhost" && !trimmed.allSatisfy(\.isNumber)
            return isWord ? search(trimmed) : parsed
        case .malformed, .missingHost:
            return trimmed.contains(where: { ":/@".contains($0) }) ? parsed : search(trimmed)
        case .empty, .unsupportedScheme, .containsUserInfo, .tooLong, .searchIsOff:
            return parsed
        }
    }
}
