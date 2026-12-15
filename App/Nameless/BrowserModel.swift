import AppKit
import LocalAuthentication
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
import UniformTypeIdentifiers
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
    /// How blocking lists are fetched: through the tunnel, or not at all (`nil`, the harness).
    var listConnection: (@Sendable () async -> URLSessionConfiguration?)?
    /// The harness keeps bookmarks in memory only.
    var bookmarks: (() -> BookmarkStore)?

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

/// What every window shares (D-044): the Network Guardian and its capsules, settings, bookmarks, downloads,
/// this session's site switches, locking and wiping, and links from other apps. Created once; each window
/// has its own `BrowserModel` for its tabs. Holds no security policy of its own.
@MainActor
@Observable
final class BrowserApp {
    private(set) var guardianState: GuardianState = .unconfigured
    var isProtected: Bool { guardianState.isProtected }
    /// The VPN was verified in this run and is not now.
    var isStopped: Bool { wasProtected && !isProtected }
    private var wasProtected = false
    var hasSetup: Bool { tunnelSetup != nil || appTunnelSetup != nil }

    /// Open windows, oldest first, and the one the user was last in.
    private(set) var windows: [BrowserModel] = []
    weak var frontWindow: BrowserModel?
    private var targetWindow: BrowserModel? { frontWindow ?? windows.last }
    /// Opens a window when one is needed and none is open. Set by the first window.
    var openWindow: (() -> Void)?

    /// Other tabs' names and all bookmarks' names are drawn as blanks. Stays as the user left it.
    var hidesNames = UserDefaults.standard.bool(forKey: "nameless.hides-names.v1") {
        didSet { UserDefaults.standard.set(hidesNames, forKey: "nameless.hides-names.v1") }
    }

    // MARK: First-run setup (D-039)

    /// Setup is on screen: no configuration yet, or the user has not yet pressed Start Browsing after
    /// adding one. Only for the in-app tunnel; the whole-Mac mode keeps its steps on the blocked screen.
    var showsSetup: Bool {
        if setupStep != nil { return true }
        guard let setup = appTunnelSetup, setup.hasLoaded else { return false }
        return setup.summary == nil
    }
    /// 0 what Nameless is, 1 the Mullvad file, 2 the checks. `nil` before setup starts and once it is done.
    var setupStep: Int?

    func finishSetup() { setupStep = nil }

    // MARK: Leaving the Mac (ISO-05, D-041)

    /// Pages in every window are covered, and only Touch ID or the Mac's password uncovers them.
    private(set) var isLocked = false
    @ObservationIgnored private var macLockWatch: MacLockWatch?
    private(set) var lockProblem: String?
    var locksWhenMacLocks = UserDefaults.standard.object(forKey: "nameless.lock-when-mac-locks.v1") as? Bool ?? true {
        didSet { UserDefaults.standard.set(locksWhenMacLocks, forKey: "nameless.lock-when-mac-locks.v1") }
    }
    var wipeAfterMinutes = UserDefaults.standard.object(forKey: "nameless.wipe-after-minutes.v1") as? Int ?? IdleWipe.standard {
        didSet { UserDefaults.standard.set(wipeAfterMinutes, forKey: "nameless.wipe-after-minutes.v1") }
    }
    private var wipedThisAbsence = false
    /// Asks for the user: Touch ID or the Mac's password. The DEBUG harness supplies its own.
    var confirmPresence: @MainActor () async -> Bool = PresenceCheck.ask

    /// Something worth protecting is open, in any window.
    var hasSession: Bool {
        windows.count > 1 || windows.contains(where: \.hasSession) || !downloads.visibleItems.isEmpty || !incomingLinks.waiting.isEmpty
    }

    func lockIfAsked() {
        guard locksWhenMacLocks, hasSession, !isLocked else { return }
        isLocked = true
        lockProblem = nil
        for tab in windows.flatMap(\.tabs) {
            tab.controller?.leaveFullScreen()
            tab.controller?.webView.pauseAllMediaPlayback()
        }
    }

    func unlock() async {
        lockProblem = nil
        if await confirmPresence() { isLocked = false } else { lockProblem = "Not unlocked. Your pages are still hidden." }
    }

    /// The panic action: everything goes at once, without a question, and Nameless steps out of sight.
    func panicWipe() {
        newSession()
        isLocked = false
        NSApp.hide(nil)
    }

