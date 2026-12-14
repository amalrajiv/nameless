import AppKit
import AppTunnel
import Foundation
import Network
import Observation
import os
import BrowserCore
import ContentShield
import NetworkGuardian
import SessionIsolation
import TunnelController
import WebKit

/// How tabs are built. Production: the web, no test scheme, no home page.
/// The DEBUG offline harness supplies its own scheme, handler and start page.
@MainActor
struct TabEnvironment {
    var scope: NavigationScope = .production
    var schemeHandlers: [String: any WKURLSchemeHandler] = [:]
    var prepareStore: ((WKWebsiteDataStore) throws -> Void)?
    var homeURL: URL?
    /// DEBUG harness only: run without content rules, as the control for rule tests.
    var disableContentRules = false

    @MainActor static var production: TabEnvironment { TabEnvironment() }
}

/// One tab in the strip. Owns a capsule; the web view exists only once the gate has opened.
@MainActor
@Observable
final class Tab: Identifiable {
    let id = UUID()
    let capsule: Capsule
    var controller: BrowserTabController?
    /// The URL waiting for this tab once the gate opens. Kept in memory only.
    var pendingURL: URL?

    init(capsule: Capsule) {
        self.capsule = capsule
    }

    var title: String {
        if let controller {
            if !controller.title.isEmpty { return controller.title }
            if let summary = controller.originDisplay?.summary { return summary }
        }
        if pendingURL != nil { return "Waiting for tunnel" }
        return "New Tab"
    }
}

/// App-level coordinator: wires the Network Guardian to capsules, tabs and system events.
/// Holds no security policy of its own; every decision is delegated to the package modules.
@MainActor
@Observable
final class BrowserModel {
    private(set) var guardianState: GuardianState = .unconfigured
    private(set) var tabs: [Tab] = []
    var selectedTabID: Tab.ID?
    /// Short, non-identifying feedback for the address bar (never contains the URL).
    var addressFeedback: String?
    /// Bumped by Open Location (⌘L); the address bar takes keyboard focus on each change.
    private(set) var addressFocusRequests = 0

    func focusAddressBar() { addressFocusRequests += 1 }

    /// The selected tab's controller, only while browsing is allowed.
    var activeController: BrowserTabController? {
        guard isProtected, !contentShieldFailed, let controller = selectedTab?.controller, !controller.isSuspended else { return nil }
        return controller
    }

    // MARK: Find on page

    private(set) var isFinding = false
    var findText = ""
    private(set) var findFailed = false
    private(set) var findRequests = 0

    func openFind() {
        guard activeController != nil else { return }
        isFinding = true
        findRequests += 1
    }

    func closeFind() {
        isFinding = false
        findFailed = false
        findText = ""
        if let webView = activeController?.webView { webView.window?.makeFirstResponder(webView) }
    }

    /// Another tab is in front: the last result was not about its page.
    func forgetFindResult() { findFailed = false }

    func findNext(backwards: Bool = false) {
        guard let controller = activeController else { return }
        guard isFinding, !findText.isEmpty else { return openFind() }
        let text = findText
        Task { findFailed = await !controller.find(text, backwards: backwards) }
    }

    func findWhileTyping(in controller: BrowserTabController) async {
        guard !findText.isEmpty else { findFailed = false; return }
        try? await Task.sleep(for: .milliseconds(150))
        guard !Task.isCancelled else { return }
        findFailed = await !controller.find(findText, restart: true)
    }

    // MARK: Search

    /// `nil` when search is off. The choice is a setting, saved on this Mac; searches are not.
    var searchEngine: SearchEngine? = SearchSetting.load() { didSet { SearchSetting.save(searchEngine) } }

    private let guardian: NetworkGuardian
    private let registry: CapsuleRegistry
    private let environment: TabEnvironment
    let mode: ProtectionMode
    /// Setup and controls for the mode in use; the other one is `nil`. In the harness both are.
    let tunnelSetup: TunnelSetup?
    let appTunnelSetup: AppTunnelSetup?
    /// Every tab's downloads, in memory only.
    let downloads = DownloadCenter()
    /// Compiled content rules. No tab is created until they are ready (fail-closed).
    let contentShield = ContentShield()
    private(set) var contentShieldFailed = false
    private var externalQueue = PendingURLQueue()
    private var started = false
    private var tasks: [Task<Void, Never>] = []
    private var pathMonitor: NWPathMonitor?
    private var workspaceObservers: [NSObjectProtocol] = []

