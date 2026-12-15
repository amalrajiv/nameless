import AppKit
import GuardianTestSupport
import NetworkGuardian
import SessionIsolation
import Testing
import WebKit
@testable import BrowserCore

@Suite("When the address bar folds away")
struct BarFoldingTests {
    private func scroll(_ bar: inout BarFolding, _ delta: Double, page: Double = 0, inner: Double = 0) {
        let couldMove = bar.shouldLook(afterScrolling: delta)
        if !bar.comesBack(), couldMove { _ = bar.look(at: .init(page: page, inner: inner), barHeight: 60) }
    }

    @Test func foldsOnlyOnceThereIsEnoughAboveToKeepTheTextInPlace() {
        var bar = BarFolding()
        scroll(&bar, 30, page: 30)
        #expect(!bar.isFolded)
        scroll(&bar, 30, page: 60)
        #expect(bar.isFolded)
    }

    @Test func aPageThatDoesNotScrollKeepsTheBar() {
        var bar = BarFolding()
        for _ in 0..<50 { scroll(&bar, 20) }
        #expect(!bar.isFolded)
    }

    @Test func comesBackAfterScrollingUpABitOrReachingTheTop() {
        var bar = BarFolding()
        scroll(&bar, 100, page: 500)
        scroll(&bar, -20, page: 480)
        #expect(bar.isFolded, "a small nudge is not enough")
        scroll(&bar, -25, page: 455)
        #expect(!bar.isFolded)

        scroll(&bar, 100, page: 500)
        scroll(&bar, -5, page: 0)
        #expect(!bar.isFolded, "at the top")
    }

    @Test func anAreaInsideThePageCounts() {
        var bar = BarFolding()
        scroll(&bar, 80, inner: 80)
        #expect(bar.isFolded)
    }

    @Test func changingDirectionStartsOver() {
        var bar = BarFolding()
        for _ in 0..<20 { scroll(&bar, 30, page: 300); scroll(&bar, -30, page: 270) }
        #expect(!bar.isFolded)
        scroll(&bar, 60, page: 330)
        for _ in 0..<20 { scroll(&bar, -30, page: 300); scroll(&bar, 30, page: 330) }
        #expect(bar.isFolded)
    }
}

