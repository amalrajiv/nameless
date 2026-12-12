public import WebKit
public import SessionIsolation
import Diagnostics

/// The only place in Nameless that creates a `WKWebView` (NET-02, ISO-01, ISO-03).
@MainActor
public enum WebViewFactory {
    /// Hardened configuration for a capsule's store. Content rule lists (TLS-02, ISO-04, CS-01, CS-03)
    /// are added here once the Content Shield pipeline exists; until then the web view is never
    /// created in production because the gate cannot open.
    public static func makeConfiguration(
        store: WKWebsiteDataStore,
        schemeHandlers: [String: any WKURLSchemeHandler] = [:]
    ) -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = store
        // Only the DEBUG offline harness passes a handler; production passes none.
        for (scheme, handler) in schemeHandlers {
            configuration.setURLSchemeHandler(handler, forURLScheme: scheme)
        }

        // ISO-03: Lockdown-level engine for every main-frame navigation. Re-asserted per navigation
        // in BrowserTabController so a per-site relaxation can never be persisted.
        configuration.defaultWebpagePreferences.securityRestrictionMode = .lockdown
        // TLS-01: upgrade top-level http and end in an error, never a cleartext fallback.
        // BrowserTabController sets this per navigation (web schemes only); this is the default.
        configuration.defaultWebpagePreferences.preferredHTTPSNavigationPolicy = .errorOnFailure
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.upgradeKnownHostsToHTTPS = true

        // PD-05: no script-opened windows without a user gesture.
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        // APP-03: no Safe Browsing lookups (an ancillary network request).
        configuration.preferences.isFraudulentWebsiteWarningEnabled = false
        configuration.preferences.isElementFullscreenEnabled = false

        configuration.mediaTypesRequiringUserActionForPlayback = .all
        configuration.allowsAirPlayForMediaPlayback = false
        configuration.allowsInlinePredictions = false

        // APP-02: no script-message handlers are registered. Any future handler must live in an
        // isolated content world and validate every message as attacker-controlled input.
        configuration.userContentController = WKUserContentController()
        return configuration
    }

    public enum FactoryError: Error, Equatable {
        case gateClosed
    }

    /// Activates the capsule (which requires a valid `GatePass`) and creates its web view.
    /// Throws without creating any WebKit object if the gate is closed.
    /// - Parameter prepareStore: runs on the capsule's store before any web view uses it, e.g. to
    ///   set a proxy (which must never change on a live store, TOR-02). Production passes `nil`.
    public static func makeWebView(
        for capsule: Capsule,
        schemeHandlers: [String: any WKURLSchemeHandler] = [:],
        prepareStore: ((WKWebsiteDataStore) -> Void)? = nil
    ) throws -> WKWebView {
        let store: WKWebsiteDataStore
        do {
            store = try capsule.activate()
        } catch {
            SecurityLog.record(.webViewCreationRefused)
            throw FactoryError.gateClosed
        }
        prepareStore?(store)
        return makeWebView(configuration: makeConfiguration(store: store, schemeHandlers: schemeHandlers))
    }

    /// For popups: WebKit supplies a configuration that shares the opener's process and store
    /// (popups inherit the opener's capsule, ISO-01). The caller must have checked the gate.
    static func makeWebView(configuration: WKWebViewConfiguration) -> WKWebView {
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.isInspectable = false
        webView.allowsLinkPreview = false   // APP-03: no link previews
        webView.customUserAgent = nil       // CS-08: stock WebKit UA, never spoofed
        return webView
    }
}
