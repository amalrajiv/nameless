import AppKit
import GuardianTestSupport
import NetworkGuardian
import PDFKit
import SessionIsolation
import Testing
import WebKit
@testable import BrowserCore

/// Message boxes, uploads, find and zoom in a real web view, offline.
@Suite("Page requests: messages, uploads, find, zoom", .serialized)
@MainActor
struct PageRequestTests {
    @MainActor final class Pages: NSObject, WKURLSchemeHandler {
        func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
            let url = task.request.url!
            let html: String
            switch url.path {
            case "/frame.html": html = "<script>top.postMessage(confirm('from the frame') ? 'frame yes' : 'frame no', '*')</script>"
            case "/framed.html": html = "<title>Ready</title><script>addEventListener('message', e => document.title = e.data)</script><iframe src='\(StringSchemeHandler.scheme)://other/frame.html'></iframe>"
            default: html = """
                <!doctype html><title>Ready</title><body style="margin:0">
                <input id=one type=file style="display:block;width:400px;height:50px">
                <input id=many type=file multiple style="display:block;width:400px;height:50px">
                <input id=folder type=file webkitdirectory style="display:block;width:400px;height:50px">
                <p>The fox met another fox. No FOXES here? <b>End</b></p>
                """
            }
            let data = Data(html.utf8)
            task.didReceive(URLResponse(url: url, mimeType: "text/html", expectedContentLength: data.count, textEncodingName: "utf-8"))
            task.didReceive(data)
            task.didFinish()
        }
        func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}
    }

    @MainActor final class Page {
        let tab: BrowserTabController
        let guardian: NetworkGuardian
        let registry: CapsuleRegistry
        let window: NSWindow

        init(_ path: String = "index.html") async throws {
            _ = NSApplication.shared
            guardian = NetworkGuardian.withFake(FakeTunnel())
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
            tab.load(URL(string: "\(StringSchemeHandler.scheme)://test/\(path)")!)
            try await wait { self.tab.committedURL != nil && !self.tab.title.isEmpty }
        }

        isolated deinit { window.close() }

        func wait(_ milliseconds: Int = 4000, _ done: () -> Bool) async throws {
            for _ in 0..<(milliseconds / 20) where !done() { try await Task.sleep(for: .milliseconds(20)) }
        }

        func js(_ script: String) async throws -> Any? { try await tab.webView.evaluateJavaScript(script) }
        /// Runs after this returns, because a message box stops the page until it is answered.
        func later(_ script: String) async throws { _ = try await js("setTimeout(() => { \(script) }, 0); 1") }

        func click(y: CGFloat) async throws {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try #require(NSEvent.mouseEvent(
                    with: type, location: NSPoint(x: 30, y: tab.webView.bounds.height - y), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 1, clickCount: 1, pressure: 1))
                if type == .leftMouseDown { tab.webView.mouseDown(with: event) } else { tab.webView.mouseUp(with: event) }
                try await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    // MARK: Message boxes

    @Test func theAnswerReachesThePage() async throws {
        let page = try await Page()
        for (script, kind, answer, result) in [
            ("document.title = 'a ' + alert('hi')", PageDialog.Kind.alert, PageDialogAnswer.ok(nil), "a undefined"),
            ("document.title = 'c ' + confirm('sure?')", .confirm, .ok(nil), "c true"),
            ("document.title = 'd ' + confirm('sure?')", .confirm, .cancel, "d false"),
            ("document.title = 'p ' + prompt('name?', 'x')", .prompt(defaultText: "x"), .ok("typed"), "p typed"),
            ("document.title = 'q ' + prompt('name?')", .prompt(defaultText: ""), .cancel, "q null"),
        ] {
            try await page.later(script)
            try await page.wait { page.tab.pendingDialog != nil }
            let dialog = try #require(page.tab.pendingDialog)
            #expect(dialog.kind == kind && dialog.origin.hasSuffix("test"))
            page.tab.answerDialog(id: UUID(), answer)
            #expect(page.tab.pendingDialog != nil, "an answer to another box is ignored")
            page.tab.answerDialog(id: dialog.id, answer)
            try await page.wait { page.tab.title == result }
            #expect(page.tab.title == result)
        }
    }

    @Test func messageBoxesCanBeStopped() async throws {
        let page = try await Page()
        try await page.later("for (let i = 0; i < 50; i++) alert(i); document.title = 'free'")
        try await page.wait { page.tab.pendingDialog != nil }
        let first = try #require(page.tab.pendingDialog)
        #expect(!first.canBeSilenced)
        page.tab.answerDialog(id: first.id, .ok(nil))
        try await page.wait { page.tab.pendingDialog != nil }
        let second = try #require(page.tab.pendingDialog)
        #expect(second.canBeSilenced)
        page.tab.answerDialog(id: second.id, .ok(nil), silence: true)
        try await page.wait { page.tab.title == "free" }
        #expect(page.tab.title == "free" && page.tab.pendingDialog == nil)

        // Reloading does not bring them back.
        page.tab.reload()
        try await page.wait { page.tab.title == "Ready" }
        try await page.later("document.title = 'again ' + confirm('please')")
        try await page.wait { page.tab.title == "again false" }
        #expect(page.tab.title == "again false")
    }

    @Test func aFrameFromAnotherSiteCannotSpeakForThePage() async throws {
        let page = try await Page("framed.html")
        try await page.wait { page.tab.title == "frame no" || page.tab.pendingDialog != nil }
        #expect(page.tab.pendingDialog == nil)
        #expect(page.tab.title == "frame no")
    }

    @Test func theTunnelClosingAnswersForTheUser() async throws {
        let page = try await Page()
        try await page.later("document.title = 'x ' + confirm('sure?')")
        try await page.wait { page.tab.pendingDialog != nil }
        await page.guardian.invalidate(.networkPathChanged)
        page.registry.apply(.blocked([.invalidated]))
        #expect(page.tab.pendingDialog == nil)
        try await page.wait { page.tab.title == "x false" }
        #expect(page.tab.title == "x false")
    }

    @Test func messagesAreShortenedAndUnscrambled() {
        #expect(PageDialog.clean("pay \u{202E}gnp.exe\u{200B}") == "pay gnp.exe")
        #expect(PageDialog.clean("one\ntwo") == "one\ntwo")
        #expect(PageDialog.clean(String(repeating: "a", count: 5000)).count == PageDialog.maxLength + 1)
        #expect(PageDialog.clean(String(repeating: "\n", count: 500)).filter { $0 == "\n" }.count < PageDialog.maxLines)
    }

    // MARK: Uploads

    @Test(arguments: [(y: 25, id: "one", multiple: false, folder: false), (y: 75, id: "many", multiple: true, folder: false), (y: 125, id: "folder", multiple: false, folder: true)])
    func aPageGetsOnlyTheFilesTheUserPicks(y: Int, id: String, multiple: Bool, folder: Bool) async throws {
        let page = try await Page()
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("nameless-upload-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let file = home.appendingPathComponent("letter.txt")
        try Data("dear you".utf8).write(to: file)

        try await page.click(y: CGFloat(y))
        try await page.wait { page.tab.pendingUpload != nil }
        let prompt = try #require(page.tab.pendingUpload)
        #expect(prompt.allowsMultiple == multiple && prompt.wantsFolder == folder && prompt.page == nil && prompt.site.hasSuffix("test"))
        page.tab.answerUpload(id: prompt.id, files: [folder ? home : file])
        _ = try await page.js("\(id).onchange = null; const t = setInterval(() => { if (\(id).files.length) { clearInterval(t); \(id).files[0].text().then(x => document.title = \(id).files[0].name + ': ' + x) } }, 50); 1")
        try await page.wait { page.tab.title == "letter.txt: dear you" }
        #expect(page.tab.title == "letter.txt: dear you")
        #expect(try await page.js("\(id).value") as? String == "C:\\fakepath\\letter.txt", "the page does not learn where it was")
    }

    @Test func cancellingGivesThePageNothing() async throws {
        let page = try await Page()
        try await page.click(y: 25)
        try await page.wait { page.tab.pendingUpload != nil }
        page.tab.answerUpload(id: try #require(page.tab.pendingUpload).id, files: nil)
        try await page.wait(300) { false }
        #expect(try await page.js("one.files.length") as? Int == 0)
    }

    @Test func aScriptCannotAskForFiles() async throws {
        let page = try await Page()
        _ = try await page.js("setTimeout(() => one.click(), 1500); 1")
        try await page.wait(3500) { page.tab.pendingUpload != nil }
        #expect(page.tab.pendingUpload == nil)
    }

    // MARK: Find and zoom

    @Test func findGoesRoundThePage() async throws {
        let page = try await Page()
        func selected() async throws -> String? { try await page.js("getSelection().toString() + '@' + getSelection().anchorOffset") as? String }
        #expect(await page.tab.find("fox"))
        let first = try await selected()
        #expect(first == "fox@4")
        #expect(await page.tab.find("fox", restart: true))
        #expect(try await selected() == first, "typing on looks again from the same place")
        #expect(await page.tab.find("fox"))
        #expect(try await selected() == "fox@20")
        #expect(await page.tab.find("fox"))
        #expect(try await selected()?.hasPrefix("FOX@") == true, "capitals do not matter")
        #expect(await page.tab.find("fox"))
        #expect(try await selected() == first)
        #expect(await page.tab.find("fox", backwards: true))
        #expect(try await selected()?.hasPrefix("FOX@") == true)
        #expect(await !page.tab.find("badger"))
        #expect(await !page.tab.find(""))
    }

    @Test func aPageIsSavedAsAPDFWithItsText() async throws {
        let page = try await Page()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("nameless-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(page.tab.suggestedPDFName == "Ready.pdf")
        #expect(await page.tab.savePDF(to: file))
        let document = try #require(PDFDocument(url: file))
        #expect(document.pageCount == 1 && document.string?.contains("The fox met another fox") == true)
        await page.guardian.invalidate(.networkPathChanged)
        page.registry.apply(.blocked([.invalidated]))
        #expect(await !page.tab.savePDF(to: file), "not while browsing is blocked")
    }

    @Test func zoomMovesInStepsAndStops() async throws {
        let page = try await Page()
        page.tab.zoomIn()
        #expect(page.tab.zoom == 1.1 && page.tab.webView.pageZoom == 1.1)
        for _ in 0..<30 { page.tab.zoomIn() }
        #expect(page.tab.zoom == 3)
        for _ in 0..<30 { page.tab.zoomOut() }
        #expect(page.tab.zoom == 0.5)
        page.tab.resetZoom()
        #expect(page.tab.webView.pageZoom == 1)
    }
}

@Suite("Search from the address bar (APP-03)")
struct SearchTests {
    func go(_ text: String, _ engine: SearchEngine? = .duckDuckGo) -> String {
        switch URLIntake.interpretTyped(text, engine: engine) {
        case .success(let url): return url.absoluteString
        case .failure(let rejection): return "refused: \(rejection)"
        }
    }

    @Test(arguments: [
        ("example.com", "https://example.com"), ("http://example.com/a b", "refused: malformed"),
        ("https://example.com/?q=a", "https://example.com/?q=a"), ("example.com:8443/x", "https://example.com:8443/x"),
    ])
    func addressesStayAddresses(text: String, result: String) { #expect(go(text) == result) }

    @Test(arguments: [
        ("weather", "weather"), ("cheap  flights\n to rome", "cheap%20flights%20to%20rome"), ("what is example.com", "what%20is%20example.com"),
        ("C++ & C#", "C%2B%2B%20%26%20C%23"), ("?localhost", "localhost"), ("? 1+1=2", "1%2B1%3D2"), ("caf\u{e9} \u{1F600}", "caf%C3%A9%20%F0%9F%98%80"),
    ])
    func wordsAreSearched(text: String, query: String) { #expect(go(text) == "https://duckduckgo.com/?q=" + query) }

    /// These can reveal something about the user's network, or hold a password.
    @Test(arguments: ["localhost", "localhost:3000", "192.168.1.1", "router.local", "intranet/wiki", "nas:8080", "me:secret@example.com",
                      "someone@example.com", "file:///etc/passwd", "javascript:alert(1)", "https://localhost", "127", ""])
    func refusedAddressesAreNotSentToTheSearchEngine(text: String) { #expect(go(text).hasPrefix("refused")) }

    @Test func everyEngineGetsTheWordsOverHTTPS() throws {
        for engine in SearchEngine.allCases {
            let url = try #require(engine.url(for: "a&b c"))
            #expect(url.scheme == "https" && url.absoluteString.hasSuffix("=a%26b%20c"))
        }
        #expect(go("weather", nil) == "refused: searchIsOff")
        #expect(go("example.com", nil) == "https://example.com")
    }
}
