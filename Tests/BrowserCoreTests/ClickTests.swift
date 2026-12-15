import AppKit
import GuardianTestSupport
import NetworkGuardian
import SessionIsolation
import Testing
import WebKit
@testable import BrowserCore

/// Who clicked? WebKit reports a click made by a script as `.linkActivated`, like a real one (found
/// 14 Dec 2026). Only the user's own click on the link may bring up the question about opening
/// another app (PD-05).
@Suite("Real and scripted clicks (PD-05)", .serialized)
@MainActor
struct ClickTests {
    @MainActor final class Pages: NSObject, WKURLSchemeHandler {
        static let html = """
        <!doctype html><title>Ready</title><body style="margin:0"><style>a { display: block; width: 400px; height: 50px }</style>
        <a id=mail href="mailto:a@example.com">mail</a>
        <a id=blank href="mailto:b@example.com" target=_blank>mail, new window</a>
        <a id=next href="next.html" target=_blank>page, new window</a>
        <form id=form action="mailto:c@example.com"><button id=send style="display:block;width:400px;height:50px">send</button></form>
        """
        func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
            let data = Data(Self.html.utf8)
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

        init() async throws {
            _ = NSApplication.shared
            let guardian = NetworkGuardian.withFake(FakeTunnel())
            registry = CapsuleRegistry(latch: guardian.latch)
            registry.apply(await guardian.refresh())
            tab = try BrowserTabController(
                capsule: registry.makeCapsule(), latch: guardian.latch, ruleLists: [],
                scope: .offlineHarness(scheme: StringSchemeHandler.scheme),
                schemeHandlers: [StringSchemeHandler.scheme: Pages()]
            )
            // Never shown: the events go straight to the web view, and the user may be working.
            window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 500, height: 400), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = tab.webView
            tab.load(URL(string: "\(StringSchemeHandler.scheme)://test/index.html")!)
            for _ in 0..<100 where tab.title != "Ready" { try await Task.sleep(for: .milliseconds(20)) }
            #expect(tab.title == "Ready")
        }

        isolated deinit { window.close() }

        func wait(_ milliseconds: Int, until done: () -> Bool = { false }) async throws {
            for _ in 0..<(milliseconds / 20) where !done() { try await Task.sleep(for: .milliseconds(20)) }
        }

        /// Later, because `evaluateJavaScript` itself counts as a gesture for about a second.
        func script(_ js: String) async throws {
            _ = try await tab.webView.evaluateJavaScript("setTimeout(() => { \(js) }, 1500); 1")
        }

        /// A mouse click at `y` points from the top of the page.
        func click(y: CGFloat) async throws {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try #require(NSEvent.mouseEvent(
                    with: type, location: NSPoint(x: 20, y: tab.webView.bounds.height - y), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 1, clickCount: 1, pressure: 1))
                if type == .leftMouseDown { tab.webView.mouseDown(with: event) } else { tab.webView.mouseUp(with: event) }
                try await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    @Test(arguments: [
        "mail.click()",
        "mail.dispatchEvent(new MouseEvent('click', {button: 1, buttons: 1, detail: 1, bubbles: true, cancelable: true}))",
        "send.click()", "form.submit()", "form.requestSubmit()",
        "blank.click()",
        "location = 'mailto:d@example.com'",
    ])
    func aScriptCannotAskToOpenAnotherApp(script: String) async throws {
        let page = try await Page()
        try await page.script(script)
        try await page.wait(4000) { page.tab.pendingExternalScheme != nil || page.tab.failure != nil }
        #expect(page.tab.pendingExternalScheme == nil)
    }

    /// A real click somewhere else on the page is not a click on the link, not even when replayed.
    @Test(arguments: ["mail.click()", "mail.dispatchEvent(event)", "setTimeout(() => mail.dispatchEvent(event), 300)"])
    func aRealClickElsewhereCannotBeBorrowed(script: String) async throws {
        let page = try await Page()
        _ = try await page.tab.webView.evaluateJavaScript("""
        window.real = 0; addEventListener('click', event => { if (event.isTrusted) { real++; \(script) } }, {once: true}); 1
        """)
        try await page.wait(1500)
        try await page.click(y: 330) // empty part of the page
        try await page.wait(2500) { page.tab.pendingExternalScheme != nil || page.tab.failure != nil }
        #expect(try await page.tab.webView.evaluateJavaScript("real") as? Int == 1, "the page must have seen the real click")
        #expect(page.tab.pendingExternalScheme == nil)
    }

    @Test(arguments: [(y: 25, address: "mailto:a@example.com"), (y: 75, address: "mailto:b@example.com"), (y: 175, address: "mailto:c@example.com?")])
    func theUsersOwnClickAsks(y: Int, address: String) async throws {
        let page = try await Page()
        try await page.click(y: CGFloat(y))
        try await page.wait(4000) { page.tab.pendingExternalScheme != nil }
        #expect(page.tab.pendingExternalScheme?.url.absoluteString == address)
    }

    @Test func theReturnKeyCountsAsAClick() async throws {
        let page = try await Page()
        _ = try await page.tab.webView.evaluateJavaScript("mail.focus(); 1")
        page.window.makeFirstResponder(page.tab.webView)
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            let event = try #require(NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: page.window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
                isARepeat: false, keyCode: 36))
            if type == .keyDown { page.tab.webView.keyDown(with: event) } else { page.tab.webView.keyUp(with: event) }
        }
        try await page.wait(4000) { page.tab.pendingExternalScheme != nil }
        #expect(page.tab.pendingExternalScheme?.scheme == "mailto")
    }

    /// A link to a new window opens in a new tab of Nameless's own, only after the user's own click (D-045).
    /// That relies on WebKit refusing new windows without a gesture.
    @Test func aScriptCannotOpenANewWindowLink() async throws {
        let page = try await Page()
        var opened: [URL] = []
        page.tab.onOpen = { url, _ in opened.append(url) }
        try await page.script("next.click()")
        try await page.wait(4000) { !opened.isEmpty || page.tab.committedURL?.lastPathComponent == "next.html" }
        #expect(opened.isEmpty)
        #expect(page.tab.committedURL?.lastPathComponent == "index.html")
        try await page.click(y: 125)
        try await page.wait(4000) { !opened.isEmpty }
        #expect(opened.map(\.lastPathComponent) == ["next.html"], "the user's own click does")
    }
}
