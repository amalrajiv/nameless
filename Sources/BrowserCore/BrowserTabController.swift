public import Foundation
public import WebKit
public import SessionIsolation
public import NetworkGuardian
import PermissionPolicy
import Diagnostics

/// One tab: a web view in a capsule, plus the WebKit delegates that apply Nameless policy.
///
/// Every callback here comes from WebKit's WebContent process, which is assumed compromised
/// (spec §6.2). Callbacks never change security settings; they only allow, deny or cancel.
@MainActor
public final class BrowserTabController: NSObject {
    public let capsule: Capsule
    public let webView: WKWebView
    private let latch: GateLatch
    private var permissions = PermissionPolicy()

    /// Committed top-level URL, for the address bar. Set only from committed navigations,
    /// never from page content (UI-01).
    public private(set) var committedURL: URL?
    public private(set) var isSuspended = false

    /// Called when a page asks to open a non-web scheme. The shell must show a confirmation naming
    /// the scheme and target app; until that UI exists, nothing is launched (PD-05).
    public var onExternalSchemeRequest: ((String) -> Void)?
    public var onStateChange: (() -> Void)?

    /// Creates the tab. Throws, creating nothing, unless the Network Guardian's gate is open.
    public init(capsule: Capsule, latch: GateLatch) throws {
        self.capsule = capsule
        self.latch = latch
        self.webView = try WebViewFactory.makeWebView(for: capsule)
        super.init()
        webView.navigationDelegate = self
        webView.uiDelegate = self
        capsule.onSuspend { [weak self] in self?.suspendContent() }
        capsule.onDestroy { [weak self] in self?.tearDown() }
    }

    /// Loads a URL from the address bar or the pending-URL queue, if policy allows it.
    @discardableResult
    public func load(_ url: URL) -> NavigationDecision {
        let decision = NavigationPolicy.decide(
            NavigationRequest(url: url, isMainFrame: true, isUserInitiated: true),
            gateOpen: latch.isOpen,
            capsuleActive: capsule.mayLoadContent
        )
        if case .allow = decision {
            webView.load(URLRequest(url: url))
        } else {
            SecurityLog.record(.navigationBlocked)
        }
        return decision
    }

    /// Tunnel loss: stop everything and hide content (NET-02: target within 500 ms).
    func suspendContent() {
        isSuspended = true
        webView.stopLoading()
        webView.pauseAllMediaPlayback()
        webView.setAllMediaPlaybackSuspended(true)
        webView.closeAllMediaPresentations {}
        webView.isHidden = true
        onStateChange?()
    }

    /// Resumes after the capsule has been re-activated with a fresh pass.
    public func resumeIfAllowed() -> Bool {
        guard capsule.mayLoadContent else { return false }
        isSuspended = false
        webView.setAllMediaPlaybackSuspended(false)
        webView.isHidden = false
        onStateChange?()
        return true
    }

    func tearDown() {
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.removeFromSuperview()
        permissions.clearAll()
        committedURL = nil
        onStateChange?()
    }

    private var mayProceed: Bool { latch.isOpen && capsule.mayLoadContent }

    private func topLevelOrigin() -> SecurityOriginKey? {
        guard let url = webView.url, let scheme = url.scheme, let host = url.host() else { return nil }
        return SecurityOriginKey(scheme: scheme, host: host, port: url.port ?? Self.defaultPort(for: scheme))
    }

    private static func originKey(_ origin: WKSecurityOrigin) -> SecurityOriginKey {
        let port = origin.port == 0 ? defaultPort(for: origin.protocol) : origin.port
        return SecurityOriginKey(scheme: origin.protocol, host: origin.host, port: port)
    }

    private static func defaultPort(for scheme: String) -> Int {
        switch scheme.lowercased() {
        case "https", "wss": return 443
        case "http", "ws": return 80
        default: return 0
        }
    }

    private func decidePermission(_ capability: Capability, origin: WKSecurityOrigin) -> WKPermissionDecision {
        guard mayProceed, let top = topLevelOrigin() else {
            SecurityLog.record(.permissionDenied, code: 0)
            return .deny
        }
        let request = PermissionRequest(
            capsuleID: capsule.id, capability: capability,
            topLevelOrigin: top, requestingOrigin: Self.originKey(origin)
        )
        switch permissions.decide(request, now: .now) {
        case .grant:
            return .grant
        case .deny(let reason):
            SecurityLog.record(.permissionDenied, code: reason.rawValue)
            return .deny
        case .prompt:
            // D-007: the native prompt is not built yet, so a prompt resolves to deny.
            SecurityLog.record(.permissionDenied, code: 99)
            return .deny
        }
    }
}

