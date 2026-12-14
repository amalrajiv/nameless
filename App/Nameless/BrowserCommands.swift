import SwiftUI
import BrowserCore

/// The menus, the same in Nameless and in the offline harness.
struct BrowserCommands: Commands {
    let model: BrowserModel

    private var filePanelIsUp: Bool {
        model.activeController?.pendingUpload != nil || model.activeController?.pendingDownload != nil
    }

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Tab") { model.newTab() }
                .keyboardShortcut("t")
            Button("Close Tab") { model.closeSelectedTab() }
                .keyboardShortcut("w")
            Button("Open Location\u{2026}") { model.focusAddressBar() }
                .keyboardShortcut("l")
            Divider()
            Button("New Session (Wipe All Tabs)") { model.newSession() }
                .keyboardShortcut("n", modifiers: [.command, .shift])
        }
        CommandGroup(replacing: .saveItem) {}
        CommandGroup(replacing: .printItem) {}
        CommandGroup(after: .textEditing) {
            Menu("Find") {
                // No shortcuts while a file panel is up: there ⇧⌘G means "Go to Folder".
                Button("Find on Page\u{2026}") { model.openFind() }
                    .keyboardShortcut(filePanelIsUp ? nil : KeyboardShortcut("f"))
                Button("Find Next") { model.findNext() }
                    .keyboardShortcut(filePanelIsUp ? nil : KeyboardShortcut("g"))
                Button("Find Previous") { model.findNext(backwards: true) }
                    .keyboardShortcut(filePanelIsUp ? nil : KeyboardShortcut("g", modifiers: [.command, .shift]))
            }
            .disabled(model.activeController == nil || filePanelIsUp)
        }
        CommandGroup(before: .toolbar) {
            Group {
                Button("Actual Size") { model.activeController?.resetZoom() }
                    .keyboardShortcut("0")
                Button("Zoom In") { model.activeController?.zoomIn() }
                    .keyboardShortcut("+")
                Button("Zoom Out") { model.activeController?.zoomOut() }
                    .keyboardShortcut("-")
            }
            .disabled(model.activeController == nil)
            Divider()
        }
    }
}
