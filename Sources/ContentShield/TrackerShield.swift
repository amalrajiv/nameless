public import Foundation
public import Observation
public import WebKit
import NamelessWGFFI

/// A public blocking list. Fetched while Nameless runs, never part of the app (CS-02, licences).
public struct FilterSource: Sendable, Hashable, Identifiable {
    public let name: String
    public let url: URL
    public let authors: String
    public let licence: String
    /// What its `! Title:` line must say, so that an error page or another file is not taken for it.
    let title: String
    let minimumLines: Int

    public var id: URL { url }

    public static let all = [
        FilterSource(name: "EasyList (ads)", url: URL(string: "https://easylist.to/easylist/easylist.txt")!,
                     authors: "The EasyList authors (https://easylist.to/)", licence: "GPL-3.0 or CC BY-SA 3.0", title: "EasyList", minimumLines: 20_000),
        FilterSource(name: "EasyPrivacy (trackers)", url: URL(string: "https://easylist.to/easylist/easyprivacy.txt")!,
                     authors: "The EasyList authors (https://easylist.to/)", licence: "GPL-3.0 or CC BY-SA 3.0", title: "EasyPrivacy", minimumLines: 10_000),
    ]

    func accepts(_ text: String) -> Bool {
        guard text.hasPrefix("[Adblock") else { return false }
        let head = text.prefix(4000).split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        return head.contains("! Title: \(title)") && text.utf8.lazy.filter { $0 == UInt8(ascii: "\n") }.count >= minimumLines
    }
}

/// Ad and tracker blocking (CS-01, CS-02, D-034): fetches the lists through the verified tunnel,
/// turns them into WebKit rules, and swaps them in only when all of it worked.
///
/// WebKit does the blocking and does not say what it blocked, so there is no counter.
@MainActor
@Observable
public final class TrackerShield {
    public enum Problem: Sendable, Hashable {
        /// The lists could not be fetched.
        case notFetched
        /// Something arrived that is not the list, or most of it is missing.
        case notAList
        /// WebKit did not accept the rules.
        case notCompiled
    }

    struct Saved: Codable, Equatable {
        var identifiers: [String]
        var filters: Int
        var updated: Date
        var converter: Int
    }

    /// Raised when `filters.rs` changes, so that lists made by an older version are made again.
    static let converter = 1
    nonisolated static let maxBytes = 12_000_000
    nonisolated static let maxRules = 150_000
    static let interval: TimeInterval = 24 * 60 * 60
    private static let key = "nameless.filters.v1"

    public private(set) var ruleLists: [WKContentRuleList] = []
    public private(set) var updated: Date?
    /// Filter lines in use.
    public private(set) var filters = 0
    public private(set) var problem: Problem?
    public private(set) var isUpdating = false
    public var isReady: Bool { !ruleLists.isEmpty }
    /// Called when other rules are in use.
    @ObservationIgnored public var onChange: () -> Void = {}

    @ObservationIgnored private let sources: [FilterSource]
    @ObservationIgnored private let fetch: @Sendable (URL) async throws -> Data
    @ObservationIgnored private let store: WKContentRuleListStore
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var lastAttempt: Date?

    /// - Parameter fetch: gets a list through the tunnel, or throws.
    public init(sources: [FilterSource] = FilterSource.all, store: WKContentRuleListStore? = nil, defaults: UserDefaults = .standard,
                fetch: @escaping @Sendable (URL) async throws -> Data) {
        self.sources = sources
        self.store = store ?? .default()
        self.defaults = defaults
        self.fetch = fetch
    }

    /// Takes the rules of the last update from disk, so that blocking works from the first page.
    public func load() async {
        guard let saved = saved(), saved.converter == Self.converter, !saved.identifiers.isEmpty else { return }
        var lists: [WKContentRuleList] = []
        for identifier in saved.identifiers {
            guard let list = try? await store.contentRuleList(forIdentifier: identifier) else { return }
            lists.append(list)
        }
        (ruleLists, filters, updated) = (lists, saved.filters, saved.updated)
        onChange()
    }