    private func checkIdle() async {
        #if DEBUG
        // `--env NAMELESS_DEBUG_NO_IDLE_WIPE=1`: tests that run while nobody is at the Mac.
        if ProcessInfo.processInfo.environment["NAMELESS_DEBUG_NO_IDLE_WIPE"] != nil { return }
        #endif
        let away = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
        if away < 60 { wipedThisAbsence = false }
        guard IdleWipe.isDue(secondsAway: away, minutes: wipeAfterMinutes, hasSession: hasSession, isPlayingMedia: false, wipedThisAbsence: wipedThisAbsence) else { return }
        for tab in windows.flatMap(\.tabs) {
            if await tab.controller?.webView.requestMediaPlaybackState() == .playing { return }
        }
        wipedThisAbsence = true
        newSession()
        isLocked = false
        targetWindow?.addressFeedback = "Nameless wiped your pages after \(wipeAfterMinutes) minutes away. Bookmarks stay."
    }

    // MARK: Links from other apps (APP-04, D-040)

    private(set) var incomingLinks = IncomingLinks()

    func receive(_ urls: [URL]) {
        for url in urls {
            if let refusal = incomingLinks.receive(url) {
                targetWindow?.addressFeedback = "Another app sent a link Nameless will not open: " + Self.message(for: refusal).lowercased()
            }
        }
        // A card needs a window to show in.
        if windows.isEmpty, !incomingLinks.waiting.isEmpty { openWindow?() }
    }

    /// The user chose to open it, in `window`: now, or once the VPN is verified.
    func openIncoming(_ url: URL, in window: BrowserModel) {
        incomingLinks.remove(url)
        if isProtected {
            window.newTab()
            window.open(url)
        } else {
            externalQueue.enqueue(url)
            window.addressFeedback = "It opens once the VPN is verified."
        }
    }

    func ignoreIncoming(_ url: URL) { incomingLinks.remove(url) }

    // MARK: Links opened elsewhere (D-045)

    /// Addresses waiting for a window the user asked for. The next window to start takes the first.
    private(set) var addressesForNewWindows: [URL] = []

    func openInNewWindow(_ url: URL) {
        addressesForNewWindows.append(url)
        openWindow?()
    }

    func takeAddressForNewWindow() -> URL? { addressesForNewWindows.isEmpty ? nil : addressesForNewWindows.removeFirst() }

    /// Ends a session exception from Settings, and loads that site's open pages again so it applies.
    func restore(_ site: String, in list: SiteExceptions) {
        list.remove(site: site)
        for tab in windows.flatMap(\.tabs) where SiteExceptions.site(of: tab.controller?.committedURL).map({ $0 == site || $0.hasSuffix("." + site) }) == true {
            tab.controller?.reload()
        }
    }

    // MARK: Bookmarks, blocking, search

    /// The only thing Nameless saves about sites, and only what the user picks (D-031).
    let bookmarks: BookmarkStore
    /// `nil` in the offline harness.
    let trackers: TrackerShield?
    /// Sites where the user switched blocking off, until New Session or quit.
    let siteExceptions = SiteExceptions()
    /// Sites out of Lockdown, until New Session or quit (ISO-03, D-037).
    let relaxedSites = SiteExceptions()
    /// Sites with JavaScript off, until New Session or quit (CS-06, D-042).
    let scriptlessSites = SiteExceptions()

    private func updateTrackersIfDue() {
        guard isProtected, let trackers, trackers.isDue() else { return }
        Task { await trackers.update() }
    }

    func updateTrackersNow() {
        guard isProtected, let trackers else { return }
        Task { await trackers.update() }
    }

    /// `nil` when search is off. The choice is a setting, saved on this Mac; searches are not.
    var searchEngine: SearchEngine? = SearchSetting.load() { didSet { SearchSetting.save(searchEngine) } }

