import SwiftUI
import Diagnostics

@main
struct NamelessApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var app = BrowserApp.makeProduction()

    init() {
        // ISO-02: no saved window state. In-memory default only; nothing is written. (Storing it
        // instead made no difference in the disk-trace audit, docs/experiments/ISO-02.md.)
        UserDefaults.standard.register(defaults: ["ApplePersistenceIgnoreState": true])
        UserDefaults.standard.removeObject(forKey: "ApplePersistenceIgnoreState")
        AppDelegate.clearOpenPanelMemory()
        SecurityLog.record(.appLaunched)
    }

    var body: some Scene {
        WindowGroup(id: "browser") {
            BrowserWindowRoot(app: app) { appDelegate.receivesLinks = { [app] in app.receive($0) } }
        }
        .restorationBehavior(.disabled)
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1280, height: 820)

        // Nameless → Settings… (⌘,): the VPN panel stays reachable while browsing.
        Settings {
            NamelessSettings(app: app)
        }
        .commands {
            BrowserCommands(app: app)
        }
    }
}

