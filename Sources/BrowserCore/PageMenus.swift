public import AppKit
public import WebKit

/// Where a link the user chose opens (D-045).
public enum OpenPlace: Equatable, Sendable {
    case newTab(inBackground: Bool)
    case newWindow
}

/// What the user right-clicked, read from the page in Nameless's own script world.
struct ContextTarget: Equatable {
    var link: URL?
    var image: URL?
    var selection = ""
}

/// The right-click menu, links that open elsewhere, and the link under the pointer (D-045).
///
/// WebKit's own items that would leave Nameless are removed: Search with Google (macOS hands the text to
/// the default browser, outside the VPN), Look Up and Translate (may ask Apple's servers, outside the VPN)
/// and Share (other apps). Its download items are replaced, because they skip the download checks.
extension BrowserTabController {
    static let removedItems: Set<String> = [
        "WKMenuItemIdentifierOpenLinkInNewWindow", "WKMenuItemIdentifierOpenImageInNewWindow",
        "WKMenuItemIdentifierDownloadLinkedFile", "WKMenuItemIdentifierDownloadImage",
        "WKMenuItemIdentifierSearchWeb", "WKMenuItemIdentifierLookUp", "WKMenuItemIdentifierRevealImage",
        "WKMenuItemIdentifierTranslate", "WKMenuItemIdentifierShareMenu",
    ]

    /// Asks the page what is under the pointer. Sent before WebKit's menu request, so the answer
    /// comes back first.
    func readContextTarget(at event: NSEvent) {
        contextTarget = nil
        let point = pagePoint(event)
        let script = """
            (() => {
              const e = document.elementFromPoint(\(point.x), \(point.y));
              const a = e && e.closest('a[href]'), img = e && e.closest('img');
              return [a ? a.href : '', img ? (img.currentSrc || img.src) : '', String(getSelection()).slice(0, 300)];
            })()
            """
        webView.evaluateJavaScript(script, in: nil, in: .defaultClient) { [weak self] result in
            guard case .success(let value) = result, let parts = value as? [String], parts.count == 3 else { return }
            MainActor.assumeIsolated {
                guard let self else { return }
                self.contextTarget = ContextTarget(link: URL(string: parts[0]).flatMap(self.web), image: URL(string: parts[1]).flatMap(self.web), selection: parts[2])
            }
        }
    }

    /// Web addresses only, never `javascript:`, `data:` or another app's link.
    func web(_ url: URL) -> URL? { isWeb(url) ? url : nil }
    func isWeb(_ url: URL) -> Bool { (["http", "https"] + (scope.testScheme.map { [$0] } ?? [])).contains(url.scheme?.lowercased() ?? "") }