    init(guardian: NetworkGuardian, environment: TabEnvironment = .production,
         tunnelSetup: TunnelSetup? = nil, appTunnelSetup: AppTunnelSetup? = nil) {
        mode = tunnelSetup == nil ? .namelessOnly : .wholeMac
        self.appTunnelSetup = appTunnelSetup
        self.guardian = guardian
        self.environment = environment
        self.tunnelSetup = tunnelSetup
        self.registry = CapsuleRegistry(latch: guardian.latch)
        newTab()
    }

    /// Production wiring. Both modes answer all six NET-02 checks with real evidence.
    static func makeProduction() -> BrowserModel {
        switch ProtectionMode.current {
        case .namelessOnly: return makeNamelessOnly()
        case .wholeMac: return makeWholeMac()
        }
    }

    /// The tunnel is inside the app: every web view's store is confined to its private proxy, and
    /// the checks ask through it (D-024).
    private static func makeNamelessOnly() -> BrowserModel {
        let setup = AppTunnelSetup()
        var environment = TabEnvironment.production
        environment.prepareStore = { [setup] in try setup.confine($0) }
        return BrowserModel(
            guardian: NetworkGuardian(
                tunnel: AppTunnelStatusSource(tunnel: setup.tunnel),
                exitVerifier: AppTunnelExitVerifier(tunnel: setup.tunnel),
                physicalProbe: ProxyBypassProbe(tunnel: setup.tunnel)
            ),
            environment: environment,
            appTunnelSetup: setup
        )
    }

    /// The system VPN: VPN status, configuration read-back and handshake age from the system and the
    /// extension (a-c), Mullvad's exit check over IPv4 and IPv6 (d, e), and a probe forced onto the
    /// physical interface (f).
    private static func makeWholeMac() -> BrowserModel {
        let setup = TunnelSetup()
        return BrowserModel(
            guardian: NetworkGuardian(
                tunnel: ManagedTunnelStatusSource(manager: setup.manager),
                exitVerifier: MullvadExitVerifier(),
                physicalProbe: PhysicalInterfaceExitProbe()
            ),
            tunnelSetup: setup
        )
    }

    var selectedTab: Tab? { tabs.first { $0.id == selectedTabID } }
    var isProtected: Bool { guardianState.isProtected }

    // MARK: Lifecycle

    func start() async {
        guard !started else { return }
        started = true
        await contentShield.load()
        contentShieldFailed = contentShield.state != .ready
        observeSystemEvents()

        let guardian = self.guardian
        let stream = await guardian.states()
        tasks.append(Task { [weak self] in
            for await state in stream {
                self?.apply(state)
            }
        })
        tasks.append(Task.detached {
            await guardian.runPeriodicVerification(every: .seconds(60))
        })
        await appTunnelSetup?.load()
        #if DEBUG
        openDebugAddresses()
        #endif
    }

    #if DEBUG
    /// DEBUG only: `open -a Nameless --env NAMELESS_DEBUG_OPEN="https://a https://b"` queues these
    /// addresses in tabs, through the normal address checks; they load once the tunnel is verified.
    /// Used by the disk-trace audit (docs/experiments/ISO-02.md), which cannot type into the app.
    private func openDebugAddresses() {
        guard let list = ProcessInfo.processInfo.environment["NAMELESS_DEBUG_OPEN"] else { return }
        for (index, address) in list.split(separator: " ").enumerated() {
            if index > 0 || selectedTab == nil { newTab() }
            submitAddress(String(address))
        }
    }
    #endif

    private func apply(_ state: GuardianState) {
        guardianState = state
        // Leaving .protected suspends every capsule (and therefore blanks every web view).
        registry.apply(state)
        guard state.isProtected else { return }
        activateWaitingTabs()
    }

    /// Called only after the Guardian reports .protected. Each capsule re-checks the latch itself.
    private func activateWaitingTabs() {
        // Content rules must be in place before any web view exists (ISO-01, TLS-02, CS-03).
        guard let compiled = contentShield.ruleLists else { return }
        let ruleLists = environment.disableContentRules ? [] : compiled
        for url in externalQueue.drain(gateOpen: guardian.latch.isOpen) {
            let tab = makeTab()
            tab.pendingURL = url
            tabs.append(tab)
        }
        for tab in tabs where tab.capsule.state != .destroyed {
            tab.capsule.requireReverification() // no-op unless suspended
            do {
                if let controller = tab.controller {
                    if tab.capsule.state == .waitingForNetworkVerification {
                        try tab.capsule.activate()
                        _ = controller.resumeIfAllowed()
                    }
                } else {
                    tab.controller = try BrowserTabController(
                        capsule: tab.capsule, latch: guardian.latch, ruleLists: ruleLists,
                        scope: environment.scope, schemeHandlers: environment.schemeHandlers,
                        downloads: downloads, prepareStore: environment.prepareStore
                    )
                    if tab.pendingURL == nil { tab.pendingURL = environment.homeURL }
                }
                if let url = tab.pendingURL {
                    tab.pendingURL = nil
                    addressFeedback = nil // "It will open after the tunnel is verified": now it does.
                    tab.controller?.load(url)
                }
            } catch {
                // Gate closed again between the state change and here: stay blocked.
                return
            }
        }
    }

