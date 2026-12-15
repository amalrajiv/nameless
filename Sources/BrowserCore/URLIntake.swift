public import Foundation
import Diagnostics

/// Validates URLs typed by the user or received from other apps, and holds them until the
/// Network Guardian's gate opens (APP-04, APP-03).
///
/// Typing produces no network request: there are no search suggestions. Words that are not an address
/// go to the chosen search engine, and only when the user presses Return (`interpretTyped`).
public enum URLIntake {
    public enum Rejection: Int, Sendable, Hashable, Error {
        case empty = 1
        case unsupportedScheme = 2
        case missingHost = 3
        case containsUserInfo = 4
        case tooLong = 5
        case malformed = 6
        case localNetworkHost = 7
        case searchIsOff = 8
    }

    public static let maxLength = 8_192

    /// Parses address-bar text. A bare host such as `example.com` becomes `https://example.com`.
    /// Only `http` and `https` are accepted; `http` is later upgraded by the HTTPS-only policy.
    public static func parseTyped(_ text: String) -> Result<URL, Rejection> {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failure(.empty) }
        guard trimmed.utf8.count <= maxLength else { return .failure(.tooLong) }
        guard !trimmed.contains(where: { $0.isWhitespace }) else { return .failure(.malformed) }

        let hasScheme = trimmed.range(of: "^[A-Za-z][A-Za-z0-9+.-]*:", options: .regularExpression) != nil
        // "example.com:8080" looks like scheme "example.com"; treat a dotted "scheme" as a host.
        let looksLikeHostWithPort = trimmed.range(of: "^[A-Za-z0-9.-]+\\.[A-Za-z]{2,}:[0-9]+", options: .regularExpression) != nil
        let candidate = (hasScheme && !looksLikeHostWithPort) ? trimmed : "https://" + trimmed
        return validate(candidate)
    }

    /// Validates a URL string received from the system (`open -a Nameless <url>`).
    /// Never adds a scheme: anything that is not explicit `http`/`https` is rejected.
    public static func parseExternal(_ string: String) -> Result<URL, Rejection> {
        guard string.utf8.count <= maxLength else { return .failure(.tooLong) }
        return validate(string)
    }

    static func validate(_ string: String) -> Result<URL, Rejection> {
        guard let components = URLComponents(string: string), let scheme = components.scheme?.lowercased() else {
            return .failure(.malformed)
        }
        guard scheme == "http" || scheme == "https" else { return .failure(.unsupportedScheme) }
        guard let host = components.host, !host.isEmpty else { return .failure(.missingHost) }
        guard components.user == nil, components.password == nil else { return .failure(.containsUserInfo) }
        guard !HostClassifier.classify(host).isLocal else { return .failure(.localNetworkHost) }
        guard let url = components.url else { return .failure(.malformed) }
        return .success(url)
    }
}

/// URLs waiting for the gate. Owned by the app's Guardian coordinator; drained only after the
/// Guardian reports `.protected`. Bounded so a flood of open-URL events cannot grow memory.
public struct PendingURLQueue: Sendable {
    public static let capacity = 16
    public private(set) var urls: [URL] = []

    public init() {}

    public mutating func enqueue(_ url: URL) {
        guard urls.count < Self.capacity else { return }
        urls.append(url)
        SecurityLog.record(.urlQueued)
    }

    /// Returns and clears the queue. Call only while the gate is open.
    public mutating func drain(gateOpen: Bool) -> [URL] {
        guard gateOpen else { return [] }
        defer { urls.removeAll() }
        return urls
    }

    public mutating func clear() { urls.removeAll() }
}

/// Links other apps sent, waiting for the user to open or ignore each one (APP-04, D-040). Any program
/// on the Mac can make the default browser open an address, so none loads without the user's click.
/// In memory only; gone with New Session or quit.
public struct IncomingLinks: Sendable {
    public private(set) var waiting: [URL] = []

    public init() {}

    /// Accepts a link only if it is a plain web address (`URLIntake.parseExternal`); the same address
    /// twice is one card. Returns why a link was refused.
    @discardableResult
    public mutating func receive(_ url: URL) -> URLIntake.Rejection? {
        switch URLIntake.parseExternal(url.absoluteString) {
        case .failure(let rejection):
            return rejection
        case .success(var accepted):
            accepted = LinkCleaner.clean(accepted) ?? accepted // what the card shows is what will load
            if !waiting.contains(accepted), waiting.count < PendingURLQueue.capacity { waiting.append(accepted) }
            return nil
        }
    }

    public mutating func remove(_ url: URL) { waiting.removeAll { $0 == url } }
    public mutating func clear() { waiting = [] }
}