// MARK: - WKNavigationDelegate

extension BrowserTabController: WKNavigationDelegate {
    public func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        preferences: WKWebpagePreferences
    ) async -> (WKNavigationActionPolicy, WKWebpagePreferences) {
        // D-008: downloads are refused until the confirmation flow (PD-02) exists.
        if navigationAction.shouldPerformDownload {
            SecurityLog.record(.downloadRefused, code: 1)
            return (.cancel, preferences)
        }
        guard let url = navigationAction.request.url else { return (.cancel, preferences) }

        let request = NavigationRequest(
            url: url,
            isMainFrame: navigationAction.targetFrame?.isMainFrame ?? true,
            isUserInitiated: navigationAction.navigationType == .linkActivated || navigationAction.navigationType == .formSubmitted
        )
        let decision = NavigationPolicy.decide(request, gateOpen: latch.isOpen, capsuleActive: capsule.mayLoadContent)

        switch decision {
        case .allow:
            // Re-assert the hardened engine for every navigation (ISO-03, TLS-01).
            preferences.securityRestrictionMode = .lockdown
            preferences.preferredHTTPSNavigationPolicy = .errorOnFailure
            return (.allow, preferences)
        case .block(let reason):
            SecurityLog.record(reason == .gateClosed || reason == .capsuleNotActive
                               ? .navigationCancelledGateClosed : .navigationBlocked, code: reason.rawValue)
            return (.cancel, preferences)
        case .confirmExternalScheme(let scheme):
            onExternalSchemeRequest?(scheme)
            return (.cancel, preferences)
        }
    }

    public func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse
    ) async -> WKNavigationResponsePolicy {
        guard mayProceed else { return .cancel }
        // D-008: content WebKit cannot display would become a download; refuse it for now.
        guard navigationResponse.canShowMIMEType else {
            SecurityLog.record(.downloadRefused, code: 2)
            return .cancel
        }
        return .allow
    }

    public func webView(
        _ webView: WKWebView,
        respondTo challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        guard mayProceed else { return (.cancelAuthenticationChallenge, nil) }
        return (TrustDecision.disposition(for: challenge), nil)
    }

    public func webView(
        _ webView: WKWebView,
        shouldAllowDeprecatedTLSFor challenge: URLAuthenticationChallenge
    ) async -> Bool {
        if !TrustDecision.allowsDeprecatedTLS { SecurityLog.record(.deprecatedTLSRefused) }
        return TrustDecision.allowsDeprecatedTLS
    }

    public func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        committedURL = webView.url
        onStateChange?()
    }

    public func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        SecurityLog.record(.downloadRefused, code: 3)
        download.cancel { _ in }
    }

    public func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        SecurityLog.record(.downloadRefused, code: 4)
        download.cancel { _ in }
    }

    public func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        // Never auto-reload: a crash may be an exploit attempt. Leave the tab blank.
        committedURL = nil
        onStateChange?()
    }
}

// MARK: - WKUIDelegate

extension BrowserTabController: WKUIDelegate {
    /// PD-05: no new windows yet. WebKit only calls this on a user gesture because
    /// `javaScriptCanOpenWindowsAutomatically` is false. A user-clicked `target=_blank` link opens
    /// in this tab instead, after the normal navigation policy.
    public func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        SecurityLog.record(.popupRefused)
        if navigationAction.navigationType == .linkActivated, let url = navigationAction.request.url {
            load(url)
        }
        return nil
    }

    public func webView(
        _ webView: WKWebView,
        decideMediaCapturePermissionsFor origin: WKSecurityOrigin,
        initiatedBy frame: WKFrameInfo,
        type: WKMediaCaptureType
    ) async -> WKPermissionDecision {
        let capability: Capability
        switch type {
        case .camera: capability = .camera
        case .microphone: capability = .microphone
        case .cameraAndMicrophone: capability = .cameraAndMicrophone
        @unknown default: return .deny
        }
        return decidePermission(capability, origin: origin)
    }

    public func webView(
        _ webView: WKWebView,
        requestGeolocationPermissionFor origin: WKSecurityOrigin,
        initiatedBy frame: WKFrameInfo
    ) async -> WKPermissionDecision {
        decidePermission(.geolocation, origin: origin)
    }
}
