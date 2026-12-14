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
            Button("Reopen Closed Tab") { model.reopenClosedTab() }
                .keyboardShortcut("t", modifiers: [.command, .shift])
                .disabled(!model.canReopenTab)
            Divider()
            Button("New Session (Wipe All Tabs)") { model.newSession() }
                .keyboardShortcut("n", modifiers: [.command, .shift])
        }
        CommandGroup(replacing: .saveItem) {}
        CommandGroup(replacing: .printItem) {
            // Instead of Print: no search for printers on the local network (D-032).
            Button("Save as PDF\u{2026}") { model.savePDF() }
                .keyboardShortcut("p")
                .disabled(model.activeController?.committedURL == nil)
        }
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
        CommandMenu("Bookmarks") {
            Button(model.currentBookmark == nil ? "Bookmark This Page" : "Remove Bookmark") { model.toggleBookmark() }
                .keyboardShortcut("d")
                .disabled(!model.canBookmark)
            Button("Show Bookmarks") { model.isShowingBookmarks = true }
                .keyboardShortcut("b", modifiers: [.command, .option])
            Divider()
            ForEach(model.bookmarks.items.prefix(30)) { bookmark in
                Button(bookmark.title) { model.open(bookmark) }
            }
        }
        CommandMenu("Tab") {
            Button("Next Tab") { model.selectTab(offset: 1) }
                .keyboardShortcut(.tab, modifiers: .control)
            Button("Previous Tab") { model.selectTab(offset: -1) }
                .keyboardShortcut(.tab, modifiers: [.control, .shift])
            Divider()
            Button("Move Tab Left") { model.moveSelectedTab(by: -1) }.disabled(!model.canMoveSelectedTab(by: -1))
            Button("Move Tab Right") { model.moveSelectedTab(by: 1) }.disabled(!model.canMoveSelectedTab(by: 1))
            Button("Close Other Tabs") { if let tab = model.selectedTab { model.closeOthers(than: tab) } }
                .disabled(model.tabs.count < 2)
            Divider()
            ForEach(0..<8, id: \.self) { index in
                if index < model.tabs.count {
                    Button(model.tabs[index].title) { model.selectTab(at: index) }
                        .keyboardShortcut(KeyEquivalent(Character(String(index + 1))))
                }
            }
            Button("Last Tab") { model.selectTab(at: model.tabs.count - 1) }
                .keyboardShortcut("9")
        }
    }
}
