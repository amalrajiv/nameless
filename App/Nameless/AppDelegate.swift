import AppKit

/// ISO-02: no saved window state, no restoration.
///
/// SwiftUI's `.restorationBehavior(.disabled)` alone still let AppKit write
/// `tmp/<bundle-id>.savedState/` in the container (found in the first launch test, 2 Dec 2026).
/// So every window is marked non-restorable as it appears, restoration is refused, and any
/// saved-state directory left by an earlier run or crash is removed at launch and quit.
/// AppKit still keeps one app-level record there while Nameless runs (no windows, no titles: Dock
/// menu, appearance, system version; disk-trace audit 13 Dec 2026). It survives only a crash, until
/// the next launch.
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var observer: NSObjectProtocol?
    /// Saved-state folders a previous run left behind and launch removed (names only). The DEBUG
    /// disk-trace audit reports these, since launch deletes the evidence before anything can look.
    nonisolated(unsafe) static var savedStateRemovedAtLaunch: [String] = []

    func applicationWillFinishLaunching(_ notification: Notification) {
        Self.savedStateRemovedAtLaunch = Self.removeSavedState()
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

    /// Links other apps send (APP-04). Held here until the window's model takes them, since macOS can
    /// send them before any window exists.
    var receivesLinks: (([URL]) -> Void)? {
        didSet { if let receivesLinks, !earlyLinks.isEmpty { receivesLinks(earlyLinks); earlyLinks = [] } }
    }
    private var earlyLinks: [URL] = []

    func application(_ application: NSApplication, open urls: [URL]) {
        if let receivesLinks { receivesLinks(urls) } else { earlyLinks = Array((earlyLinks + urls).prefix(16)) }
    }

    func applicationWillTerminate(_ notification: Notification) {
        Self.removeSavedState()
        Self.clearOpenPanelMemory()
    }

    /// The open and save panels remember the last folder they showed (`NSOSPLastRootDirectory`, a bookmark) in
    /// the app's preferences: here, where the user kept their WireGuard .conf file. Nameless has no
    /// use for it, so it is cleared at launch and quit.
    static func clearOpenPanelMemory() {
        for key in ["NSOSPLastRootDirectory", "NSNavLastRootDirectory", "NSNavPanelExpandedSizeForOpenMode", "NSNavPanelExpandedStateForSaveMode",
                    "NSNavPanelExpandedSizeForSaveMode", "NSNavLastCurrentDirectory", "NSNavLastUserSetHideExtensionButtonState"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

    func application(_ app: NSApplication, willEncodeRestorableState coder: NSCoder) {}

    // With secure restorable state on, AppKit asks these two (macOS 12+). The previous versions of
    // this class implemented look-alike names AppKit never calls, so state was still saved
    // (disk-trace audit, 13 Dec 2026, docs/experiments/ISO-02.md).
    func application(_ app: NSApplication, shouldSaveSecureApplicationState coder: NSCoder) -> Bool { false }
    func application(_ app: NSApplication, shouldRestoreSecureApplicationState coder: NSCoder) -> Bool { false }

    /// Removes `<container>/tmp/<bundle-id>.savedState` and `~/Library/Saved Application State/<bundle-id>.savedState`.
    @discardableResult
    static func removeSavedState() -> [String] {
        guard let bundleID = Bundle.main.bundleIdentifier else { return [] }
        let name = bundleID + ".savedState"
        let fm = FileManager.default
        var candidates = [fm.temporaryDirectory.appendingPathComponent(name)]
        if let library = fm.urls(for: .libraryDirectory, in: .userDomainMask).first {
            candidates.append(library.appendingPathComponent("Saved Application State").appendingPathComponent(name))
        }
        var removed: [String] = []
        for url in candidates where fm.fileExists(atPath: url.path) {
            if (try? fm.removeItem(at: url)) != nil { removed.append(url.lastPathComponent) }
        }
        return removed
    }
}
