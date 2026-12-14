public import AppKit
public import Foundation
public import Observation
public import WebKit
public import SessionIsolation
public import NetworkGuardian
import PermissionPolicy
import Diagnostics

/// One tab: a web view in a capsule, plus the WebKit delegates that apply Nameless policy.
///
/// Every callback here comes from WebKit's WebContent process, which is assumed compromised
/// (spec §6.2). Callbacks never change security settings; they only allow, deny or cancel, and
/// every user-visible state is derived from committed navigations or Nameless's own decisions.
@MainActor
@Observable
public final class BrowserTabController: NSObject {
    public let capsule: Capsule
    public let webView: WKWebView
    @ObservationIgnored private let latch: GateLatch
    @ObservationIgnored private let scope: NavigationScope
    @ObservationIgnored private var permissions = PermissionPolicy()
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []

    // MARK: Observable state for the shell

    /// Committed top-level URL. Set only when a navigation commits (UI-01).
    public private(set) var committedURL: URL?
    public private(set) var originDisplay: OriginDisplay?
    /// Page title. Shown in the tab strip only; the window title stays generic.
    public private(set) var title: String = ""
    public private(set) var isLoading = false
    public private(set) var progress: Double = 0
    public private(set) var canGoBack = false
    public private(set) var canGoForward = false
    public private(set) var isSuspended = false
    /// The last top-level failure, shown as a native error page. Cleared by the next navigation.
    public private(set) var failure: NavigationFailure?
    public private(set) var failedURL: URL?
    /// The last URL this tab was asked to load (address bar, queue or link), for Try Again.
    @ObservationIgnored private var lastRequestedURL: URL?

    public private(set) var pendingPermission: PermissionPrompt?
    public private(set) var pendingExternalScheme: ExternalSchemePrompt?

    // MARK: Per-navigation bookkeeping

    @ObservationIgnored private var requestedHTTP = false
    @ObservationIgnored private var trustFailureSeen = false
    @ObservationIgnored private var permissionContinuation: CheckedContinuation<Bool, Never>?

    /// Creates the tab. Throws, creating nothing, unless the Network Guardian's gate is open.
    /// `scope`, `schemeHandlers` and `prepareStore` are for the DEBUG offline harness only;
    /// production uses the defaults.
    public init(
        capsule: Capsule,
        latch: GateLatch,
        ruleLists: [WKContentRuleList],
        scope: NavigationScope = .production,
        schemeHandlers: [String: any WKURLSchemeHandler] = [:],
        prepareStore: ((WKWebsiteDataStore) throws -> Void)? = nil
    ) throws {
        self.capsule = capsule
        self.latch = latch
        self.scope = scope
        self.webView = try WebViewFactory.makeWebView(for: capsule, ruleLists: ruleLists, schemeHandlers: schemeHandlers, prepareStore: prepareStore)
        super.init()
        webView.navigationDelegate = self
        webView.uiDelegate = self
        observeWebView()
        capsule.onSuspend { [weak self] in self?.suspendContent() }
        capsule.onDestroy { [weak self] in self?.tearDown() }
    }

    // MARK: Navigation commands

    /// Loads a URL from the address bar or the pending-URL queue, if policy allows it.
    @discardableResult
    public func load(_ url: URL) -> NavigationDecision {
        let decision = NavigationPolicy.decide(
            NavigationRequest(url: url, isMainFrame: true, isUserInitiated: true),
            gateOpen: latch.isOpen,
            capsuleActive: capsule.mayLoadContent,
            scope: scope
        )
        switch decision {
        case .allow:
            failure = nil
            failedURL = nil
            lastRequestedURL = url
            requestedHTTP = url.scheme?.lowercased() == "http"
            trustFailureSeen = false
            webView.load(URLRequest(url: url))
        case .block(let reason):
            SecurityLog.record(.navigationBlocked, code: reason.rawValue)
            showFailure(.blocked(reason), url: url)
        case .confirmExternalScheme:
            // Typed URLs never reach here: URLIntake only accepts http(s).
            break
        }
        return decision
    }

    /// Back first dismisses an error page, returning to the page that was showing.
    public func goBack() {
        if failure != nil, committedURL != nil {
            failure = nil
            failedURL = nil
            return
        }
        if mayProceed { webView.goBack() }
    }

    /// Back is available when there is history or an error page to dismiss.
    public var canGoBackOrDismiss: Bool { canGoBack || (failure != nil && committedURL != nil) }
    public func goForward() { if mayProceed { webView.goForward() } }
    public func stopLoading() { webView.stopLoading() }

    public func reload() {
        guard mayProceed else { return }
        if failure != nil || committedURL == nil, let url = failedURL ?? lastRequestedURL {
            load(url)
        } else {
            webView.reload()
        }
    }

    // MARK: Prompts