/// The same in a real web view, offline. The window is never shown.
@Suite("The bar and a real page", .serialized)
@MainActor
struct BarFoldingPageTests {
    @MainActor final class Pages: NSObject, WKURLSchemeHandler {
        func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
            let url = task.request.url!
            let text = (0..<200).map { "<p id=p\($0)>Line \($0)</p>" }.joined()
            let html = switch url.path {
            case "/short.html": "<title>Ready</title><p>Short"
            case "/swaps.html": "<title>Ready</title><body style='margin:0'><div id=a style='height:4000px;background:#eee'></div><script>onclick=()=>{history.pushState({}, '', 'swapped.html');a.style.height='900px';scrollTo(0,0)}</script>"
            case "/moves.html": "<title>Ready</title><style>html{scroll-behavior:smooth}</style>\(text)<script>onload=()=>scrollTo(0,2000)</script>"
            default: "<title>Ready</title><style>html{scroll-behavior:smooth}</style><div id=head style='position:sticky;top:0;height:40px'>Head</div>\(text)"
            }
            let data = Data(html.utf8)
            task.didReceive(URLResponse(url: url, mimeType: "text/html", expectedContentLength: data.count, textEncodingName: "utf-8"))
            task.didReceive(data)
            task.didFinish()
        }
        func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}
    }

    private let tab: BrowserTabController
    private let guardian = NetworkGuardian.withFake(FakeTunnel())
    private let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)

    init() async throws {
        _ = NSApplication.shared
        let registry = CapsuleRegistry(latch: guardian.latch)
        registry.apply(await guardian.refresh())
        tab = try BrowserTabController(
            capsule: registry.makeCapsule(), latch: guardian.latch, ruleLists: [],
            scope: .offlineHarness(scheme: StringSchemeHandler.scheme), schemeHandlers: [StringSchemeHandler.scheme: Pages()]
        )
        window.isReleasedWhenClosed = false
        window.contentView = tab.webView
        tab.leaveRoom(side: 200, bar: 60)
    }

    private func open(_ path: String) async throws {
        tab.load(URL(string: "\(StringSchemeHandler.scheme)://test/\(path)")!)
        for _ in 0..<200 where tab.title.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        try await Task.sleep(for: .milliseconds(200))
    }

    private func number(_ script: String) async -> Double { (try? await tab.webView.evaluateJavaScript(script) as? Double) ?? .nan }

    private func wheel(_ distance: Int32, times: Int = 1) async throws {
        for _ in 0..<times {
            let event = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -distance, wheel2: 0, wheel3: 0))
            tab.webView.scrollWheel(with: try #require(NSEvent(cgEvent: event)))
            try await Task.sleep(for: .milliseconds(30))
        }
        try await Task.sleep(for: .milliseconds(300))
    }

    /// Where a line is in the window, counted from the top.
    private func place(of id: String) async -> Double {
        await number("document.getElementById('\(id)').getBoundingClientRect().top") + Double(tab.webView.obscuredContentInsets.top)
    }

    @Test func thePageIsLaidOutBesideTheSidebarAndBelowTheBar() async throws {
        try await open("long.html")
        #expect(await number("innerWidth") == 700)
        #expect(await number("innerHeight") == 540)
    }

    @Test func theTextStaysInPlaceWhenTheBarFoldsAndReturns() async throws {
        try await open("long.html")
        try await wheel(20, times: 12)
        #expect(tab.isBarFolded)
        #expect(await number("innerHeight") == 600, "the page has the whole height")
        #expect(await number("document.getElementById('head').getBoundingClientRect().top") == 0, "the site's own header is at the top")
        // 240 points scrolled and 60 given back, whatever the page's own idea of smooth scrolling.
        #expect(await number("scrollY") == 180)

        let before = await place(of: "p30")
        tab.showBar()
        try await Task.sleep(for: .milliseconds(300))
        #expect(!tab.isBarFolded)
        #expect(await place(of: "p30") == before)
    }

    @Test func scrollingUpBringsItBack() async throws {
        try await open("long.html")
        try await wheel(20, times: 12)
        #expect(tab.isBarFolded)
        try await wheel(-20, times: 3)
        #expect(!tab.isBarFolded)
    }

    private func press(_ keyCode: UInt16, _ character: Int) throws {
        window.makeFirstResponder(tab.webView)
        let text = String(UnicodeScalar(UInt32(character))!)
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            let event = try #require(NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: [.function], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: keyCode))
            if type == .keyDown { tab.webView.keyDown(with: event) } else { tab.webView.keyUp(with: event) }
        }
    }

    /// Found on Wikipedia, 15 Dec 2026: a click just before, and a page that glides, kept the bar over the text.
    @Test func pageDownFoldsItAndPageUpBringsItBack() async throws {
        var reached: [Double] = []
        for keeps in [true, false] {
            try await open("long.html")
            tab.keepsBar = keeps
            let click = try #require(NSEvent.mouseEvent(
                with: .leftMouseUp, location: NSPoint(x: 500, y: 200), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 0))
            tab.webView.mouseUp(with: click)
            try press(121, NSPageDownFunctionKey) // one: WebKit sometimes merges two quick ones
            try await Task.sleep(for: .milliseconds(2000))
            #expect(tab.isBarFolded == !keeps)
            reached.append(await number("scrollY") + (keeps ? 0 : 60))
        }
        #expect(reached[0] > 200 && abs(reached[0] - reached[1]) < 2, "folding must not cut the glide short: \(reached)")
        try press(116, NSPageUpFunctionKey)
        try await Task.sleep(for: .milliseconds(2000))
        #expect(!tab.isBarFolded)
    }

    @Test func clickingAPageThatIsStillDoesNothing() async throws {
        try await open("long.html")
        try press(53, 0x1B) // Escape
        try press(125, NSDownArrowFunctionKey)
        try await Task.sleep(for: .milliseconds(900))
        #expect(!tab.isBarFolded, "one line down is not enough")
    }

    /// Mice with notches: WebKit makes the page glide between them.
    @Test func aNotchedWheelScrollsAsFarAsWithoutTheBar() async throws {
        var reached: [Double] = []
        for keeps in [true, false] {
            try await open("long.html")
            tab.keepsBar = keeps
            for _ in 0..<8 {
                let event = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: -3, wheel2: 0, wheel3: 0))
                tab.webView.scrollWheel(with: try #require(NSEvent(cgEvent: event)))
                try await Task.sleep(for: .milliseconds(60))
            }
            try await Task.sleep(for: .milliseconds(900))
            #expect(tab.isBarFolded == !keeps)
            reached.append(await number("scrollY") + (keeps ? 0 : 60))
        }
        #expect(abs(reached[0] - reached[1]) < 2, "\(reached)")
    }

    /// GitHub, 15 Dec 2026: the bar stayed away until the page had time to answer.
    @Test func aBusyPageCannotHoldTheBarBack() async throws {
        try await open("long.html")
        try await wheel(20, times: 30)
        #expect(tab.isBarFolded)
        _ = try await tab.webView.evaluateJavaScript("setTimeout(() => { const end = Date.now() + 1500; while (Date.now() < end); }, 0); 1")
        try await Task.sleep(for: .milliseconds(50))
        let began = ContinuousClock.now
        for _ in 0..<3 {
            let event = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 20, wheel2: 0, wheel3: 0))
            tab.webView.scrollWheel(with: try #require(NSEvent(cgEvent: event)))
        }
        #expect(!tab.isBarFolded)
        #expect(ContinuousClock.now - began < .milliseconds(200))
    }

    @Test func nearTheTopThePageGlidesBelowTheBar() async throws {
        try await open("long.html")
        let atFirst = await place(of: "head")
        try await wheel(20, times: 12)
        #expect(tab.isBarFolded)
        _ = try await tab.webView.evaluateJavaScript("scrollTo({ top: 0, behavior: 'instant' }); 1")
        try await Task.sleep(for: .milliseconds(100))
        try await wheel(-20, times: 1)
        try await Task.sleep(for: .milliseconds(1200))
        #expect(!tab.isBarFolded)
        #expect(await number("scrollY") == 0)
        #expect(await place(of: "head") == atFirst, "all of the page is below the bar")
    }

    /// GitHub, 15 Dec 2026: the new page's top was cut off.
    @Test func aSiteThatSwapsItsPageOnAClickDoesNotMoveTheBar() async throws {
        try await open("swaps.html")
        try await wheel(20, times: 20)
        #expect(tab.isBarFolded)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try #require(NSEvent.mouseEvent(
                with: type, location: NSPoint(x: 500, y: 200), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            if type == .leftMouseDown { tab.webView.mouseDown(with: event) } else { tab.webView.mouseUp(with: event) }
        }
        try await Task.sleep(for: .milliseconds(1500))
        #expect(await number("document.getElementById('a').offsetHeight") == 900, "the page swapped")
        #expect(tab.isBarFolded)
        #expect(await number("scrollY") == 0, "nothing of the new page is cut off")
    }

    @Test func aShortPageKeepsTheBar() async throws {
        try await open("short.html")
        try await wheel(20, times: 10)
        #expect(!tab.isBarFolded)
    }

    @Test func aPageCannotFoldItByScrollingItself() async throws {
        try await open("moves.html")
        _ = try await tab.webView.evaluateJavaScript("for (let i = 0; i < 20; i++) { scrollBy(0, 100); document.dispatchEvent(new WheelEvent('wheel', { deltaY: 100, bubbles: true })); dispatchEvent(new Event('scroll')) } 1")
        try await Task.sleep(for: .milliseconds(800))
        #expect(await number("scrollY") > 0)
        #expect(!tab.isBarFolded)
    }

    @Test func aNewPageStartsWithTheBar() async throws {
        try await open("long.html")
        try await wheel(20, times: 12)
        #expect(tab.isBarFolded)
        try await open("short.html")
        #expect(!tab.isBarFolded)
        #expect(tab.webView.obscuredContentInsets.top == 60)
    }

    @Test func aTabTakesTheBarAsItIs() async throws {
        try await open("long.html")
        _ = try await tab.webView.evaluateJavaScript("scrollTo({ top: 900, behavior: 'instant' }); 1")
        tab.takeBar(folded: true)
        try await Task.sleep(for: .milliseconds(200))
        #expect(tab.isBarFolded && tab.webView.obscuredContentInsets.top == 0)
        #expect(await number("scrollY") == 900, "what was at the start of the page's room still is")
        try await wheel(-20, times: 3)
        #expect(!tab.isBarFolded)
    }

    @Test func typingInTheBarKeepsIt() async throws {
        try await open("long.html")
        tab.keepsBar = true
        try await wheel(20, times: 12)
        #expect(!tab.isBarFolded)
    }

    @Test func aLaterZoomStillKeepsTheTextInPlace() async throws {
        try await open("long.html")
        tab.zoomIn(); tab.zoomIn()
        try await Task.sleep(for: .milliseconds(200))
        try await wheel(20, times: 20)
        #expect(tab.isBarFolded)
        let before = await place(of: "p10") // at 1.25 the numbers are the page's own points
        let top = Double(tab.webView.obscuredContentInsets.top)
        tab.showBar()
        try await Task.sleep(for: .milliseconds(300))
        let after = await number("document.getElementById('p10').getBoundingClientRect().top")
        #expect(abs((after * tab.zoom + 60) - ((before - top) * tab.zoom + top)) < 1.5)
    }
}
