public import Foundation

/// Pure navigation decisions, independent of WebKit so they can be tested exhaustively.
/// The WebKit delegate translates a `WKNavigationAction` into a `NavigationRequest` and applies the result.
public struct NavigationRequest: Sendable, Hashable {
    public let url: URL
    public let isMainFrame: Bool
    /// The user clicked this link or form button, or typed the address. Not a script's click.
    public let isUserInitiated: Bool

    public init(url: URL, isMainFrame: Bool, isUserInitiated: Bool) {
        self.url = url
        self.isMainFrame = isMainFrame
        self.isUserInitiated = isUserInitiated
    }
}

public enum NavigationBlockReason: Int, Sendable, Hashable {
    case gateClosed = 1
    case capsuleNotActive = 2
    case disallowedScheme = 3          // file:, top-level data:/javascript:, etc.
    case localNetworkHost = 4          // CS-03
    case onionOutsideTorMode = 5       // TOR-04
    case missingHost = 6
    case userInfoInURL = 7             // UI-01: userinfo is a phishing aid; refuse rather than strip silently
    case externalSchemeWithoutGesture = 8
    case webDisabled = 9                // offline harness only: this build cannot open the web
}

public enum NavigationDecision: Sendable, Hashable {
    case allow
    case block(NavigationBlockReason)
    /// A non-web scheme (e.g. `mailto:`) asked to launch another app. The UI must show a prompt
    /// naming the scheme and target app before anything is launched (PD-05).
    case confirmExternalScheme(String)
}

/// Which schemes a tab may load. Production allows the web and no test scheme.
/// The offline harness (DEBUG only) allows its own scheme and refuses the web entirely, so a
/// harness bug cannot reach the network even before the OS sandbox (no `network.client`) stops it.
public struct NavigationScope: Sendable, Hashable {
    /// A custom scheme served from app resources by a `WKURLSchemeHandler`, or `nil`.
    public let testScheme: String?
    public let allowsWeb: Bool

    public static let production = NavigationScope(testScheme: nil, allowsWeb: true)

    public static func offlineHarness(scheme: String) -> NavigationScope {
        NavigationScope(testScheme: scheme.lowercased(), allowsWeb: false)
    }

    init(testScheme: String?, allowsWeb: Bool) {
        self.testScheme = testScheme
        self.allowsWeb = allowsWeb
    }
}

public enum NavigationPolicy {
    /// Schemes that may load in a subframe without network access.
    static let localSubframeSchemes: Set<String> = ["about", "blob", "data"]
    /// Schemes that are never handed to another app.
    static let neverExternal: Set<String> = ["file", "javascript", "data", "blob", "about", "ftp", "view-source", "x-apple-data-detectors"]

    public static func decide(
        _ request: NavigationRequest,
        gateOpen: Bool,
        capsuleActive: Bool,
        scope: NavigationScope = .production
    ) -> NavigationDecision {
        // Fail closed first: nothing loads unless both the gate and the capsule allow it.
        guard gateOpen else { return .block(.gateClosed) }
        guard capsuleActive else { return .block(.capsuleNotActive) }

        let scheme = request.url.scheme?.lowercased() ?? ""
        if let testScheme = scope.testScheme, scheme == testScheme { return .allow }

        switch scheme {
        case "http", "https", "ws", "wss":
            // Specific refusals (local network, onion, userinfo) first, so they are reported as such.
            let web = decideWeb(request)
            guard web == .allow else { return web }
            return scope.allowsWeb ? .allow : .block(.webDisabled)
        case "about":
            // about:blank and about:srcdoc are needed for frames and new windows; nothing else.
            let spec = request.url.absoluteString.lowercased()
            let allowed = spec == "about:blank" || spec == "about:srcdoc"
            return allowed ? .allow : .block(.disallowedScheme)
        case "blob", "data":
            // Top-level data: is a phishing vector (PD-05); blob:/data: subframes stay in-page.
            return request.isMainFrame ? .block(.disallowedScheme) : .allow
        case "javascript", "file", "":
            return .block(.disallowedScheme)
        default:
            guard !neverExternal.contains(scheme) else { return .block(.disallowedScheme) }
            guard request.isMainFrame, request.isUserInitiated else { return .block(.externalSchemeWithoutGesture) }
            return .confirmExternalScheme(scheme)
        }
    }

    static func decideWeb(_ request: NavigationRequest) -> NavigationDecision {
        let components = URLComponents(url: request.url, resolvingAgainstBaseURL: false)
        guard let host = components?.host, !host.isEmpty else { return .block(.missingHost) }
        if components?.user != nil || components?.password != nil { return .block(.userInfoInURL) }

        let lowered = host.lowercased()
        if lowered == "onion" || lowered.hasSuffix(".onion") || lowered.hasSuffix(".onion.") {
            return .block(.onionOutsideTorMode)
        }
        if HostClassifier.classify(host).isLocal { return .block(.localNetworkHost) }
        return .allow
    }
}