    /// The user's answer to `pendingPermission`. Ignored unless `id` matches the visible prompt.
    public func answerPermission(id: UUID, granted: Bool) {
        guard pendingPermission?.id == id, let continuation = permissionContinuation else { return }
        permissionContinuation = nil
        pendingPermission = nil
        continuation.resume(returning: granted)
    }

    /// The user's answer to `pendingExternalScheme`. Returns the URL to hand to macOS only if the
    /// user confirmed this exact prompt, the gate is still open, and an app can handle it.
    public func answerExternalScheme(id: UUID, open: Bool) -> URL? {
        guard let prompt = pendingExternalScheme, prompt.id == id else { return nil }
        pendingExternalScheme = nil
        guard open, mayProceed, prompt.appName != nil else { return nil }
        return prompt.url
    }

    // MARK: Lifecycle

    /// Tunnel loss: stop everything and hide content (NET-02: target within 500 ms).
    func suspendContent() {
        isSuspended = true
        webView.stopLoading()
        webView.pauseAllMediaPlayback()
        webView.setAllMediaPlaybackSuspended(true)
        webView.closeAllMediaPresentations {}
        webView.isHidden = true
        cancelPrompts()
    }

    /// Resumes after the capsule has been re-activated with a fresh pass.
    public func resumeIfAllowed() -> Bool {
        guard capsule.mayLoadContent else { return false }
        isSuspended = false
        webView.setAllMediaPlaybackSuspended(false)
        webView.isHidden = false
        // A first page refused only because the gate was closed at that moment: load it now, like an
        // address typed while waiting. Never over a page already shown, and never any other refusal.
        if committedURL == nil, failure == .blocked(.gateClosed) || failure == .blocked(.capsuleNotActive), let url = failedURL {
            load(url)
        }
        return true
    }

    func tearDown() {
        cancelPrompts()
        observations.removeAll()
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.removeFromSuperview()
        permissions.clearAll()
        committedURL = nil
        originDisplay = nil
        title = ""
    }

    private func cancelPrompts() {
        pendingExternalScheme = nil
        if let continuation = permissionContinuation {
            permissionContinuation = nil
            pendingPermission = nil
            continuation.resume(returning: false)
        }
    }

    // MARK: Helpers

    private var mayProceed: Bool { latch.isOpen && capsule.mayLoadContent }

    /// TLS-01 applies to web addresses. WebKit also applies `.errorOnFailure` to non-web schemes and
    /// turns them into `about:blank` (found 13 Dec 2026, macOS 27.2), so other schemes that policy
    /// allowed (`about:`, the harness scheme) keep their request as-is.
    nonisolated static func httpsPolicy(for url: URL) -> WKWebpagePreferences.UpgradeToHTTPSPolicy {
        switch url.scheme?.lowercased() {
        case "http", "https": return .errorOnFailure
        default: return .keepAsRequested
        }
    }

    private func observeWebView() {
        // KVO fires on the main thread for WKWebView properties.
        func watch<Value>(_ keyPath: KeyPath<WKWebView, Value>, _ apply: @escaping @MainActor (BrowserTabController, WKWebView) -> Void) {
            observations.append(webView.observe(keyPath, options: [.initial, .new]) { [weak self] webView, _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    apply(self, webView)
                }
            })
        }
        watch(\.title) { tab, webView in tab.title = webView.title ?? "" }
        watch(\.isLoading) { tab, webView in tab.isLoading = webView.isLoading }
        watch(\.estimatedProgress) { tab, webView in tab.progress = webView.estimatedProgress }
        watch(\.canGoBack) { tab, webView in tab.canGoBack = webView.canGoBack }
        watch(\.canGoForward) { tab, webView in tab.canGoForward = webView.canGoForward }
    }

    private func showFailure(_ failure: NavigationFailure, url: URL?) {
        self.failure = failure
        self.failedURL = url
    }

    private func topLevelOrigin() -> SecurityOriginKey? {
        guard let url = committedURL, let scheme = url.scheme, let host = url.host(percentEncoded: false) else { return nil }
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

    private func decidePermission(_ capability: Capability, origin: WKSecurityOrigin) async -> WKPermissionDecision {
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
            // One prompt at a time: a second request while one is showing is denied.
            guard pendingPermission == nil else {
                SecurityLog.record(.permissionDenied, code: PermissionDenialReason.rateLimited.rawValue)
                return .deny
            }
            let prompt = PermissionPrompt(id: UUID(), capability: capability, origin: originDisplay?.summary ?? top.host)
            let granted = await withCheckedContinuation { continuation in
                permissionContinuation = continuation
                pendingPermission = prompt
            }
            permissions.record(granted, for: request)
            // The gate may have closed while the prompt was up.
            guard granted, mayProceed else {
                SecurityLog.record(.permissionDenied, code: granted ? 0 : 98)
                return .deny
            }
            return .grant
        }
    }

    private func requestExternalScheme(_ scheme: String, url: URL) {
        // One prompt per gesture: ignore further requests while one is showing.
        guard pendingExternalScheme == nil else { return }
        let appName = NSWorkspace.shared.urlForApplication(toOpen: url).map {
            FileManager.default.displayName(atPath: $0.path).replacingOccurrences(of: ".app", with: "")
        }
        pendingExternalScheme = ExternalSchemePrompt(
            id: UUID(), scheme: scheme, url: url, appName: appName,
            requestingOrigin: originDisplay?.summary ?? "this page"
        )
    }
}

