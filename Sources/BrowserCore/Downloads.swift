public import Foundation
public import Observation
public import WebKit
public import DownloadProtection
import Diagnostics
import UniformTypeIdentifiers

/// A download waiting for the user (PD-02). Nothing is written anywhere until it is confirmed and a
/// destination is chosen.
public struct DownloadPrompt: Identifiable, Sendable, Hashable {
    public let id: UUID
    /// Cleaned-up name (PD-04): no path separators, hidden or direction-changing characters.
    public let filename: String
    /// The server's name had characters that were removed.
    public let filenameWasCleaned: Bool
    /// Host the file comes from, in display form.
    public let source: String
    /// The page that asked, when it is on another host.
    public let page: String?
    /// Plain-language type from the name and the server, e.g. "PDF document". A claim, not a check:
    /// the content is checked once it is here.
    public let claimedType: String
    /// Bytes, when the server says.
    public let size: Int64?
    /// The type can run software, or can contain something that does.
    public let isDangerous: Bool
    public let hasMultipleExtensions: Bool
}

/// Why a finished file is held back until the user decides (PD-04).
public enum DownloadWarning: Sendable, Hashable {
    /// The content can run software although nothing about the name said so.
    case containsSoftware
    /// The content is a different kind of file than the name says.
    case notWhatItSays
}

/// One download: WebKit's delegate for it, and what the downloads list shows.
///
/// The file is written to a private folder in Nameless's container first. Only after it is complete,
/// marked with quarantine and checked does it move to the place the user chose, so a cancelled,
/// refused or unmarked file never appears there. Nameless never opens, previews or unpacks it.
@MainActor
@Observable
public final class DownloadItem: NSObject, Identifiable {
    public let id = UUID()
    public private(set) var state: DownloadState = .proposed
    public private(set) var filename = ""
    public private(set) var receivedBytes: Int64 = 0
    /// 0 while unknown.
    public private(set) var totalBytes: Int64 = 0
    public private(set) var warning: DownloadWarning?
    /// Why it ended, when it did not finish.
    public private(set) var problem: String?
    /// Where the finished file is.
    public private(set) var destination: URL?

    @ObservationIgnored let capsuleID: UUID
    @ObservationIgnored private var download: WKDownload
    @ObservationIgnored private let staging: URL
    @ObservationIgnored private let vet: (URL?) -> Bool
    @ObservationIgnored private let respond: (URLAuthenticationChallenge) -> URLSession.AuthChallengeDisposition
    @ObservationIgnored private let ask: (DownloadItem, URLResponse, String) async -> URL?
    @ObservationIgnored private let fetch: (URLRequest) async -> WKDownload?
    /// What the user was asked about.
    @ObservationIgnored private var offer: Offer?
    /// The connection ended while the question was up.
    @ObservationIgnored private var lostWhileAsking = false
    @ObservationIgnored private var fetchedAgain = false
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []
    @ObservationIgnored var onAttention: () -> Void = {}

    /// - Parameters:
    ///   - vet: may this address be fetched (gate open, HTTPS, not a local address)? Asked for the
    ///     response and every redirect.
    ///   - ask: shows the confirmation; returns the destination the user chose, or `nil`.
    ///   - fetch: starts the same download again (see `fetchAgain`).
    init(_ download: WKDownload, capsuleID: UUID, stagingRoot: URL, vet: @escaping (URL?) -> Bool,
         respond: @escaping (URLAuthenticationChallenge) -> URLSession.AuthChallengeDisposition,
         ask: @escaping (DownloadItem, URLResponse, String) async -> URL?,
         fetch: @escaping (URLRequest) async -> WKDownload? = { _ in nil }) {
        self.download = download
        self.capsuleID = capsuleID
        self.vet = vet
        self.respond = respond
        self.ask = ask
        self.fetch = fetch
        // A random name: the real one is never written to the holding folder.
        staging = stagingRoot.appendingPathComponent(UUID().uuidString)
        super.init()
        download.delegate = self
    }

    private func move(to next: DownloadState) -> Bool {
        guard state.canTransition(to: next) else { return false }
        state = next
        return true
    }

