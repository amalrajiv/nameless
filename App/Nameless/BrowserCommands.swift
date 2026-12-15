import SwiftUI
import BrowserCore

/// The menus, the same in Nameless and in the offline harness. They act on the window in front (D-044).
struct BrowserCommands: Commands {
    let app: BrowserApp
    @FocusedValue(\.browserWindow) private var window: BrowserModel?
    @Environment(\.openWindow) private var openWindow

    private var controller: BrowserTabController? { window?.activeController }

    private var filePanelIsUp: Bool {
        controller?.pendingUpload != nil || controller?.pendingDownload != nil
    }

    private var namesHidden: Bool { app.hidesNames || app.isLocked }

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Tab") { window?.newTab() }
                .keyboardShortcut("t")
                .disabled(window == nil)
            Button("New Window") { openWindow(id: "browser") }
                .keyboardShortcut("n")
            Button("Close Tab") { window?.closeSelectedTab() }
                .keyboardShortcut("w")
                .disabled(window == nil)
            Button("Open Location\u{2026}") { window?.focusAddressBar() }
                .keyboardShortcut("l")
                .disabled(window == nil)
            Button("Reopen Closed Tab") { window?.reopenClosedTab() }
                .keyboardShortcut("t", modifiers: [.command, .shift])
                .disabled(!(window?.canReopenTab ?? false))
            Divider()
            Button("New Session (Wipe All Windows)") { app.newSession() }
                .keyboardShortcut("n", modifiers: [.command, .shift])
            Button("Wipe Everything and Hide") { app.panicWipe() }
                .keyboardShortcut(.delete, modifiers: [.command, .option, .shift])
        }
        CommandGroup(replacing: .saveItem) {}
        CommandGroup(replacing: .printItem) {
            // Instead of Print: no search for printers on the local network (D-032).
            Button("Save as PDF\u{2026}") { window?.savePDF() }
                .keyboardShortcut("p")
                .disabled(controller?.committedURL == nil)
        }
        CommandGroup(after: .textEditing) {
            Menu("Find") {
                // No shortcuts while a file panel is up: there ⇧⌘G means "Go to Folder".
                Button("Find on Page\u{2026}") { window?.openFind() }
                    .keyboardShortcut(filePanelIsUp ? nil : KeyboardShortcut("f"))
                Button("Find Next") { window?.findNext() }
                    .keyboardShortcut(filePanelIsUp ? nil : KeyboardShortcut("g"))
                Button("Find Previous") { window?.findNext(backwards: true) }
                    .keyboardShortcut(filePanelIsUp ? nil : KeyboardShortcut("g", modifiers: [.command, .shift]))
            }
            .disabled(controller == nil || filePanelIsUp)
        }
        CommandGroup(before: .toolbar) {
            Button(window?.isSidebarShown ?? true ? "Hide Sidebar" : "Show Sidebar") { window?.isSidebarShown.toggle() }
                .keyboardShortcut("s", modifiers: [.command, .control])
                .disabled(window == nil)
            Button(app.hidesNames ? "Show Names of Tabs and Bookmarks" : "Hide Names of Tabs and Bookmarks") { app.hidesNames.toggle() }
                .keyboardShortcut("h", modifiers: [.command, .shift])
            Divider()
            Button("Back") { controller?.goBack() }
                .keyboardShortcut("[")
                .disabled(!(controller?.canGoBackOrDismiss ?? false))
            Button("Forward") { controller?.goForward() }
                .keyboardShortcut("]")
                .disabled(!(controller?.canGoForward ?? false))
            Button("Reload") { controller?.reload() }
                .keyboardShortcut("r")
                .disabled(controller == nil)
            Button("Stop") { controller?.stopLoading() }
                .keyboardShortcut(".")
                .disabled(!(controller?.isLoading ?? false))
            Divider()
            Group {
                Button("Actual Size") { controller?.resetZoom() }
                    .keyboardShortcut("0")
                Button("Zoom In") { controller?.zoomIn() }
                    .keyboardShortcut("+")
                Button("Zoom Out") { controller?.zoomOut() }
                    .keyboardShortcut("-")
            }
            .disabled(controller == nil)
            Divider()
        }
        CommandMenu("Bookmarks") {
            Button(window?.currentBookmark == nil ? "Bookmark This Page" : "Remove Bookmark") { window?.toggleBookmark() }
                .keyboardShortcut("d")
                .disabled(!(window?.canBookmark ?? false))
            Button("Edit Bookmarks\u{2026}") { window?.showBookmarks() }
                .keyboardShortcut("b", modifiers: [.command, .option])
                .disabled(window == nil || app.bookmarks.items.isEmpty && app.bookmarks.problem == nil)
            Divider()
            if namesHidden {
                Text("Names are hidden")
            } else {
                ForEach(app.bookmarks.items.prefix(30)) { bookmark in
                    Button(bookmark.title) {
                        if let window { window.open(bookmark) } else { openWindow(id: "browser") }
                    }
                }
            }
        }
        CommandMenu("Tab") {
            Button("Next Tab") { window?.selectTab(offset: 1) }
                .keyboardShortcut(.tab, modifiers: .control)
            Button("Previous Tab") { window?.selectTab(offset: -1) }
                .keyboardShortcut(.tab, modifiers: [.control, .shift])
            Divider()
            Button("Move Tab Up") { window?.moveSelectedTab(by: -1) }.disabled(!(window?.canMoveSelectedTab(by: -1) ?? false))
            Button("Move Tab Down") { window?.moveSelectedTab(by: 1) }.disabled(!(window?.canMoveSelectedTab(by: 1) ?? false))
            Button("Close Other Tabs") { if let window, let tab = window.selectedTab { window.closeOthers(than: tab) } }
                .disabled((window?.tabs.count ?? 0) < 2)
            Divider()
            if let window {
                ForEach(0..<8, id: \.self) { index in
                    if index < window.tabs.count {
                        Button(namesHidden ? "Tab \(index + 1)" : window.tabs[index].title) { window.selectTab(at: index) }
                            .keyboardShortcut(KeyEquivalent(Character(String(index + 1))))
                    }
                }
                Button("Last Tab") { window.selectTab(at: window.tabs.count - 1) }
                    .keyboardShortcut("9")
            }
        }
    }
}
