import SwiftUI
import Diagnostics

@main
struct NamelessApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model = BrowserModel.makeProduction()

    init() {
        // ISO-02: no saved window state. In-memory default only; nothing is written. (Storing it
        // instead made no difference in the disk-trace audit, docs/experiments/ISO-02.md.)
        UserDefaults.standard.register(defaults: ["ApplePersistenceIgnoreState": true])
        UserDefaults.standard.removeObject(forKey: "ApplePersistenceIgnoreState")
        AppDelegate.clearOpenPanelMemory()
        SecurityLog.record(.appLaunched)
    }

    var body: some Scene {
        Window("Nameless", id: "browser") {
            BrowserWindow(model: model)
                .frame(minWidth: 720, minHeight: 480)
                .task { await model.start() }
        }
        .restorationBehavior(.disabled)
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1280, height: 820)

        // Nameless → Settings… (⌘,): the VPN panel stays reachable while browsing.
        Settings {
            ScrollView {
                VStack(spacing: 20) {
                    ProtectionSetupView(model: model)
                    ShieldSettings(model: model)
                    SearchSettings(model: model)
                }
                .padding(20)
            }
            .frame(width: 620, height: 640)
        }
        .commands {
            BrowserCommands(model: model)
        }
    }
}