    let guardian: NetworkGuardian
    let registry: CapsuleRegistry
    let environment: TabEnvironment
    let mode: ProtectionMode
    /// Setup and controls for the mode in use; the other one is `nil`. In the harness both are.
    let tunnelSetup: TunnelSetup?
    let appTunnelSetup: AppTunnelSetup?
    /// Every tab's downloads, in memory only.
    let downloads = DownloadCenter()
    /// Compiled content rules. No tab is created until they are ready (fail-closed).
    let contentShield = ContentShield()
    private(set) var contentShieldFailed = false
    /// Links the user chose to open before the VPN was verified.
    var externalQueue = PendingURLQueue()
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
        bookmarks = environment.bookmarks?() ?? .production()
        if let connection = environment.listConnection {
            let (fetcher, latch) = (ListFetcher(configuration: connection), guardian.latch)
            trackers = TrackerShield { url in
                // Only while the tunnel is verified, at the start and at the end (CS-02, NET-02).
                guard latch.isOpen else { throw CancellationError() }
                let data = try await fetcher.fetch(url)
                guard latch.isOpen else { throw CancellationError() }
                return data
            }
        } else {
            trackers = nil
        }
    }

    /// Production wiring. Both modes answer all six NET-02 checks with real evidence.
    static func makeProduction() -> BrowserApp {
        switch ProtectionMode.current {
        case .namelessOnly: return makeNamelessOnly()
        case .wholeMac: return makeWholeMac()
        }
    }

    /// The tunnel is inside the app: every web view's store is confined to its private proxy, and
    /// the checks ask through it (D-024).
    private static func makeNamelessOnly() -> BrowserApp {
        let setup = AppTunnelSetup()
        var environment = TabEnvironment.production
        environment.prepareStore = { [setup] in try setup.confine($0) }
        environment.listConnection = { [tunnel = setup.tunnel] in
            guard let proxy = try? await tunnel.openProxy() else { return nil }
            let configuration = URLSessionConfiguration.ephemeral
            configuration.proxyConfigurations = [proxy.configuration()]
            return configuration
        }
        return BrowserApp(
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
    private static func makeWholeMac() -> BrowserApp {
        let setup = TunnelSetup()
        var environment = TabEnvironment.production
        environment.listConnection = { .ephemeral } // macOS sends everything through the tunnel
        return BrowserApp(
            guardian: NetworkGuardian(
                tunnel: ManagedTunnelStatusSource(manager: setup.manager),
                exitVerifier: MullvadExitVerifier(),
                physicalProbe: PhysicalInterfaceExitProbe()
            ),
            environment: environment,
            tunnelSetup: setup
        )
    }

    // MARK: Windows

    func register(_ window: BrowserModel) {
        guard !windows.contains(where: { $0 === window }) else { return }
        windows.append(window)
        if frontWindow == nil { frontWindow = window }
    }

    /// A window closed: its tabs' capsules are destroyed now, not left running out of sight.
    func unregister(_ window: BrowserModel) {
        window.destroyTabs()
        windows.removeAll { $0 === window }
        if frontWindow === window { frontWindow = windows.last }
    }

    // MARK: Lifecycle

    /// Once, for the first window.
    func start(firstWindow: BrowserModel) async {
        guard !started else { return }
        started = true
        Task.detached(priority: .utility) { _ = PublicSuffixList.bundled } // ready before the first address
        await contentShield.load()
        contentShieldFailed = contentShield.state != .ready
        trackers?.onChange = { [weak self] in
            guard let self, let lists = trackers?.ruleLists else { return }
            for tab in windows.flatMap(\.tabs) { tab.controller?.setTrackerLists(lists) }
        }
        await trackers?.load()
        tasks.append(Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10 * 60))
                self?.updateTrackersIfDue()
            }
        })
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
        tasks.append(Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(20))
                await self?.checkIdle()
            }
        })
        await appTunnelSetup?.load()
        #if DEBUG
        firstWindow.openDebugAddresses()
        #endif
    }

    private func apply(_ state: GuardianState) {
        guardianState = state
        // Leaving .protected suspends every capsule (and therefore blanks every web view).
        registry.apply(state)
        guard state.isProtected else { return }
        wasProtected = true
        // Links the user opened while waiting go to the window they were last in.
        let waiting = externalQueue.drain(gateOpen: guardian.latch.isOpen)
        for window in windows { window.activateWaitingTabs(adding: window === targetWindow ? waiting : []) }
        updateTrackersIfDue()
    }

    /// ISO-05 New Session, for every window: destroy every capsule, release every store, forget queued URLs.
    func newSession() {
        registry.destroyAll()
        downloads.wipe()
        externalQueue.clear()
        incomingLinks.clear()
        siteExceptions.clear()
        relaxedSites.clear()
        scriptlessSites.clear()
        for window in windows { window.startOver() }
    }

    static func message(for rejection: URLIntake.Rejection) -> String {
        switch rejection {
        case .empty: return "Enter an address."
        case .unsupportedScheme: return "Only http and https addresses can be opened."
        case .missingHost, .malformed: return "That is not a web address."
        case .searchIsOff: return "That is not a web address, and search is off in Settings."
        case .containsUserInfo: return "Addresses with a user name or password are refused."
        case .tooLong: return "That address is too long."
        case .localNetworkHost: return "Addresses on your local network, on this Mac, or written as IPv6 numbers are blocked."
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
        workspaceObservers.append(center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.lockIfAsked() }
            Task { await guardian.invalidate(.systemWillSleep) }
        })
        // ISO-05: the screen locking, the display sleeping, or the screen saver starting.
        workspaceObservers.append(center.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.lockIfAsked() }
        })
        // Delivered at once even while Nameless is behind another app: by default macOS holds these back
        // until the app comes forward, so a quick lock and unlock never reached it (D-041).
        macLockWatch = MacLockWatch { [weak self] in self?.lockIfAsked() }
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

