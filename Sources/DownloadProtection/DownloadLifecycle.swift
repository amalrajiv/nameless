/// Download states (spec §17.4):
/// `proposed → awaitingUserDecision → downloading → quarantined → exported`.
/// No silent download and no automatic open; there is no "opened" state at all.
public enum DownloadState: String, Sendable, Hashable {
    case proposed
    case awaitingUserDecision
    case downloading
    case quarantined
    case exported
    /// The user declined, or policy refused it.
    case refused
    /// Cancelled mid-transfer, e.g. because the tunnel gate closed (PD-02).
    case cancelled

    public var isTerminal: Bool {
        switch self {
        case .exported, .refused, .cancelled: return true
        default: return false
        }
    }

    public func canTransition(to next: DownloadState) -> Bool {
        switch (self, next) {
        case (.proposed, .awaitingUserDecision),
             (.proposed, .refused),
             (.awaitingUserDecision, .downloading),
             (.awaitingUserDecision, .refused),
             (.downloading, .quarantined),
             (.downloading, .cancelled),
             (.quarantined, .exported),
             // Held back by a content warning and then deleted, or impossible to save.
             (.quarantined, .refused),
             (.quarantined, .cancelled):
            return true
        default:
            return false
        }
    }
}

/// Download policy inputs that do not depend on WebKit (PD-02).
public enum DownloadPreconditions {
    public enum Refusal: Int, Sendable, Hashable {
        case gateClosed = 1
        case insecureScheme = 2
        case noUserGesture = 3
        case tooManyAutomaticDownloads = 4
        /// The navigation policy refuses the address (local network, user info, ...).
        case addressNotAllowed = 5
    }

    /// Checks that must all pass before a confirmation is even shown.
    /// `scheme` is the download source's URL scheme; `blob` and `data` are judged by the page's
    /// own scheme, passed as `pageScheme`.
    public static func check(
        gateOpen: Bool,
        scheme: String,
        pageScheme: String,
        hadUserGesture: Bool,
        downloadsInCurrentGesture: Int,
        secureSchemes: Set<String> = ["https"]
    ) -> Refusal? {
        guard gateOpen else { return .gateClosed }
        let effective = (scheme == "blob" || scheme == "data") ? pageScheme : scheme
        guard secureSchemes.contains(effective.lowercased()) else { return .insecureScheme }
        guard hadUserGesture else { return .noUserGesture }
        guard downloadsInCurrentGesture == 0 else { return .tooManyAutomaticDownloads }
        return nil
    }
}
