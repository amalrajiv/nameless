public import WebKit
public import SessionIsolation
import Diagnostics

/// The only place in Nameless that creates a `WKWebView` (NET-02, ISO-01, ISO-03).
@MainActor
public enum WebViewFactory {
    /// Hardened configuration for a capsule's store, with the compiled content rule lists
    /// (`ContentShield`). Callers must pass the lists: there is no way to make a web view without them.
    public static func makeConfiguration(
        store: WKWebsiteDataStore,
        ruleLists: [WKContentRuleList],
        schemeHandlers: [String: any WKURLSchemeHandler] = [:]
    ) -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = store
        // Only the DEBUG offline harness passes a handler; production passes none.
        for (scheme, handler) in schemeHandlers {
            configuration.setURLSchemeHandler(handler, forURLScheme: scheme)
        }

        // ISO-03: Lockdown is set on every main-frame navigation in BrowserTabController, and only a site the
        // user relaxed gets the compatible mode instead. The default here is the fallback for anything that
        // loads without asking: never unrestricted, never JIT. It cannot be Lockdown: WebKit then ignores
        // every weaker mode asked for later (measured 15 Dec 2026, D-037).
        configuration.defaultWebpagePreferences.securityRestrictionMode = .maximizeCompatibility
        // TLS-01: upgrade top-level http and end in an error, never a cleartext fallback.
        // BrowserTabController sets this per navigation (web schemes only); this is the default.
        configuration.defaultWebpagePreferences.preferredHTTPSNavigationPolicy = .errorOnFailure
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.defaultWebpagePreferences.globalPrivacyControlEnabled = true // CS-07
        configuration.upgradeKnownHostsToHTTPS = true
        // CS-08: the name Safari gives sites, so Nameless looks like every other Safari (D-037).
        configuration.applicationNameForUserAgent = safariName

        // PD-05: no script-opened windows without a user gesture.
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        // APP-03: no Safe Browsing lookups (an ancillary network request).
        configuration.preferences.isFraudulentWebsiteWarningEnabled = false
        // Full screen hides Nameless's own address and VPN state, so a page could draw fake ones. WebKit
        // allows it only from the user's own click (measured 15 Dec 2026: on load, later, by a scripted or a
        // dispatched click it is refused, in Lockdown and relaxed), and the shell names the real site as it
        // begins (D-043).
        configuration.preferences.isElementFullscreenEnabled = true

        configuration.mediaTypesRequiringUserActionForPlayback = .all
        configuration.allowsAirPlayForMediaPlayback = false
        configuration.allowsInlinePredictions = false

        // APP-02: no script-message handlers are registered. Any future handler must live in an
        // isolated content world and validate every message as attacker-controlled input.
        let contentController = WKUserContentController()
        // ISO-03, CS-05: no peer connections in any mode or frame (D-037).
        contentController.addUserScript(WKUserScript(source: noPeerConnections, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page))
        // TLS-02, ISO-04, CS-03: compiled content rules, installed before the web view exists.
        for list in ruleLists { contentController.add(list) }
        configuration.userContentController = contentController
        return configuration
    }

    /// A relaxed site gets WebRTC and WebTransport back from WebKit, and WebRTC sends its UDP past the
    /// private proxy, from this Mac's real address (measured 15 Dec 2026). So they are removed from every
    /// frame before its first script runs. Under Lockdown they are absent anyway.
    /// WebKit runs this in every frame, including blank, written, sandboxed, `data:` and `blob:` frames
    /// (`RelaxedSiteTests`). Workers have no WebRTC; WebTransport there fails instead of going around the proxy.
    static let noPeerConnections = """
        (() => {
          for (const name of Object.getOwnPropertyNames(globalThis)) {
            if (/^(webkit)?RTC/.test(name) || name === 'WebTransport') { try { delete globalThis[name]; } catch (e) {} }
          }
        })();
        """

    /// What WebKit adds for Safari. Without it a web view's name is rarer than Safari's, and sites such as
    /// WhatsApp refuse it ("works with Safari 15+", 15 Dec 2026). Safari's version is the system's.
    static var safariName: String {
        let system = ProcessInfo.processInfo.operatingSystemVersion
        return "Version/\(system.majorVersion).\(system.minorVersion) Safari/605.1.15"
    }

    public enum FactoryError: Error, Equatable {
        case gateClosed
    }

    /// Activates the capsule (which requires a valid `GatePass`) and creates its web view.
    /// Throws without creating any WebKit object if the gate is closed.
    /// - Parameter prepareStore: runs on the capsule's store before any web view uses it, e.g. to
    ///   set a proxy (which must never change on a live store, TOR-02). Nameless-only mode confines the
    ///   store to its private proxy here; if that throws, no web view is created.
    public static func makeWebView(
        for capsule: Capsule,
        ruleLists: [WKContentRuleList],
        schemeHandlers: [String: any WKURLSchemeHandler] = [:],
        prepareStore: ((WKWebsiteDataStore) throws -> Void)? = nil
    ) throws -> WKWebView {
        let store: WKWebsiteDataStore
        do {
            store = try capsule.activate()
        } catch {
            SecurityLog.record(.webViewCreationRefused)
            throw FactoryError.gateClosed
        }
        try prepareStore?(store)
        return makeWebView(configuration: makeConfiguration(store: store, ruleLists: ruleLists, schemeHandlers: schemeHandlers))
    }

    /// For popups: WebKit supplies a configuration that shares the opener's process and store
    /// (popups inherit the opener's capsule, ISO-01). The caller must have checked the gate.
    static func makeWebView(configuration: WKWebViewConfiguration) -> WKWebView {
        let webView = PageWebView(frame: .zero, configuration: configuration)
        webView.isInspectable = false
        webView.allowsLinkPreview = false   // APP-03: no link previews
        webView.customUserAgent = nil       // CS-08: stock WebKit UA, never spoofed
        return webView
    }
}