/// One window (D-044): its tabs, its address bar and find bar. Everything shared lives in `app`; the
/// properties below pass it through, so views can ask the window.
@MainActor
@Observable
final class BrowserModel {
    let app: BrowserApp
    private(set) var tabs: [Tab] = []
    var selectedTabID: Tab.ID? {
        willSet { carryBar() }
        didSet { if selectedTabID != oldValue { selectedTab?.controller?.takeBar(folded: carriedBarIsFolded) } }
    }
    /// Short, non-identifying feedback for the address bar (never contains the URL).
    var addressFeedback: String?
    /// Bumped by Open Location (⌘L); the address bar takes keyboard focus on each change.
    private(set) var addressFocusRequests = 0

    /// Nothing happens until `start`: SwiftUI may make a window's model more than once.
    init(app: BrowserApp) { self.app = app }

    func focusAddressBar() {
        if !isOnStartPage { activeController?.showBar() }
        addressFocusRequests += 1
    }

    // MARK: Shared, passed through

    var guardianState: GuardianState { app.guardianState }
    var isProtected: Bool { app.isProtected }
    var isStopped: Bool { app.isStopped }
    var hasSetup: Bool { app.hasSetup }
    var showsSetup: Bool { app.showsSetup }
    var setupStep: Int? { get { app.setupStep } set { app.setupStep = newValue } }
    func finishSetup() { app.finishSetup() }
    var hidesNames: Bool { get { app.hidesNames } set { app.hidesNames = newValue } }
    var isLocked: Bool { app.isLocked }
    var lockProblem: String? { app.lockProblem }
    func lockIfAsked() { app.lockIfAsked() }
    func unlock() async { await app.unlock() }
    func panicWipe() { app.panicWipe() }
    /// New Session wipes every window.
    func newSession() { app.newSession() }
    var incomingLinks: IncomingLinks { app.incomingLinks }
    func openIncoming(_ url: URL) { app.openIncoming(url, in: self) }
    func ignoreIncoming(_ url: URL) { app.ignoreIncoming(url) }
    var bookmarks: BookmarkStore { app.bookmarks }
    var trackers: TrackerShield? { app.trackers }
    var siteExceptions: SiteExceptions { app.siteExceptions }
    var relaxedSites: SiteExceptions { app.relaxedSites }
    var scriptlessSites: SiteExceptions { app.scriptlessSites }
    var searchEngine: SearchEngine? { get { app.searchEngine } set { app.searchEngine = newValue } }
    var mode: ProtectionMode { app.mode }
    var tunnelSetup: TunnelSetup? { app.tunnelSetup }
    var appTunnelSetup: AppTunnelSetup? { app.appTunnelSetup }
    var downloads: DownloadCenter { app.downloads }
    var contentShieldFailed: Bool { app.contentShieldFailed }

    // MARK: Window (D-035)

    /// Hidden, it slides out over the page while the pointer is at the window's left edge. Stays as the user left it.
    var isSidebarShown = !UserDefaults.standard.bool(forKey: "nameless.sidebar-hidden.v1") {
        didSet { UserDefaults.standard.set(!isSidebarShown, forKey: "nameless.sidebar-hidden.v1") }
    }
    /// The page has the whole height, and the address is shown in the sidebar or the strip.
    var isBarFolded: Bool { activeController?.isBarFolded ?? false }
    /// Where the bar was in the tab that is leaving the front.
    private var carriedBarIsFolded = false
    private func carryBar() { if let controller = selectedTab?.controller { carriedBarIsFolded = controller.isBarFolded } }
    /// An empty tab: the address goes in the middle of the window, not in the bar.
    var isOnStartPage: Bool { activeController.map { $0.committedURL == nil && $0.failure == nil } ?? false }

