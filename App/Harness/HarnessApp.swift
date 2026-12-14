// DEBUG-ONLY OFFLINE TEST HARNESS. Not the Nameless product.
//
// Runs the real Nameless browser shell with a FAKE tunnel so the browser UI and WebKit policy
// can be exercised. Keeping it off the network:
//   1. Tabs use `NavigationScope.offlineHarness`, which refuses http(s)/ws(s) in every frame.
//   2. Every tab's data store gets a dead SOCKS5 proxy (127.0.0.1:9) with failover off, so any
//      request that got past (1) fails instead of reaching the internet.
//   3. Pages come from the app bundle through `nameless-harness:`; they reference nothing external.
// It cannot simply drop the network entitlement: WebKit refuses to launch its content process
// without `network.client` ("Application does not have permission to communicate with network
// resources"), even for custom-scheme pages (found 13 Dec 2026).
// Known gap: paths that ignore the per-store proxy (dns-prefetch, WebTransport, WebAuthn
// related origins; spec §1) are not covered by (2). Lockdown removes WebTransport.
import Network
import SwiftUI
import WebKit
import BrowserCore
import NetworkGuardian
import GuardianTestSupport

@main
struct NamelessHarnessApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    private static let tunnel = FakeTunnel()
    private static let guardian = NetworkGuardian.withFake(tunnel)

    /// `open -a NamelessHarness --env NAMELESS_HARNESS_DROPS=4`: the fake tunnel drops and returns
    /// that many times, in the bursts of overlapping checks a real network change or wake causes.
    /// The page on screen must come back each time. Run it with the screen unlocked: macOS draws
    /// nothing behind the lock screen, which looks just like a page that stayed blank.
    private static func dropTunnel() async {
        guard let drops = ProcessInfo.processInfo.environment["NAMELESS_HARNESS_DROPS"].flatMap(Int.init) else { return }
        // WebKit does not draw a window that others cover, which looks just like the fault.
        // So: on top, on every Space, in a corner.
        for window in NSApp.windows where window.isVisible {
            window.level = .statusBar
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            if let screen = NSScreen.screens.first {
                window.setFrameOrigin(NSPoint(x: screen.visibleFrame.maxX - window.frame.width, y: screen.visibleFrame.minY))
            }
            window.orderFrontRegardless()
        }
        try? await Task.sleep(for: .seconds(4))
        func burst(_ checks: Int) async {
            for _ in 0..<checks {
                Task { await guardian.invalidate(.networkPathChanged); await guardian.refreshUntilHandshake() }
                try? await Task.sleep(for: .milliseconds(120))
            }
        }
        for _ in 0..<drops {
            tunnel.update { $0.exit = .unknown; $0.handshakeAge = nil; $0.exitDelay = .milliseconds(700) }
            await burst(3)
            try? await Task.sleep(for: .seconds(3))
            tunnel.update { $0.exit = .mullvadExit; $0.handshakeAge = .seconds(1); $0.exitDelay = .milliseconds(300) }
            await burst(4)
            try? await Task.sleep(for: .seconds(2))
            // Closed and open again within milliseconds, twice.
            tunnel.update { $0.exitDelay = .zero }
            for pause in [100, 300, 150, 500, 0] {
                await guardian.invalidate(.networkPathChanged)
                await guardian.refresh()
                try? await Task.sleep(for: .milliseconds(pause))
            }
            try? await Task.sleep(for: .seconds(2))
        }
    }

    @State private var model = BrowserModel(
        guardian: Self.guardian,
        environment: TabEnvironment(
            scope: .offlineHarness(scheme: HarnessSchemeHandler.scheme),
            schemeHandlers: [HarnessSchemeHandler.scheme: HarnessSchemeHandler()],
            prepareStore: { store in
                var proxy = ProxyConfiguration(socksv5Proxy: .hostPort(host: "127.0.0.1", port: 9))
                // Loopback skips the dead proxy so the local-network rule test (CS-03) measures the
                // content rules, not the proxy. Only this Mac is reachable this way.
                proxy.excludedDomains = ["127.0.0.1", "localhost"]
                store.proxyConfigurations = [proxy]
            },
            // With simulated drops, start on a page that is slow to draw: quick ones always recover.
            homeURL: URL(string: "\(HarnessSchemeHandler.scheme)://test/"
                + (ProcessInfo.processInfo.environment["NAMELESS_HARNESS_DROPS"] == nil ? "index.html" : "heavy.html")),
            // Control runs only: `open -a NamelessHarness --env NAMELESS_HARNESS_NO_RULES=1`.
            disableContentRules: ProcessInfo.processInfo.environment["NAMELESS_HARNESS_NO_RULES"] == "1",
            bookmarks: { .inMemory() }
        )
    )

    var body: some Scene {
        Window("Nameless Offline Harness", id: "harness") {
            BrowserWindow(
                model: model,
                harnessBanner: ProcessInfo.processInfo.environment["NAMELESS_HARNESS_NO_RULES"] == "1"
                    ? "OFFLINE TEST HARNESS — CONTENT RULES OFF (control run). Fake tunnel."
                    : "OFFLINE TEST HARNESS: fake tunnel, no network access. Not a real Nameless session."
            )
            .frame(minWidth: 820, minHeight: 600)
            .task { await model.start() }
            .task { await Self.dropTunnel() }
            .task {
                // `--env NAMELESS_HARNESS_PDF=1`: does saving work in the sandbox, without the print entitlement?
                guard ProcessInfo.processInfo.environment["NAMELESS_HARNESS_PDF"] != nil else { return }
                try? await Task.sleep(for: .seconds(4))
                let file = FileManager.default.temporaryDirectory.appendingPathComponent("page.pdf")
                let saved = await model.activeController?.savePDF(to: file) ?? false
                model.addressFeedback = "PDF saved: \(saved), \((try? Data(contentsOf: file))?.count ?? 0) bytes"
                try? FileManager.default.removeItem(at: file)
            }
        }
        .restorationBehavior(.disabled)
        .commands {
            BrowserCommands(model: model)
        }
    }
}