    func editMenu(_ menu: NSMenu) {
        let items = menu.items
        let original = { (id: String) in items.first { $0.identifier?.rawValue == id } }
        var added: [(after: String?, item: NSMenuItem)] = []
        // Opening elsewhere reuses WebKit's own item, so it works even before the page has answered.
        if let open = original("WKMenuItemIdentifierOpenLinkInNewWindow") {
            added.append(("WKMenuItemIdentifierOpenLink", item("Open Link in New Tab", #selector(openInNewTab(_:)), carrying: open)))
            added.append(("WKMenuItemIdentifierOpenLink", item("Open Link in New Window", #selector(openInNewWindow(_:)), carrying: open)))
            added.append(("WKMenuItemIdentifierOpenLink", item("Download Linked File", #selector(downloadLink(_:)), carrying: nil)))
        }
        if let open = original("WKMenuItemIdentifierOpenImageInNewWindow") {
            added.append(("WKMenuItemIdentifierCopyLink", item("Open Image in New Tab", #selector(openInNewTab(_:)), carrying: open)))
            added.append(("WKMenuItemIdentifierCopyLink", item("Download Image", #selector(downloadImage(_:)), carrying: nil)))
        }
        // WebKit offers its search item only when words are selected. The words themselves are read when
        // the item is chosen: the page may answer after the menu is built.
        if original("WKMenuItemIdentifierSearchWeb") != nil, let engine = searchEngineName?() {
            added.append((nil, item("Search with \(engine)", #selector(searchSelection(_:)), carrying: nil)))
        }
        for item in items where Self.removedItems.contains(item.identifier?.rawValue ?? "") { menu.removeItem(item) }
        var insertedAfter: [String: Int] = [:]
        var insertedAtTop = 0
        for (after, item) in added {
            if let after, let anchor = menu.items.firstIndex(where: { $0.identifier?.rawValue == after }) {
                let index = anchor + 1 + insertedAfter[after, default: 0]
                insertedAfter[after, default: 0] += 1
                menu.insertItem(item, at: min(index, menu.items.count))
            } else {
                // No anchor (an image that is not a link, say): at the top, in the order given.
                menu.insertItem(item, at: min(insertedAtTop, menu.items.count))
                insertedAtTop += 1
            }
        }
        Self.tidySeparators(menu)
    }

    private func item(_ title: String, _ action: Selector, carrying original: NSMenuItem?) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.representedObject = original
        return item
    }

    private static func tidySeparators(_ menu: NSMenu) {
        var previousWasSeparator = true
        for item in menu.items {
            if item.isSeparatorItem, previousWasSeparator { menu.removeItem(item) } else { previousWasSeparator = item.isSeparatorItem }
        }
        if let last = menu.items.last, last.isSeparatorItem { menu.removeItem(last) }
    }

    /// Runs WebKit's own "open in new window" item, which asks for a new web view; `createWebView` then
    /// sends the address where the user chose.
    private func runOriginal(_ sender: NSMenuItem, as place: OpenPlace) {
        guard let original = sender.representedObject as? NSMenuItem, let action = original.action else { return }
        nextOpenPlace = place
        NSApp.sendAction(action, to: original.target, from: original)
    }

    @objc func openInNewTab(_ sender: NSMenuItem) { runOriginal(sender, as: .newTab(inBackground: true)) }
    @objc func openInNewWindow(_ sender: NSMenuItem) { runOriginal(sender, as: .newWindow) }
    @objc func downloadLink(_ sender: NSMenuItem) { if let url = contextTarget?.link { startDownload(of: url) } }
    @objc func downloadImage(_ sender: NSMenuItem) { if let url = contextTarget?.image { startDownload(of: url) } }
    @objc func searchSelection(_ sender: NSMenuItem) {
        let words = contextTarget?.selection.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !words.isEmpty { onSearch?(words) }
    }

    /// Where a link that asked for a new window goes. Only ever after the user's own action: WebKit asks
    /// only on a user gesture, since `javaScriptCanOpenWindowsAutomatically` is false.
    func place(for action: WKNavigationAction) -> OpenPlace {
        if let place = nextOpenPlace { nextOpenPlace = nil; return place }
        if action.modifierFlags.contains(.command) { return .newTab(inBackground: !action.modifierFlags.contains(.shift)) }
        return .newTab(inBackground: false)
    }

    // MARK: The link under the pointer

    /// Asks at most every tenth of a second, and only what the page's own world cannot see.
    func pointerMoved(_ event: NSEvent?) {
        guard let event else { hoveredLink = nil; return }
        guard !isReadingPointer else { return }
        isReadingPointer = true
        let point = pagePoint(event)
        let script = "(() => { const e = document.elementFromPoint(\(point.x), \(point.y)); const a = e && e.closest('a[href]'); return a ? a.href : ''; })()"
        webView.evaluateJavaScript(script, in: nil, in: .defaultClient) { [weak self] result in
            MainActor.assumeIsolated {
                guard let self else { return }
                if case .success(let value) = result, let href = value as? String, !href.isEmpty { self.hoveredLink = URL(string: href) } else { self.hoveredLink = nil }
                Task { try? await Task.sleep(for: .milliseconds(100)); self.isReadingPointer = false }
            }
        }
    }

    /// A pointer position in the page's own coordinates.
    func pagePoint(_ event: NSEvent) -> CGPoint {
        let point = webView.convert(event.locationInWindow, from: nil)
        let insets = webView.obscuredContentInsets
        let y = webView.isFlipped ? point.y : webView.bounds.height - point.y
        return CGPoint(x: (point.x - insets.left) / zoom, y: (y - insets.top) / zoom)
    }
}