    /// How tall the window's title bar is. Only the sidebar's first row may sit in it: in the title bar's area
    /// macOS treats clicks differently, and text there below that row stopped the row's buttons working.
    var titleBarHeight: CGFloat = 0

    /// Something worth protecting is open in this window.
    var hasSession: Bool {
        tabs.count > 1 || tabs.contains { $0.controller?.webView.url != nil || $0.controller?.isLoading == true || $0.pendingURL != nil }
            || !closedAddresses.isEmpty
    }

    /// Room every page leaves for the sidebar.
    private var sideRoom: CGFloat = 0
    func leaveRoom(side: CGFloat) {
        sideRoom = side
        for tab in tabs { tab.controller?.leaveRoom(side: side, bar: Look.barRoom) }
    }

    /// The selected tab's controller, only while browsing is allowed.
    var activeController: BrowserTabController? {
        guard isProtected, !contentShieldFailed, let controller = selectedTab?.controller, !controller.isSuspended else { return nil }
        return controller
    }

    // MARK: Bookmarks

    var isShowingBookmarks = false

    func showBookmarks() {
        isSidebarShown = true
        isShowingBookmarks = true
    }

    var currentBookmark: Bookmark? { bookmarks.bookmark(for: activeController?.committedURL) }
    var canBookmark: Bool {
        guard let controller = activeController, controller.failure == nil else { return false }
        return ["http", "https"].contains(controller.committedURL?.scheme?.lowercased() ?? "")
    }

    func toggleBookmark() {
        guard canBookmark, let controller = activeController, let url = controller.committedURL else { return }
        if let kept = currentBookmark {
            bookmarks.remove(kept.id)
        } else if !bookmarks.add(title: controller.title, url: url) {
            showBookmarks() // says what is wrong
        }
    }

    func open(_ bookmark: Bookmark, inNewTab: Bool = false) {
        isShowingBookmarks = false
        if inNewTab { newTab() }
        open(bookmark.url)
    }

    // MARK: Save as PDF