    // MARK: Tabs

    func newTab() {
        let tab = makeTab()
        tabs.append(tab)
        selectedTabID = tab.id
        if isProtected { activateWaitingTabs() }
    }

    private func makeTab() -> Tab {
        Tab(capsule: registry.makeCapsule())
    }

    func closeSelectedTab() {
        guard let tab = selectedTab else { return }
        close(tab)
    }

    func close(_ tab: Tab) {
        registry.destroy(tab.capsule.id)
        tab.controller = nil
        tabs.removeAll { $0.id == tab.id }
        if tabs.isEmpty { newTab() }
        if selectedTabID == tab.id { selectedTabID = tabs.last?.id }
    }

    /// ISO-05 New Session: destroy every capsule, release every store, forget queued URLs.
    func newSession() {
        closeFind()
        registry.destroyAll()
        downloads.wipe()
        externalQueue.clear()
        for tab in tabs { tab.controller = nil }
        tabs.removeAll()
        addressFeedback = nil
        newTab()
    }

    // MARK: Address bar

    func submitAddress(_ text: String) {
        switch URLIntake.interpretTyped(text, engine: searchEngine) {
        case .failure(let rejection):
            addressFeedback = Self.message(for: rejection)
        case .success(let url):
            guard let tab = selectedTab else { return }
            if isProtected, let controller = tab.controller {
                controller.load(url) // A refusal is shown as the tab's error page.
                addressFeedback = nil
            } else {
                tab.pendingURL = url
                addressFeedback = "Nothing was loaded. The address will open after the VPN tunnel is verified."
            }
        }
    }

    private static func message(for rejection: URLIntake.Rejection) -> String {
        switch rejection {
        case .empty: return "Enter an address."
        case .unsupportedScheme: return "Only http and https addresses can be opened."
        case .missingHost, .malformed: return "That is not a web address."
        case .searchIsOff: return "That is not a web address, and search is off in Settings."
        case .containsUserInfo: return "Addresses with a user name or password are refused."
        case .tooLong: return "That address is too long."
        case .localNetworkHost: return "Local-network and loopback addresses are blocked."
        }
    }

    // MARK: System events (NET-02, NET-05)

    private func observeSystemEvents() {
        // NET-02: any VPN status change closes the gate until it is re-verified.
        let tunnelChanged: () -> Void = { [guardian] in
            Task {
                await guardian.invalidate(.tunnelStatusChanged)
                await guardian.refreshUntilHandshake()
            }
        }
        tunnelSetup?.onStatusChange = tunnelChanged
        appTunnelSetup?.onStatusChange = tunnelChanged
        let center = NSWorkspace.shared.notificationCenter
        let guardian = self.guardian
        workspaceObservers.append(center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { _ in
            Task { await guardian.invalidate(.systemWillSleep) }
        })
        workspaceObservers.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [tunnel = appTunnelSetup?.tunnel] _ in
            Task {
                await guardian.invalidate(.systemDidWake)
                tunnel?.wake()
                await guardian.refreshUntilHandshake()
            }
        })

        let monitor = NWPathMonitor()
        // The first callback reports the current path; only later callbacks are changes.
        let lastPath = OSAllocatedUnfairLock<NWPath?>(initialState: nil)
        monitor.pathUpdateHandler = { path in
            let changed = lastPath.withLock { previous -> Bool in
                defer { previous = path }
                guard let old = previous else { return false }
                return old != path
            }
            guard changed else { return }
            Task {
                await guardian.invalidate(.networkPathChanged)
                await guardian.refreshUntilHandshake()
            }
        }
        monitor.start(queue: DispatchQueue(label: "app.nameless.path-monitor"))
        pathMonitor = monitor
    }
}

enum SearchSetting {
    private static let key = "nameless.search-engine.v1"

    static func load() -> SearchEngine? {
        guard let saved = UserDefaults.standard.string(forKey: key) else { return .duckDuckGo }
        return SearchEngine(rawValue: saved) // "off", or an engine that is gone: no search
    }

    static func save(_ engine: SearchEngine?) { UserDefaults.standard.set(engine?.rawValue ?? "off", forKey: key) }
}