    /// Stops it and removes what arrived. Does nothing once it has ended or is complete.
    public func cancel(_ why: String = "Cancelled.") {
        guard [.proposed, .awaitingUserDecision, .downloading].contains(state) else { return }
        download.cancel { _ in }
        end(state == .downloading ? .cancelled : .refused, why)
    }

    private func end(_ next: DownloadState, _ why: String) {
        guard move(to: next) else { return }
        problem = why
        warning = nil
        observations = []
        try? FileManager.default.removeItem(at: staging)
        SecurityLog.record(.downloadEnded, code: next == .cancelled ? 1 : 2)
    }

    /// Ends it for a reason the user did not choose, and shows it: they believe the file was saved.
    private func fail(_ why: String) {
        end(state == .downloading || state == .quarantined ? .cancelled : .refused, why)
        onAttention()
    }

    // MARK: Fetching again

    private struct Offer: Equatable {
        let host: String?, filename: String, type: String?
        init(_ response: URLResponse, _ filename: String) {
            (host, self.filename, type) = (response.url?.host(), filename, response.mimeType)
        }
    }

    /// A plain request can be repeated. A form post or a file the page made cannot.
    private var canFetchAgain: Bool {
        guard !fetchedAgain, let request = download.originalRequest, request.httpMethod ?? "GET" == "GET" else { return false }
        return ["https", "http"].contains(request.url?.scheme?.lowercased() ?? "")
    }

    /// WebKit keeps the answer waiting while the user decides, but not for long: the request times out
    /// after 60 s, and a site may hang up sooner. Nothing may be written before the user agrees
    /// (PD-02), so after a late yes the file is fetched again, once. It has to be the same offer.
    private func fetchAgain() async {
        guard canFetchAgain, let request = download.originalRequest else {
            return fail("Not saved: the site stopped waiting for your answer. Click the link on the page again and answer within a minute.")
        }
        fetchedAgain = true
        download.delegate = nil
        observations = []
        try? FileManager.default.removeItem(at: staging)
        guard let next = await fetch(request) else { return fail("Not saved: the connection was lost.") }
        // The tunnel may have closed, or the user cancelled, meanwhile.
        guard state == .downloading else { next.cancel { _ in }; return }
        download = next
        next.delegate = self
        observeProgress()
    }

    // MARK: After the transfer

    private func finished() async {
        observations = []
        guard move(to: .quarantined), let destination else { return }
        let staging = self.staging, name = destination.lastPathComponent
        let check = await Task.detached { FinishedFile.check(staging, named: name) }.value
        switch check {
        case .unmarked:
            // Without quarantine macOS would not check the file on first open (PD-03).
            fail("macOS did not mark the file as downloaded, so it would not be checked before opening. It was deleted.")
        case .marked(let assessment):
            if let found = DownloadWarning(before: FileTypePolicy.assess(sanitizedFilename: name, header: Data()), after: assessment) {
                warning = found
                onAttention()
            } else {
                await export()
            }
        }
    }

    /// The user's answer to `warning`: move the file to the chosen place, or delete it.
    public func resolveWarning(keep: Bool) async {
        guard warning != nil, state == .quarantined else { return }
        warning = nil
        if keep { await export() } else { end(.refused, "Deleted.") }
    }

    private func export() async {
        guard let destination else { return }
        let staging = self.staging
        let moved = await Task.detached { FinishedFile.move(staging, to: destination) }.value
        guard moved else {
            return fail("The file could not be saved there. Check that the folder still exists and has space.")
        }
        _ = move(to: .exported)
        SecurityLog.record(.downloadEnded, code: 0)
    }
}

extension DownloadWarning {
    /// What the content revealed that the name (already shown with its own warning) did not.
    init?(before: FileTypePolicy.Assessment, after: FileTypePolicy.Assessment) {
        if after.extensionMismatch {
            self = after.risk == .dangerous ? .containsSoftware : .notWhatItSays
        } else if after.risk > before.risk {
            self = .containsSoftware
        } else {
            return nil
        }
    }
}

