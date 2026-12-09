import AppKit
import Foundation
import Network
import Observation
import BrowserCore
import NetworkGuardian
import SessionIsolation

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
        if let host = controller?.committedURL?.host() { return host }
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

    private let guardian: NetworkGuardian
    private let registry: CapsuleRegistry
    private var externalQueue = PendingURLQueue()
    private var started = false
    private var tasks: [Task<Void, Never>] = []
    private var pathMonitor: NWPathMonitor?
    private var workspaceObservers: [NSObjectProtocol] = []

    init(guardian: NetworkGuardian) {
        self.guardian = guardian
        self.registry = CapsuleRegistry(latch: guardian.latch)
        newTab()
    }

    /// Production wiring. There is no tunnel implementation yet, so the evidence sources report
    /// "unconfigured" and the gate cannot open (docs/DECISIONS.md D-006). This is deliberate.
    static func makeProduction() -> BrowserModel {
        BrowserModel(guardian: NetworkGuardian(
            tunnel: UnavailableTunnelStatusSource(),
            exitVerifier: UnavailableExitVerifier(),
            physicalProbe: UnavailablePhysicalInterfaceProbe()
        ))
    }

    var selectedTab: Tab? { tabs.first { $0.id == selectedTabID } }
    var isProtected: Bool { guardianState.isProtected }

    // MARK: Lifecycle

    func start() async {
        guard !started else { return }
        started = true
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
    }

    private func apply(_ state: GuardianState) {
        guardianState = state
        // Leaving .protected suspends every capsule (and therefore blanks every web view).
        registry.apply(state)
        guard state.isProtected else { return }
        activateWaitingTabs()
    }

    /// Called only after the Guardian reports .protected. Each capsule re-checks the latch itself.
    private func activateWaitingTabs() {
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
                    tab.controller = try BrowserTabController(capsule: tab.capsule, latch: guardian.latch)
                }
                if let url = tab.pendingURL {
                    tab.pendingURL = nil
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
        registry.destroyAll()
        externalQueue.clear()
        for tab in tabs { tab.controller = nil }
        tabs.removeAll()
        addressFeedback = nil
        newTab()
    }

    // MARK: Address bar

    func submitAddress(_ text: String) {
        switch URLIntake.parseTyped(text) {
        case .failure(let rejection):
            addressFeedback = Self.message(for: rejection)
        case .success(let url):
            guard let tab = selectedTab else { return }
            if isProtected, let controller = tab.controller {
                if case .block = controller.load(url) {
                    addressFeedback = "Nameless blocked this address."
                } else {
                    addressFeedback = nil
                }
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
        case .missingHost, .malformed: return "That is not a web address. Nameless has no search engine."
        case .containsUserInfo: return "Addresses with a user name or password are refused."
        case .tooLong: return "That address is too long."
        case .localNetworkHost: return "Local-network and loopback addresses are blocked."
        }
    }

    // MARK: System events (NET-02, NET-05)

    private func observeSystemEvents() {
        let center = NSWorkspace.shared.notificationCenter
        let guardian = self.guardian
        workspaceObservers.append(center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { _ in
            Task { await guardian.invalidate(.systemWillSleep) }
        })
        workspaceObservers.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            Task {
                await guardian.invalidate(.systemDidWake)
                await guardian.refresh()
            }
        })

        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { _ in
            Task {
                await guardian.invalidate(.networkPathChanged)
                await guardian.refresh()
            }
        }
        monitor.start(queue: DispatchQueue(label: "app.nameless.path-monitor"))
        pathMonitor = monitor
    }
}
