import AppKit

/// ISO-02: no saved window state, no restoration.
///
/// SwiftUI's `.restorationBehavior(.disabled)` alone still let AppKit write
/// `tmp/<bundle-id>.savedState/` in the container (found in the first launch test, 2 Dec 2026).
/// So every window is marked non-restorable as it appears, restoration is refused, and any
/// saved-state directory left by an earlier run or crash is removed at launch and quit.
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var observer: NSObjectProtocol?

    func applicationWillFinishLaunching(_ notification: Notification) {
        Self.removeSavedState()
        observer = NotificationCenter.default.addObserver(
            forName: NSWindow.didUpdateNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                for window in NSApp.windows where window.isRestorable {
                    window.isRestorable = false
                }
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        Self.removeSavedState()
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

    func application(_ app: NSApplication, willEncodeRestorableState coder: NSCoder) {}

    func applicationShouldRestoreApplicationState(_ app: NSApplication) -> Bool { false }
    func applicationShouldSaveApplicationState(_ app: NSApplication) -> Bool { false }

    /// Removes `<container>/tmp/<bundle-id>.savedState` and `~/Library/Saved Application State/<bundle-id>.savedState`.
    static func removeSavedState() {
        guard let bundleID = Bundle.main.bundleIdentifier else { return }
        let name = bundleID + ".savedState"
        let fm = FileManager.default
        var candidates = [fm.temporaryDirectory.appendingPathComponent(name)]
        if let library = fm.urls(for: .libraryDirectory, in: .userDomainMask).first {
            candidates.append(library.appendingPathComponent("Saved Application State").appendingPathComponent(name))
        }
        for url in candidates where fm.fileExists(atPath: url.path) {
            try? fm.removeItem(at: url)
        }
    }
}
