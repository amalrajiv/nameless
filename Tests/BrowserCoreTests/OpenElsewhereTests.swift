import AppKit
import GuardianTestSupport
import NetworkGuardian
import SessionIsolation
import Testing
import WebKit
@testable import BrowserCore

/// Links the user opens in a new tab or window, and the right-click menu (D-045), offline. Never shown.
@Suite("Opening links elsewhere and the right-click menu (D-045)", .serialized)
@MainActor
struct OpenElsewhereTests {
    @MainActor final class Pages: NSObject, WKURLSchemeHandler {
        static let html = """
        <!doctype html><title>Ready</title><body style="margin:0;font:16px sans-serif"><style>a, button, p { display: block; width: 400px; height: 50px; margin: 0 }</style>
        <a id=plain href="plain.html">plain</a>
        <a id=blank href="blank.html" target=_blank>new tab</a>
        <button id=open onclick="window.open('opened.html')">window.open</button>
        <a id=mail href="mailto:a@example.com" target=_blank>mail</a>
        <p id=words>quiet words here</p>
        """
        func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
            let data = Data((task.request.url?.lastPathComponent == "index.html" ? Self.html : "<title>other</title>").utf8)
            task.didReceive(URLResponse(url: task.request.url!, mimeType: "text/html", expectedContentLength: data.count, textEncodingName: "utf-8"))
            task.didReceive(data)
            task.didFinish()
        }
        func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}
    }

    @MainActor final class Page {
        let tab: BrowserTabController
        let registry: CapsuleRegistry
        let window: NSWindow
        var opened: [(name: String, place: OpenPlace)] = []
        var searched: [String] = []
        let center = DownloadCenter(stagingRoot: FileManager.default.temporaryDirectory.appendingPathComponent("nameless-menu-tests-\(UUID().uuidString)"))

        init() async throws {
            _ = NSApplication.shared
            let guardian = NetworkGuardian.withFake(FakeTunnel())
            registry = CapsuleRegistry(latch: guardian.latch)
            registry.apply(await guardian.refresh())
            tab = try BrowserTabController(
                capsule: registry.makeCapsule(), latch: guardian.latch, ruleLists: [],
                scope: .offlineHarness(scheme: StringSchemeHandler.scheme),
                schemeHandlers: [StringSchemeHandler.scheme: Pages()], downloads: center
            )
            window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 500, height: 400), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = tab.webView
            tab.onOpen = { [unowned self] url, place in opened.append((url.lastPathComponent, place)) }
            tab.onSearch = { [unowned self] in searched.append($0) }
            tab.searchEngineName = { "DuckDuckGo" }
            tab.load(URL(string: "\(StringSchemeHandler.scheme)://test/index.html")!)
            for _ in 0..<100 where tab.title != "Ready" { try await Task.sleep(for: .milliseconds(20)) }
            #expect(tab.title == "Ready")
        }

        isolated deinit { window.close() }

        func wait(_ milliseconds: Int, until done: () -> Bool = { false }) async throws {
            for _ in 0..<(milliseconds / 20) where !done() { try await Task.sleep(for: .milliseconds(20)) }
        }

        /// A mouse click at `y` points from the top of the page.
        func click(y: CGFloat, _ modifiers: NSEvent.ModifierFlags = []) async throws {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try #require(NSEvent.mouseEvent(
                    with: type, location: NSPoint(x: 20, y: tab.webView.bounds.height - y), modifierFlags: modifiers,
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 1, clickCount: 1, pressure: 1))
                if type == .leftMouseDown { tab.webView.mouseDown(with: event) } else { tab.webView.mouseUp(with: event) }
                try await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    @Test func aPlainClickStaysInTheTab() async throws {
        let page = try await Page()
        try await page.click(y: 25)
        try await page.wait(3000) { page.tab.title == "other" }
        #expect(page.tab.committedURL?.lastPathComponent == "plain.html")
        #expect(page.opened.isEmpty)
    }

    @Test(arguments: [(NSEvent.ModifierFlags.command, true), (NSEvent.ModifierFlags([.command, .shift]), false)])
    func commandClickOpensANewTab(modifiers: NSEvent.ModifierFlags, behind: Bool) async throws {
        let page = try await Page()
        try await page.click(y: 25, modifiers)
        try await page.wait(3000) { !page.opened.isEmpty }
        #expect(page.opened.map(\.name) == ["plain.html"])
        #expect(page.opened.first?.place == .newTab(inBackground: behind))
        #expect(page.tab.title == "Ready", "this tab stays where it was")
    }

    @Test(arguments: [75, 125])
    func aLinkForANewWindowOpensANewTab(y: Int) async throws {
        let page = try await Page()
        try await page.click(y: CGFloat(y))
        try await page.wait(3000) { !page.opened.isEmpty }
        #expect(page.opened.map(\.name) == [y == 75 ? "blank.html" : "opened.html"])
        #expect(page.opened.first?.place == .newTab(inBackground: false))
        #expect(page.tab.title == "Ready")
    }

    @Test(arguments: ["blank.click()", "window.open('opened.html')", "open.click()"])
    func aScriptCannotOpenATab(script: String) async throws {
        let page = try await Page()
        // Later, because `evaluateJavaScript` itself counts as a gesture for about a second.
        _ = try await page.tab.webView.evaluateJavaScript("setTimeout(() => { \(script) }, 1500); 1")
        try await page.wait(3500)
        #expect(page.opened.isEmpty)
    }

    @Test func aMailLinkStillAsksInThisTab() async throws {
        let page = try await Page()
        try await page.click(y: 175)
        try await page.wait(3000) { page.tab.pendingExternalScheme != nil }
        #expect(page.tab.pendingExternalScheme?.url.absoluteString == "mailto:a@example.com")
        #expect(page.opened.isEmpty)
    }

    // These hand Nameless's menu code a menu like WebKit's, with WebKit's own item names, recorded from its
    // real menus on 15 Dec 2026. A real menu cannot be opened here: in a test process it ends the test run.

    @MainActor final class Recorder: NSObject {
        var calls = 0
        @objc func run(_ sender: Any?) { calls += 1 }
    }

    private func webKitMenu(_ ids: [String], _ recorder: Recorder) -> NSMenu {
        let menu = NSMenu()
        for id in ids {
            let item = NSMenuItem(title: id, action: #selector(Recorder.run(_:)), keyEquivalent: "")
            item.identifier = NSUserInterfaceItemIdentifier("WKMenuItemIdentifier" + id)
            item.target = recorder
            menu.addItem(item)
        }
        return menu
    }

    private func choose(_ title: String, in menu: NSMenu) throws {
        let item = try #require(menu.items.first { $0.title == title }, "\(title) is in the menu")
        NSApp.sendAction(try #require(item.action), to: item.target, from: item)
    }

    @Test func aLinksMenuOpensInANewTabBehindAndLosesWhatLeaves() async throws {
        let page = try await Page()
        let recorder = Recorder()
        let menu = webKitMenu(["OpenLink", "OpenLinkInNewWindow", "DownloadLinkedFile", "CopyLink", "ShareMenu"], recorder)
        page.tab.editMenu(menu)
        let titles = menu.items.filter { !$0.isSeparatorItem }.map(\.title)
        #expect(titles == ["OpenLink", "Open Link in New Tab", "Open Link in New Window", "Download Linked File", "CopyLink"])
        try choose("Open Link in New Tab", in: menu)
        #expect(recorder.calls == 1, "WebKit's own item ran, which asks for a new web view")
        #expect(page.tab.nextOpenPlace == .newTab(inBackground: true))
    }

    @Test func aLinksMenuOpensInANewWindowThroughWebKit() async throws {
        let page = try await Page()
        let recorder = Recorder()
        let menu = webKitMenu(["OpenLink", "OpenLinkInNewWindow", "DownloadLinkedFile", "CopyLink", "ShareMenu"], recorder)
        page.tab.editMenu(menu)
        try choose("Open Link in New Window", in: menu)
        #expect(recorder.calls == 1, "WebKit's own item ran, which asks for a new web view")
        #expect(page.tab.nextOpenPlace == .newWindow)
    }

    @Test func imagesGetANewTabAndADownloadOfTheirOwn() async throws {
        let page = try await Page()
        let menu = webKitMenu(["OpenImageInNewWindow", "DownloadImage", "CopyImage", "CopySubject", "RevealImage", "ShareMenu"], Recorder())
        page.tab.editMenu(menu)
        let titles = menu.items.filter { !$0.isSeparatorItem }.map(\.title)
        #expect(titles == ["Open Image in New Tab", "Download Image", "CopyImage", "CopySubject"])
    }

    @Test func downloadingFromTheMenuGoesThroughTheChecks() async throws {
        let page = try await Page()
        let menu = webKitMenu(["OpenLink", "OpenLinkInNewWindow", "DownloadLinkedFile", "CopyLink"], Recorder())
        page.tab.editMenu(menu)
        page.tab.contextTarget = ContextTarget(link: URL(string: "\(StringSchemeHandler.scheme)://test/plain.html"))
        try choose("Download Linked File", in: menu)
        // WebKit cannot download from the offline test address ("unsupported URL", checked 15 Dec 2026), so
        // this shows the file reached Nameless's own list, which asks before saving (DownloadTests).
        try await page.wait(4000) { !page.center.items.isEmpty }
        #expect(page.center.items.count == 1)
    }

    @Test func noMenuDownloadWhileTheVPNIsDown() async throws {
        let page = try await Page()
        page.registry.apply(.blocked([.invalidated]))
        let menu = webKitMenu(["OpenLink", "OpenLinkInNewWindow", "DownloadLinkedFile", "CopyLink"], Recorder())
        page.tab.editMenu(menu)
        page.tab.contextTarget = ContextTarget(link: URL(string: "\(StringSchemeHandler.scheme)://test/plain.html"))
        try choose("Download Linked File", in: menu)
        try await page.wait(1500)
        #expect(page.center.items.isEmpty)
    }

    @Test func aPageCannotSlipAnotherKindOfLinkIn() async throws {
        let page = try await Page()
        for address in ["javascript:alert(1)", "data:text/html,hi", "file:///etc/hosts", "mailto:a@example.com"] {
            #expect(page.tab.web(URL(string: address)!) == nil, "\(address)")
        }
    }

    @Test func selectedWordsAreSearchedWithTheUsersEngine() async throws {
        let page = try await Page()
        let recorder = Recorder()
        let menu = webKitMenu(["LookUp", "Translate", "SearchWeb", "Copy", "CopyLinkWithHighlight", "ShareMenu", "SpeechMenu"], recorder)
        page.tab.editMenu(menu)
        let titles = menu.items.filter { !$0.isSeparatorItem }.map(\.title)
        #expect(titles == ["Search with DuckDuckGo", "Copy", "CopyLinkWithHighlight", "SpeechMenu"])
        page.tab.contextTarget = ContextTarget(selection: "  quiet words here ")
        try choose("Search with DuckDuckGo", in: menu)
        #expect(page.searched == ["quiet words here"])
        #expect(recorder.calls == 0, "nothing of WebKit's ran")
    }

    @Test func withSearchOffThereIsNoSearchItem() async throws {
        let page = try await Page()
        page.tab.searchEngineName = { nil }
        let menu = webKitMenu(["LookUp", "SearchWeb", "Copy"], Recorder())
        page.tab.editMenu(menu)
        #expect(menu.items.map(\.title) == ["Copy"])
    }
}