    func savePDF() {
        guard let controller = activeController, controller.committedURL != nil else { return }
        let panel = NSSavePanel()
        panel.message = "Saves the page as a PDF. To print it, open it in Preview."
        panel.nameFieldStringValue = controller.suggestedPDFName
        panel.allowedContentTypes = [.pdf]
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        panel.canCreateDirectories = true
        panel.showsTagField = false
        panel.begin { [weak self] response in
            AppDelegate.clearOpenPanelMemory()
            guard response == .OK, let file = panel.url else { return }
            Task { @MainActor in
                let saved = await controller.savePDF(to: file)
                self?.addressFeedback = saved ? nil : "The PDF could not be saved."
            }
        }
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

    var selectedTab: Tab? { tabs.first { $0.id == selectedTabID } }

    // MARK: Lifecycle

    /// The window is on screen: it joins the app, and the app starts with the first one.
    func start() async {
        app.register(self)
        if tabs.isEmpty {
            newTab()
            if let url = app.takeAddressForNewWindow() { open(url) }
        }
        await app.start(firstWindow: self)
    }

    #if DEBUG
    /// DEBUG only: `open -a Nameless --env NAMELESS_DEBUG_OPEN="https://a https://b"` queues these
    /// addresses in tabs, through the normal address checks; they load once the tunnel is verified.
    /// Used by the disk-trace audit (docs/experiments/ISO-02.md), which cannot type into the app.
    func openDebugAddresses() {
        // `--env NAMELESS_DEBUG_LOCK=5`: lock that many seconds after launch, as if the Mac had locked.
        if let seconds = ProcessInfo.processInfo.environment["NAMELESS_DEBUG_LOCK"].flatMap(Double.init) {
            Task { try? await Task.sleep(for: .seconds(seconds)); lockIfAsked() }
        }
        // `--env NAMELESS_DEBUG_SETUP=1`: setup from that step, even with a configuration (0 to 2).
        if let step = ProcessInfo.processInfo.environment["NAMELESS_DEBUG_SETUP"].flatMap(Int.init) { setupStep = step }
        let list = ProcessInfo.processInfo.environment["NAMELESS_DEBUG_OPEN"] ?? ""
        for (index, address) in list.split(separator: " ").enumerated() {
            if index > 0 || selectedTab == nil { newTab() }
            submitAddress(String(address))
        }
        if let times = ProcessInfo.processInfo.environment["NAMELESS_DEBUG_LOADS"].flatMap(Int.init), let url = list.split(separator: " ").first.flatMap({ URL(string: String($0)) }) {
            Task {
                while !isProtected { try? await Task.sleep(for: .milliseconds(200)) }
                if times > 0 { try? await Task.sleep(for: .seconds(5)) }
                await DebugInput.load(url, times: times, in: self) // 0: the page opened at launch
            }
        }
        if let sites = ProcessInfo.processInfo.environment["NAMELESS_DEBUG_SURVEY"] {
            Task {
                while !isProtected { try? await Task.sleep(for: .milliseconds(200)) }
                try? await Task.sleep(for: .seconds(4))
                await DebugInput.survey(sites, in: self)
            }
        }
        if let turns = ProcessInfo.processInfo.environment["NAMELESS_DEBUG_WHEEL"] {
            Task {
                for _ in 0..<100 where activeController?.committedURL == nil { try? await Task.sleep(for: .milliseconds(200)) }
                try? await Task.sleep(for: .seconds(6)) // the page draws itself in steps
                await DebugInput.wheel(turns, in: self)
            }
        }
    }
    #endif

    /// Called only after the Guardian reports .protected. Each capsule re-checks the latch itself.
    func activateWaitingTabs(adding queued: [URL] = []) {
        // Content rules must be in place before any web view exists (ISO-01, TLS-02, CS-03).
        guard let compiled = app.contentShield.ruleLists else { return }
        let ruleLists = app.environment.disableContentRules ? [] : compiled
        for url in queued {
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
                        capsule: tab.capsule, latch: app.guardian.latch, ruleLists: ruleLists,
                        scope: app.environment.scope, schemeHandlers: app.environment.schemeHandlers,
                        downloads: app.downloads, trackerLists: app.trackers?.ruleLists ?? [], exceptions: app.siteExceptions, relaxedSites: app.relaxedSites, scriptlessSites: app.scriptlessSites,
                        prepareStore: app.environment.prepareStore
                    )
                    tab.controller?.leaveRoom(side: sideRoom, bar: Look.barRoom)
                    tab.controller?.onOpen = { [weak self, weak tab] url, place in if let self, let tab { self.open(url, at: place, from: tab) } }
                    tab.controller?.onSearch = { [weak self] words in self?.search(words) }
                    tab.controller?.searchEngineName = { [weak app] in app?.searchEngine?.displayName }
                    if tab.id == selectedTabID { tab.controller?.takeBar(folded: carriedBarIsFolded) }
                    if tab.pendingURL == nil { tab.pendingURL = app.environment.homeURL }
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
        Tab(capsule: app.registry.makeCapsule())
    }

    func closeSelectedTab() {
        guard let tab = selectedTab else { return }
        close(tab)
    }

    func close(_ tab: Tab) {
        guard let index = tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        if let url = tab.controller?.committedURL ?? tab.pendingURL {
            closedAddresses.append(url)
            closedAddresses.removeFirst(max(0, closedAddresses.count - 10))
        }
        if tab.id == selectedTabID { carryBar() }
        app.registry.destroy(tab.capsule.id)
        tab.controller = nil
        tabs.remove(at: index)
        if tabs.isEmpty { newTab() }
        // The tab that took its place, or the one before it.
        if selectedTabID == tab.id { selectedTabID = tabs[min(index, tabs.count - 1)].id }
    }

    func closeOthers(than tab: Tab) {
        for other in tabs where other.id != tab.id { close(other) }
        selectedTabID = tab.id
    }

    /// Addresses of the last closed tabs, newest last. In memory only, and gone with New Session. The
    /// tabs themselves are gone for good: a reopened one starts without cookies or sign-ins.
    private var closedAddresses: [URL] = []
    var canReopenTab: Bool { !closedAddresses.isEmpty }

    func reopenClosedTab() {
        guard let url = closedAddresses.popLast() else { return }
        newTab()
        open(url)
    }

    /// `offset` places to the right, going round at the ends.
    func selectTab(offset: Int) {
        guard let index = tabs.firstIndex(where: { $0.id == selectedTabID }) else { return }
        selectedTabID = tabs[((index + offset) % tabs.count + tabs.count) % tabs.count].id
    }

    func selectTab(at index: Int) {
        guard tabs.indices.contains(index) else { return }
        selectedTabID = tabs[index].id
    }

    /// Puts a tab where another one is, for dragging in the strip.
    func move(_ id: Tab.ID, to target: Tab.ID) {
        guard id != target, let from = tabs.firstIndex(where: { $0.id == id }), let to = tabs.firstIndex(where: { $0.id == target }) else { return }
        tabs.insert(tabs.remove(at: from), at: to)
    }

    func canMoveSelectedTab(by offset: Int) -> Bool {
        tabs.firstIndex { $0.id == selectedTabID }.map { tabs.indices.contains($0 + offset) } ?? false
    }

    func moveSelectedTab(by offset: Int) {
        guard let index = tabs.firstIndex(where: { $0.id == selectedTabID }), tabs.indices.contains(index + offset) else { return }
        tabs.swapAt(index, index + offset)
    }

    // MARK: Links opened elsewhere (D-045)

    /// A link the user chose to open in a new tab or window. New tabs go next to the one it came from.
    func open(_ url: URL, at place: OpenPlace, from origin: Tab) {
        switch place {
        case .newWindow:
            app.openInNewWindow(url)
        case .newTab(let inBackground):
            let tab = makeTab()
            tab.pendingURL = url
            let index = tabs.firstIndex { $0.id == origin.id }.map { $0 + 1 } ?? tabs.count
            tabs.insert(tab, at: min(index, tabs.count))
            if !inBackground { selectedTabID = tab.id }
            if isProtected { activateWaitingTabs() }
        }
    }

    /// Words chosen from a page, searched with the user's engine in a new tab.
    func search(_ words: String) {
        guard let url = app.searchEngine?.url(for: words), let origin = selectedTab else { return }
        open(url, at: .newTab(inBackground: false), from: origin)
    }

    /// After the app's wipe: this window starts again with one empty tab. The capsules are already gone.
    func startOver() {
        closeFind()
        closedAddresses = []
        for tab in tabs { tab.controller = nil }
        tabs.removeAll()
        carriedBarIsFolded = false
        addressFeedback = nil
        isShowingBookmarks = false
        newTab()
    }

    /// The window closed: its tabs go, and their capsules with them.
    func destroyTabs() {
        for tab in tabs { app.registry.destroy(tab.capsule.id); tab.controller = nil }
        tabs.removeAll()
        closedAddresses = []
    }

    // MARK: Address bar

    func submitAddress(_ text: String) {
        switch URLIntake.interpretTyped(text, engine: searchEngine) {
        case .failure(let rejection):
            addressFeedback = BrowserApp.message(for: rejection)
        case .success(let url):
            open(url)
        }
    }

    /// Opens an address the user chose, in the selected tab.
    func open(_ url: URL) {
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

enum SearchSetting {
    private static let key = "nameless.search-engine.v1"

    static func load() -> SearchEngine? {
        guard let saved = UserDefaults.standard.string(forKey: key) else { return .duckDuckGo }
        return SearchEngine(rawValue: saved) // "off", or an engine that is gone: no search
    }

    static func save(_ engine: SearchEngine?) { UserDefaults.standard.set(engine?.rawValue ?? "off", forKey: key) }
}

/// macOS's own "screen locked" and "screen saver started" signals, asked for with immediate delivery.
final class MacLockWatch: NSObject {
    static let signals = ["com.apple.screenIsLocked", "com.apple.screensaver.didstart"]
    private let onLock: @MainActor () -> Void

    init(onLock: @escaping @MainActor () -> Void) {
        self.onLock = onLock
        super.init()
        for name in Self.signals {
            DistributedNotificationCenter.default().addObserver(
                self, selector: #selector(macLocked(_:)), name: Notification.Name(name), object: nil, suspensionBehavior: .deliverImmediately
            )
        }
    }

    deinit { DistributedNotificationCenter.default().removeObserver(self) }

    @objc private func macLocked(_ note: Notification) {
        let onLock = onLock
        DispatchQueue.main.async { MainActor.assumeIsolated { onLock() } }
    }
}
