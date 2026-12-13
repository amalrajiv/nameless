import SwiftUI
import Diagnostics

@main
struct NamelessApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model = BrowserModel.makeProduction()

    init() {
        // ISO-02: no saved window state. In-memory default only; nothing is written.
        UserDefaults.standard.register(defaults: ["ApplePersistenceIgnoreState": true])
        SecurityLog.record(.appLaunched)
    }

    var body: some Scene {
        Window("Nameless", id: "browser") {
            BrowserWindow(model: model)
                .frame(minWidth: 720, minHeight: 480)
                .task { await model.start() }
        }
        .restorationBehavior(.disabled)

        // Nameless → Settings… (⌘,): the VPN panel stays reachable while browsing.
        Settings {
            if let setup = model.tunnelSetup {
                ScrollView {
                    TunnelSetupView(setup: setup).padding(20)
                }
                .frame(width: 620, height: 640)
            }
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Tab") { model.newTab() }
                    .keyboardShortcut("t")
                Button("Close Tab") { model.closeSelectedTab() }
                    .keyboardShortcut("w")
                Button("Open Location…") { model.focusAddressBar() }
                    .keyboardShortcut("l")
                Divider()
                Button("New Session (Wipe All Tabs)") { model.newSession() }
                    .keyboardShortcut("n", modifiers: [.command, .shift])
            }
            CommandGroup(replacing: .saveItem) {}
            CommandGroup(replacing: .printItem) {}
        }
    }
}
