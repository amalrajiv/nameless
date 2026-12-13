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
    @State private var model = BrowserModel(
        guardian: NetworkGuardian.withFake(FakeTunnel()),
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
            homeURL: URL(string: "\(HarnessSchemeHandler.scheme)://test/index.html"),
            // Control runs only: `open -a NamelessHarness --env NAMELESS_HARNESS_NO_RULES=1`.
            disableContentRules: ProcessInfo.processInfo.environment["NAMELESS_HARNESS_NO_RULES"] == "1"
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
        }
        .restorationBehavior(.disabled)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Tab") { model.newTab() }.keyboardShortcut("t")
                Button("Close Tab") { model.closeSelectedTab() }.keyboardShortcut("w")
                Divider()
                Button("New Session (Wipe All Tabs)") { model.newSession() }
                    .keyboardShortcut("n", modifiers: [.command, .shift])
            }
        }
    }
}