// MARK: - WKNavigationDelegate

extension BrowserTabController {
    /// Whether the current top-level load began as `http://` (TLS-01), across WebKit's own HTTPS
    /// upgrade. WebKit asks the policy again for the upgraded `https://` copy of the same address;
    /// treating that as a fresh HTTPS request lost the fact that the user asked for `http://`, so a
    /// failed upgrade showed a generic error instead of "this site does not offer HTTPS"
    /// (live TLS check, 13 Dec 2026).
    nonisolated static func requestedHTTP(after previous: URL?, wasHTTP: Bool, next: URL) -> Bool {
        if next.scheme?.lowercased() == "http" { return true }
        guard wasHTTP, let previous, previous.scheme?.lowercased() == "http",
              var upgraded = URLComponents(url: previous, resolvingAgainstBaseURL: false) else { return false }
        upgraded.scheme = "https"
        if upgraded.port == 80 { upgraded.port = nil }
        var candidate = URLComponents(url: next, resolvingAgainstBaseURL: false)
        if candidate?.port == 443 { candidate?.port = nil }
        return upgraded.url == candidate?.url
    }
}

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

        let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? true
        let request = NavigationRequest(
            url: url,
            isMainFrame: isMainFrame,
            isUserInitiated: navigationAction.navigationType == .linkActivated || navigationAction.navigationType == .formSubmitted
        )
        let decision = NavigationPolicy.decide(request, gateOpen: latch.isOpen, capsuleActive: capsule.mayLoadContent, scope: scope)

        switch decision {
        case .allow:
            if isMainFrame {
                requestedHTTP = Self.requestedHTTP(after: lastRequestedURL, wasHTTP: requestedHTTP, next: url)
                lastRequestedURL = url
                trustFailureSeen = false
            }
            // Re-assert the hardened engine for every navigation (ISO-03, TLS-01).
            preferences.securityRestrictionMode = .lockdown
            preferences.preferredHTTPSNavigationPolicy = Self.httpsPolicy(for: url)
            return (.allow, preferences)
        case .block(let reason):
            SecurityLog.record(reason == .gateClosed || reason == .capsuleNotActive
                               ? .navigationCancelledGateClosed : .navigationBlocked, code: reason.rawValue)
            if isMainFrame { showFailure(.blocked(reason), url: url) }
            return (.cancel, preferences)
        case .confirmExternalScheme(let scheme):
            requestExternalScheme(scheme, url: url)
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
        let disposition = TrustDecision.disposition(for: challenge)
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           disposition == .cancelAuthenticationChallenge {
            trustFailureSeen = true
        }
        return (disposition, nil)
    }

    public func webView(
        _ webView: WKWebView,
        shouldAllowDeprecatedTLSFor challenge: URLAuthenticationChallenge
    ) async -> Bool {
        if !TrustDecision.allowsDeprecatedTLS {
            SecurityLog.record(.deprecatedTLSRefused)
            trustFailureSeen = true
        }
        return TrustDecision.allowsDeprecatedTLS
    }

    public func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        failure = nil
        failedURL = nil
    }

    public func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        committedURL = webView.url
        originDisplay = OriginDisplay.make(for: webView.url, trustFailureSeen: trustFailureSeen)
    }

    public func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        recordFailure(error, url: (error as NSError).userInfo[NSURLErrorFailingURLErrorKey] as? URL)
    }

    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        recordFailure(error, url: webView.url)
    }

    private func recordFailure(_ error: any Error, url: URL?) {
        guard let classified = NavigationFailure.classify(error as NSError, requestedHTTP: requestedHTTP, trustFailureSeen: trustFailureSeen) else { return }
        showFailure(classified, url: url ?? failedURL)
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
        // Never auto-reload: a crash may be an exploit attempt. Leave the tab on an error page.
        cancelPrompts()
        showFailure(.contentProcessTerminated, url: committedURL)
    }
}

// MARK: - WKUIDelegate

extension BrowserTabController: WKUIDelegate {
    /// PD-05: no new windows. WebKit only calls this on a user gesture because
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
        return await decidePermission(capability, origin: origin)
    }

    public func webView(
        _ webView: WKWebView,
        requestGeolocationPermissionFor origin: WKSecurityOrigin,
        initiatedBy frame: WKFrameInfo
    ) async -> WKPermissionDecision {
        await decidePermission(.geolocation, origin: origin)
    }
}