    public func isDue(at now: Date = .now) -> Bool {
        // After a failure, not again for a while.
        if let lastAttempt, now.timeIntervalSince(lastAttempt) < (problem == nil ? 60 : 15 * 60) { return false }
        guard isReady, let updated else { return true }
        return now.timeIntervalSince(updated) >= Self.interval || updated > now
    }

    /// Fetches and compiles. Whatever goes wrong, the rules in use stay.
    public func update(now: Date = .now) async {
        guard !isUpdating else { return }
        isUpdating = true
        lastAttempt = now
        defer { isUpdating = false }

        var texts: [String] = []
        for source in sources {
            guard let data = try? await fetch(source.url) else { problem = .notFetched; return }
            guard data.count <= Self.maxBytes, let text = String(data: data, encoding: .utf8), source.accepts(text) else { problem = .notAList; return }
            texts.append(text)
        }
        let joined = texts.joined(separator: "\n")
        guard let converted = await Task.detached(priority: .utility, operation: { FilterConverter.convert(joined, maxRules: Self.maxRules) }).value,
              // A list that lost half its rules overnight is more likely broken than finished.
              converted.used * 2 >= filters else { problem = .notAList; return }

        let generation = String(Int(now.timeIntervalSince1970), radix: 36)
        var compiled: [WKContentRuleList] = []
        for (index, json) in converted.lists.enumerated() {
            guard let list = await RuleCompiler(store: store).compile(json, identifier: "nameless.filters.\(generation).\(index)") else {
                for list in compiled { try? await store.removeContentRuleList(forIdentifier: list.identifier) }
                problem = .notCompiled
                return
            }
            compiled.append(list)
        }
        let old = saved()?.identifiers ?? []
        (ruleLists, filters, updated, problem) = (compiled, converted.used, now, nil)
        save(Saved(identifiers: compiled.map(\.identifier), filters: filters, updated: now, converter: Self.converter))
        onChange()
        for identifier in old where !compiled.contains(where: { $0.identifier == identifier }) {
            try? await store.removeContentRuleList(forIdentifier: identifier)
        }
    }

    private func saved() -> Saved? { defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(Saved.self, from: $0) } }
    private func save(_ value: Saved) { defaults.set(try? JSONEncoder().encode(value), forKey: Self.key) }
}

enum FilterConverter {
    struct Converted: Decodable, Sendable {
        let lists: [String]
        let used: Int
        let skipped: Int
    }

    /// EasyList text to WebKit rule lists, in Rust (`Engine/nameless-wg-ffi/src/filters.rs`).
    static func convert(_ text: String, maxRules: Int) -> Converted? {
        var length = 0
        let bytes = Array(text.utf8)
        guard let json = nwg_filters_convert(bytes, bytes.count, maxRules, &length) else { return nil }
        defer { nwg_filters_free(json, length) }
        return try? JSONDecoder().decode(Converted.self, from: Data(bytes: json, count: length))
    }
}

/// Compiles a rule list. WebKit refuses a whole list for one rule it does not like, so the rules at
/// fault are looked for by halves and left out, up to a limit.
@MainActor
struct RuleCompiler {
    let store: WKContentRuleListStore
    static let maxDropped = 20

    func compile(_ json: String, identifier: String) async -> WKContentRuleList? {
        if let list = try? await store.compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: json) { return list }
        guard var rules = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]] else { return nil }
        for _ in 0..<Self.maxDropped {
            guard let bad = await firstBad(in: rules) else { return nil }
            rules.remove(at: bad)
            if !rules.isEmpty, let text = Self.text(rules), let list = try? await store.compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: text) { return list }
        }
        return nil
    }

    private func firstBad(in rules: [[String: Any]]) async -> Int? {
        var range = 0..<rules.count
        guard await !isFine(rules[range]) else { return nil }
        while range.count > 1 {
            let middle = range.lowerBound + range.count / 2
            range = await isFine(rules[range.lowerBound..<middle]) ? middle..<range.upperBound : range.lowerBound..<middle
        }
        return range.lowerBound
    }

    private func isFine(_ rules: ArraySlice<[String: Any]>) async -> Bool {
        guard let text = Self.text(Array(rules)) else { return false }
        let trial = "nameless.trial"
        guard (try? await store.compileContentRuleList(forIdentifier: trial, encodedContentRuleList: text)) != nil else { return false }
        try? await store.removeContentRuleList(forIdentifier: trial)
        return true
    }

    private static func text(_ rules: [[String: Any]]) -> String? {
        (try? JSONSerialization.data(withJSONObject: rules)).map { String(decoding: $0, as: UTF8.self) }
    }
}