extension DownloadItem: WKDownloadDelegate {
    public func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String) async -> URL? {
        guard download === self.download else { return nil }
        guard vet(response.url) else { end(state == .downloading ? .cancelled : .refused, "Refused: the address is not allowed."); return nil }
        if fetchedAgain {
            guard state == .downloading else { return nil }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 200
            guard (200..<300).contains(status), Offer(response, suggestedFilename) == offer else {
                fail("Not saved: the site stopped waiting for your answer, and then sent something else. Click the link on the page again.")
                return nil
            }
            return staging
        }
        guard move(to: .awaitingUserDecision) else { return nil }
        offer = Offer(response, suggestedFilename)
        totalBytes = max(0, response.expectedContentLength)
        guard let chosen = await ask(self, response, suggestedFilename) else {
            end(.refused, "Not saved.")
            return nil
        }
        // The gate may have closed, or the tab may be gone, while the question was up.
        guard vet(response.url), move(to: .downloading) else { end(.refused, "Not saved."); return nil }
        filename = chosen.lastPathComponent
        destination = chosen
        SecurityLog.record(.downloadConfirmed)
        if lostWhileAsking {
            Task { await fetchAgain() }
            return nil
        }
        observeProgress()
        return staging
    }

    public func download(_ download: WKDownload, decidedPolicyForHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest) async -> WKDownload.RedirectPolicy {
        vet(request.url) ? .allow : .cancel
    }

    public func download(_ download: WKDownload, respondTo challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        (respond(challenge), nil)
    }

    public func downloadDidFinish(_ download: WKDownload) {
        guard download === self.download else { return }
        Task { await finished() }
    }

    public func download(_ download: WKDownload, didFailWithError error: any Error, resumeData: Data?) {
        // Resume data is not kept: it would name the address.
        guard download === self.download else { return }
        // The question stays up; the answer decides what happens next.
        if state == .awaitingUserDecision { lostWhileAsking = true; return }
        if NavigationFailure.classify(error as NSError, requestedHTTP: false, trustFailureSeen: false) == .insecureConnection {
            return fail("Stopped: the connection is not secure.")
        }
        // Often the first sign that the site hung up while the question was up.
        if state == .downloading, canFetchAgain { Task { await fetchAgain() }; return }
        if state == .downloading || state == .proposed { fail("Stopped: the download failed.") }
    }

    private func observeProgress() {
        let progress = download.progress
        observations = [
            progress.observe(\.completedUnitCount, options: [.initial, .new]) { [weak self] progress, _ in
                let received = progress.completedUnitCount, total = progress.totalUnitCount
                Task { @MainActor in
                    guard let self, self.state == .downloading else { return }
                    self.receivedBytes = received
                    if total > 0 { self.totalBytes = total }
                }
            },
        ]
    }
}

/// File work on a completed download, off the main actor.
enum FinishedFile {
    enum Check: Equatable { case unmarked, marked(FileTypePolicy.Assessment) }

    static let quarantine = "com.apple.quarantine"
    /// Where browsers record a file's address. Nameless keeps none (PD-03).
    static let whereFroms = "com.apple.metadata:kMDItemWhereFroms"

    static func check(_ file: URL, named name: String) -> Check {
        removexattr(file.path, whereFroms, XATTR_NOFOLLOW)
        guard has(quarantine, file), let handle = try? FileHandle(forReadingFrom: file) else { return .unmarked }
        defer { try? handle.close() }
        let header = (try? handle.read(upToCount: 64)) ?? Data()
        return .marked(FileTypePolicy.assess(sanitizedFilename: name, header: header))
    }

    /// Moves the file into place, replacing what is there (the save panel already asked about that).
    /// If the mark did not survive the move, the file is removed again.
    static func move(_ file: URL, to destination: URL) -> Bool {
        let files = FileManager.default
        do {
            if files.fileExists(atPath: destination.path) { try files.removeItem(at: destination) }
            try files.moveItem(at: file, to: destination)
        } catch {
            return false
        }
        guard has(quarantine, destination) else { try? files.removeItem(at: destination); return false }
        return true
    }

    static func has(_ attribute: String, _ file: URL) -> Bool {
        getxattr(file.path, attribute, nil, 0, 0, XATTR_NOFOLLOW) > 0
    }
}

/// Every download of this run of Nameless. In memory only: there is no download history.
@MainActor
@Observable
public final class DownloadCenter {
    public private(set) var items: [DownloadItem] = []
    /// Goes up when something needs the user: the list should show itself.
    public private(set) var attention = 0
    /// Why the last download was refused without asking, in words for the user.
    public private(set) var notice: String?