/// Fetches a list: HTTPS only, no cookies, no cache, nothing that tells one Nameless from another.
public struct ListFetcher: Sendable {
    enum Failure: Error { case refused, tooLarge }
    private let configuration: @Sendable () async -> URLSessionConfiguration?

    /// - Parameter configuration: an ephemeral one that goes through the tunnel, or `nil` when there is none.
    public init(configuration: @escaping @Sendable () async -> URLSessionConfiguration?) { self.configuration = configuration }

    public func fetch(_ url: URL) async throws -> Data {
        guard url.scheme == "https", let configuration = await configuration() else { throw Failure.refused }
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.tlsMinimumSupportedProtocolVersion = .TLSv12
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 180
        // URLSession would name Nameless, the macOS version and the user's language.
        configuration.httpAdditionalHeaders = ["User-Agent": "Mozilla/5.0", "Accept-Language": "en", "Accept": "text/plain"]
        let receiver = Receiver(host: url.host())
        let session = URLSession(configuration: configuration, delegate: receiver, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        return try await withCheckedThrowingContinuation { continuation in
            receiver.start(session.dataTask(with: URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData)), continuation)
        }
    }

    /// Stops as soon as there is too much, and follows redirects only within the same HTTPS host.
    /// URLSession calls it on one queue.
    private final class Receiver: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let host: String?
        private var data = Data()
        private var continuation: CheckedContinuation<Data, any Error>?

        init(host: String?) { self.host = host }

        func start(_ task: URLSessionDataTask, _ continuation: CheckedContinuation<Data, any Error>) {
            self.continuation = continuation
            task.resume()
        }

        private func finish(_ result: Result<Data, any Error>) {
            continuation?.resume(with: result)
            continuation = nil
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse) async -> URLSession.ResponseDisposition {
            (response as? HTTPURLResponse)?.statusCode == 200 && response.expectedContentLength <= TrackerShield.maxBytes ? .allow : .cancel
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            self.data.append(data)
            if self.data.count > TrackerShield.maxBytes { dataTask.cancel(); finish(.failure(Failure.tooLarge)) }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
            finish(error.map { .failure($0) } ?? .success(data))
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest) async -> URLRequest? {
            request.url?.scheme == "https" && request.url?.host() == host ? request : nil
        }
    }
}

/// Sites where the user switched blocking off. Until New Session or quit; never saved (CS-01).
@MainActor
@Observable
public final class SiteExceptions {
    public private(set) var sites: Set<String> = []

    public init() {}

    /// What the switch applies to: the host without `www.`, and everything below it.
    public static func site(of url: URL?) -> String? {
        guard let host = url?.host(percentEncoded: false)?.lowercased(), !host.isEmpty else { return nil }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    public func contains(_ url: URL?) -> Bool {
        guard let site = Self.site(of: url) else { return false }
        return sites.contains { site == $0 || site.hasSuffix("." + $0) }
    }

    public func set(_ off: Bool, for url: URL?) {
        guard let site = Self.site(of: url) else { return }
        if off { sites.insert(site) } else { sites = sites.filter { site != $0 && !site.hasSuffix("." + $0) } }
    }

    public func clear() { sites = [] }

    /// Ends the exception for one site, as `set(false, for:)` would for an address there.
    public func remove(site: String) { sites.remove(site) }
}