    @ObservationIgnored private let stagingRoot: URL

    public init(stagingRoot: URL = FileManager.default.temporaryDirectory.appendingPathComponent("Downloads in progress", isDirectory: true)) {
        self.stagingRoot = stagingRoot
        // Left over only if Nameless was killed during a download.
        try? FileManager.default.removeItem(at: stagingRoot)
    }

    func add(_ download: WKDownload, capsuleID: UUID, vet: @escaping (URL?) -> Bool,
             respond: @escaping (URLAuthenticationChallenge) -> URLSession.AuthChallengeDisposition,
             ask: @escaping (DownloadItem, URLResponse, String) async -> URL?,
             fetch: @escaping (URLRequest) async -> WKDownload? = { _ in nil }) -> DownloadItem {
        try? FileManager.default.createDirectory(at: stagingRoot, withIntermediateDirectories: true)
        let item = DownloadItem(download, capsuleID: capsuleID, stagingRoot: stagingRoot, vet: vet, respond: respond, ask: ask, fetch: fetch)
        item.onAttention = { [weak self, weak item] in
            // It ended before there was a question, so it has no entry of its own in the list.
            if let item, item.destination == nil, let problem = item.problem { self?.notice = "A download did not start. \(problem)" }
            self?.attention += 1
        }
        notice = nil
        items.insert(item, at: 0)
        return item
    }

    func refused(_ refusal: DownloadPreconditions.Refusal) {
        SecurityLog.record(.downloadRefused, code: refusal.rawValue)
        switch refusal {
        case .gateClosed: return // the blocked screen says it already
        case .insecureScheme: notice = "A download was refused because it would not be encrypted."
        case .noUserGesture: notice = "A page tried to start a download by itself. Nameless refused it. Click the download link on the page to get the file."
        case .tooManyAutomaticDownloads: notice = "A page asked for several downloads at once. Nameless asks about one at a time and refused the rest."
        case .addressNotAllowed: notice = "A download was refused because of its address."
        }
        attention += 1
    }

    /// PD-02: a download ends with the tunnel, and with its tab.
    func cancelAll(of capsuleID: UUID, why: String) {
        for item in items where item.capsuleID == capsuleID { item.cancel(why) }
    }

    /// Entries worth showing: everything the user said yes to.
    public var visibleItems: [DownloadItem] { items.filter { $0.destination != nil } }
    public var activeCount: Int { items.filter { $0.state == .downloading }.count }

    /// Forgets finished entries (not the files). Running ones stay.
    public func clear() {
        items.removeAll { $0.state.isTerminal }
        notice = nil
    }

    /// New Session: stop everything and forget it all.
    public func wipe() {
        for item in items { item.cancel("Cancelled.") }
        items = []
        notice = nil
        try? FileManager.default.removeItem(at: stagingRoot)
    }
}

extension DownloadPrompt {
    init(response: URLResponse, suggestedFilename: String, pageURL: URL?) {
        let clean = FilenameSanitizer.sanitize(suggestedFilename)
        let assessment = FileTypePolicy.assess(sanitizedFilename: clean.filename, header: Data())
        let scheme = response.url?.scheme?.lowercased()
        let page = OriginDisplay.make(for: pageURL)?.summary
        // blob: and data: files are made by the page itself.
        let source = scheme == "blob" || scheme == "data" ? page : OriginDisplay.make(for: response.url)?.summary
        let type = UTType(filenameExtension: (clean.filename as NSString).pathExtension).flatMap { $0.isDynamic ? nil : $0 }
            ?? response.mimeType.flatMap { UTType(mimeType: $0) }.flatMap { $0.isDynamic ? nil : $0 }
        self.init(
            id: UUID(), filename: clean.filename, filenameWasCleaned: clean.wasModified,
            source: source ?? "an unknown site", page: page == source ? nil : page,
            claimedType: type?.localizedDescription ?? "Unknown type",
            size: response.expectedContentLength > 0 ? response.expectedContentLength : nil,
            isDangerous: assessment.risk == .dangerous, hasMultipleExtensions: clean.hasMultipleExtensions
        )
    }
}
