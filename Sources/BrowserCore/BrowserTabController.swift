public import AppKit
public import Foundation
public import Observation
public import WebKit
public import SessionIsolation
public import ContentShield
public import NetworkGuardian
import PermissionPolicy
import DownloadProtection
import Diagnostics

/// One tab: a web view in a capsule, plus the WebKit delegates that apply Nameless policy.
///
/// Every callback here comes from WebKit's WebContent process, which is assumed compromised
/// (spec §6.2). Callbacks never change security settings; they only allow, deny or cancel, and
/// every user-visible state is derived from committed navigations or Nameless's own decisions.
@MainActor
@Observable
public final class BrowserTabController: NSObject {
    public let capsule: Capsule
    public let webView: WKWebView
    @ObservationIgnored private let latch: GateLatch
    @ObservationIgnored let scope: NavigationScope
    @ObservationIgnored private var permissions = PermissionPolicy()
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []

    // MARK: Observable state for the shell

    /// Committed top-level URL. Set only when a navigation commits (UI-01).
    public private(set) var committedURL: URL?
    public private(set) var originDisplay: OriginDisplay?
    /// Page title. Shown in the tab strip only; the window title stays generic.
    public private(set) var title: String = ""
    public private(set) var isLoading = false
    public private(set) var progress: Double = 0
    public private(set) var canGoBack = false
    public private(set) var canGoForward = false
    public private(set) var isSuspended = false
    /// The last top-level failure, shown as a native error page. Cleared by the next navigation.
    public private(set) var failure: NavigationFailure?
    public private(set) var failedURL: URL?
    /// The last URL this tab was asked to load (address bar, queue or link), for Try Again.
    @ObservationIgnored private var lastRequestedURL: URL?

    public private(set) var pendingPermission: PermissionPrompt?
    public private(set) var pendingExternalScheme: ExternalSchemePrompt?
    public private(set) var pendingDownload: DownloadPrompt?
    public private(set) var pendingDialog: PageDialog?
    public private(set) var pendingUpload: UploadPrompt?
    /// Page zoom of this tab, 1 for actual size. Not saved.
    public private(set) var zoom: Double = 1
    /// The address bar is out of the page's way. The shell then shows the address elsewhere.
    public private(set) var isBarFolded = false
    /// The link under the pointer, as it reads now (D-045). Shown so the user sees where it leads.
    public internal(set) var hoveredLink: URL?
    /// A link the user chose to open elsewhere: a new tab, in front or behind, or a new window.
    @ObservationIgnored public var onOpen: ((URL, OpenPlace) -> Void)?
    /// Words chosen from the right-click menu, for the user's search engine.
    @ObservationIgnored public var onSearch: ((String) -> Void)?
    /// The user's search engine's name, or `nil` when search is off.
    @ObservationIgnored public var searchEngineName: (() -> String?)?
    @ObservationIgnored var contextTarget: ContextTarget?
    @ObservationIgnored var nextOpenPlace: OpenPlace?
    @ObservationIgnored var isReadingPointer = false

    /// A page has taken the whole screen (D-043).
    public private(set) var isFullScreen = false
    /// The page's background, for the space beside it.
    public private(set) var pageColor = NSColor.white

    // MARK: Room for the shell

    @ObservationIgnored private var folding = BarFolding()
    @ObservationIgnored private var isLooking = false
    @ObservationIgnored private var following: Task<Void, Never>?
    @ObservationIgnored private var lastPosition = BarFolding.Position()
    @ObservationIgnored private var sideInset = 0.0
    @ObservationIgnored private var barHeight = 0.0
    /// The user is typing in the bar: it stays.
    @ObservationIgnored public var keepsBar = false

    // MARK: Per-navigation bookkeeping

    @ObservationIgnored private var requestedHTTP = false
    @ObservationIgnored private var trustFailureSeen = false
    @ObservationIgnored private var permissionContinuation: CheckedContinuation<Bool, Never>?
    @ObservationIgnored private var dialogContinuation: CheckedContinuation<PageDialogAnswer, Never>?
    @ObservationIgnored private var uploadContinuation: CheckedContinuation<[URL]?, Never>?
    /// Message boxes shown since the tab last changed site, and whether the user has had enough.
    @ObservationIgnored private var dialogsShown = 0
    @ObservationIgnored private var dialogsSilenced = false
    @ObservationIgnored private var dialogSite: SecurityOriginKey?
    @ObservationIgnored private let exceptions: SiteExceptions
    /// Sites the user moved out of Lockdown, for this session (ISO-03).
    @ObservationIgnored private let relaxedSites: SiteExceptions
    /// Sites where the user turned JavaScript off, for this session (CS-06).
    @ObservationIgnored private let scriptlessSites: SiteExceptions
    @ObservationIgnored private var trackerLists: [WKContentRuleList] = []
    @ObservationIgnored private var blocksTrackers = true
    @ObservationIgnored private let downloads: DownloadCenter
    @ObservationIgnored private var downloadContinuation: CheckedContinuation<URL?, Never>?
    /// The download being decided on. Only one at a time.
    @ObservationIgnored private weak var undecidedDownload: DownloadItem?
    /// The load in progress was asked for by the user in Nameless itself (address bar, reload), so a
    /// file it turns into was asked for too. Ends when a page commits: what that page then does is
    /// its own doing.
    @ObservationIgnored private var loadIsUsers = false

    /// Creates the tab. Throws, creating nothing, unless the Network Guardian's gate is open.
    /// `scope`, `schemeHandlers` and `prepareStore` are for the DEBUG offline harness only;
    /// production uses the defaults.
    public init(
        capsule: Capsule,
        latch: GateLatch,
        ruleLists: [WKContentRuleList],
        scope: NavigationScope = .production,
        schemeHandlers: [String: any WKURLSchemeHandler] = [:],
        downloads: DownloadCenter? = nil,
        trackerLists: [WKContentRuleList] = [],
        exceptions: SiteExceptions? = nil,
        relaxedSites: SiteExceptions? = nil,
        scriptlessSites: SiteExceptions? = nil,
        prepareStore: ((WKWebsiteDataStore) throws -> Void)? = nil
    ) throws {
        self.downloads = downloads ?? DownloadCenter()
        self.exceptions = exceptions ?? SiteExceptions()
        self.relaxedSites = relaxedSites ?? SiteExceptions()
        self.scriptlessSites = scriptlessSites ?? SiteExceptions()
        self.capsule = capsule
        self.latch = latch
        self.scope = scope
        self.webView = try WebViewFactory.makeWebView(for: capsule, ruleLists: ruleLists, schemeHandlers: schemeHandlers, prepareStore: prepareStore)
        super.init()
        setTrackerLists(trackerLists)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        observeWebView()
        if let page = webView as? PageWebView {
            page.onUserScroll = { [weak self] in self?.userScrolled($0, $1) }
            page.onRightClick = { [weak self] in self?.readContextTarget(at: $0) }
            page.editMenu = { [weak self] in self?.editMenu($0) }
            page.onPointer = { [weak self] in self?.pointerMoved($0) }
        }
        capsule.onSuspend { [weak self] in self?.suspendContent() }
        capsule.onDestroy { [weak self] in self?.tearDown() }
    }

    // MARK: Navigation commands

    /// Loads a URL from the address bar or the pending-URL queue, if policy allows it.
    @discardableResult
    public func load(_ url: URL) -> NavigationDecision {
        let decision = NavigationPolicy.decide(
            NavigationRequest(url: url, isMainFrame: true, isUserInitiated: true),
            gateOpen: latch.isOpen,
            capsuleActive: capsule.mayLoadContent,
            scope: scope
        )
        switch decision {
        case .allow:
            failure = nil
            failedURL = nil
            lastRequestedURL = url
            requestedHTTP = url.scheme?.lowercased() == "http"
            trustFailureSeen = false
            loadIsUsers = true
            webView.load(URLRequest(url: url))
        case .block(let reason):
            SecurityLog.record(.navigationBlocked, code: reason.rawValue)
            showFailure(.blocked(reason), url: url)
        case .confirmExternalScheme:
            // Typed URLs never reach here: URLIntake only accepts http(s).
            break
        }
        return decision
    }

    /// The pages before and after this one in this tab, nearest first, for the back and forward menus.
    public var backPages: [WKBackForwardListItem] { webView.backForwardList.backList.reversed() }
    public var forwardPages: [WKBackForwardListItem] { webView.backForwardList.forwardList }
    public func go(to page: WKBackForwardListItem) { if mayProceed { webView.go(to: page) } }

    /// Back first dismisses an error page, returning to the page that was showing.
    public func goBack() {
        if failure != nil, committedURL != nil {
            failure = nil
            failedURL = nil
            return
        }
        if mayProceed { webView.goBack() }
    }

    /// Back is available when there is history or an error page to dismiss.
    public var canGoBackOrDismiss: Bool { canGoBack || (failure != nil && committedURL != nil) }
    public func goForward() { if mayProceed { webView.goForward() } }
    public func stopLoading() { webView.stopLoading() }

    public func reload() {
        guard mayProceed else { return }
        if failure != nil || committedURL == nil, let url = failedURL ?? lastRequestedURL {
            load(url)
        } else {
            webView.reload()
        }
    }

    // MARK: Prompts

    /// The user's answer to `pendingPermission`. Ignored unless `id` matches the visible prompt.
    public func answerPermission(id: UUID, granted: Bool) {
        guard pendingPermission?.id == id, let continuation = permissionContinuation else { return }
        permissionContinuation = nil
        pendingPermission = nil
        continuation.resume(returning: granted)
    }

    /// The user's answer to `pendingExternalScheme`. Returns the URL to hand to macOS only if the
    /// user confirmed this exact prompt, the gate is still open, and an app can handle it.
    public func answerExternalScheme(id: UUID, open: Bool) -> URL? {
        guard let prompt = pendingExternalScheme, prompt.id == id else { return nil }
        pendingExternalScheme = nil
        guard open, mayProceed, prompt.appName != nil else { return nil }
        return prompt.url
    }

    /// The user's answer to `pendingDownload`: where to save it, or `nil` for "don't".
    public func answerDownload(id: UUID, destination: URL?) {
        guard pendingDownload?.id == id, let continuation = downloadContinuation else { return }
        downloadContinuation = nil
        pendingDownload = nil
        continuation.resume(returning: destination)
    }

    /// The user's answer to `pendingDialog`. `silence` stops this site's message boxes in this tab.
    public func answerDialog(id: UUID, _ answer: PageDialogAnswer, silence: Bool = false) {
        guard pendingDialog?.id == id, let continuation = dialogContinuation else { return }
        dialogsSilenced = silence
        dialogContinuation = nil
        pendingDialog = nil
        continuation.resume(returning: answer)
    }

    /// The user's answer to `pendingUpload`: the files the page may have, or `nil` for none.
    public func answerUpload(id: UUID, files: [URL]?) {
        guard pendingUpload?.id == id, let continuation = uploadContinuation else { return }
        uploadContinuation = nil
        pendingUpload = nil
        continuation.resume(returning: files)
    }

    // MARK: Ad and tracker blocking (CS-01)

    /// Other lists, for everything loaded from now on. Nameless's own rules are not among them and stay.
    public func setTrackerLists(_ lists: [WKContentRuleList]) {
        let controller = webView.configuration.userContentController
        if blocksTrackers {
            for list in trackerLists { controller.remove(list) }
            for list in lists { controller.add(list) }
        }
        trackerLists = lists
    }

    /// Switches blocking on or off for the site that is showing, and loads the page again.
    public func setBlocking(_ on: Bool) {
        guard let url = committedURL else { return }
        exceptions.set(!on, for: url)
        reload()
    }

    /// Strict mode for the site that is showing: Lockdown, or WebKit's compatible mode, until New Session or
    /// quit. Loads the page again, since the mode is chosen as a page loads.
    public func setStrict(_ on: Bool) {
        guard let url = committedURL else { return }
        relaxedSites.set(!on, for: url)
        reload()
    }

    /// JavaScript for the site that is showing, until New Session or quit (CS-06). Loads the page again.
    public func setScripts(_ on: Bool) {
        guard let url = committedURL else { return }
        scriptlessSites.set(!on, for: url)
        reload()
    }

    public var runsScripts: Bool { !scriptlessSites.contains(committedURL) }

    /// The page that is showing runs in WebKit's compatible mode instead of Lockdown.
    public var isRelaxed: Bool { relaxedSites.contains(committedURL) }

    /// Before each page: are the lists in force for it?
    private func applyExceptions(for url: URL) {
        let wanted = !exceptions.contains(url)
        guard wanted != blocksTrackers else { return }
        blocksTrackers = wanted
        let controller = webView.configuration.userContentController
        for list in trackerLists { if wanted { controller.add(list) } else { controller.remove(list) } }
    }

    // MARK: Save as PDF

    /// Writes the page to `file` as a PDF in printed pages. Nameless has no print panel: opening one
    /// makes the app look for printers on the local network, outside the tunnel (D-032).
    public func savePDF(to file: URL) async -> Bool {
        guard mayProceed, committedURL != nil, let window = webView.window else { return false }
        let info = NSPrintInfo(dictionary: [.jobDisposition: NSPrintInfo.JobDisposition.save, .jobSavingURL: file])
        info.horizontalPagination = .fit
        info.verticalPagination = .automatic
        info.isVerticallyCentered = false
        let operation = webView.printOperation(with: info)
        operation.jobTitle = suggestedPDFName
        operation.showsPrintPanel = false
        operation.showsProgressPanel = false
        // WebKit gives the print view no size of its own, and nothing is drawn without one.
        operation.view?.frame = webView.bounds
        let observer = PrintObserver()
        let saved = await withCheckedContinuation { continuation in
            observer.continuation = continuation
            operation.runModal(for: window, delegate: observer, didRun: #selector(PrintObserver.didRun(_:success:context:)), contextInfo: nil)
        }
        return saved && FileManager.default.fileExists(atPath: file.path)
    }

    /// The page's title as a safe file name.
    public var suggestedPDFName: String {
        let name = title.isEmpty ? (originDisplay?.summary ?? "Page") : title
        return FilenameSanitizer.sanitize(String(name.prefix(80)) + ".pdf").filename
    }

    // MARK: Find and zoom

    /// Selects the next match and scrolls to it, starting over at the end. Returns whether there is one.
    /// `restart` looks again from the current match, for when the user is still typing.
    public func find(_ text: String, backwards: Bool = false, restart: Bool = false) async -> Bool {
        guard mayProceed, !text.isEmpty else { return false }
        if restart {
            // Its own world: the page can neither see nor change this.
            _ = try? await webView.evaluateJavaScript("getSelection().collapseToStart()", in: nil, contentWorld: .defaultClient)
        }
        let configuration = WKFindConfiguration()
        configuration.backwards = backwards
        configuration.wraps = true
        configuration.caseSensitive = false
        return (try? await webView.find(text, configuration: configuration))?.matchFound ?? false
    }

    public func zoomIn() { setZoom(PageZoom.next(after: zoom)) }
    public func zoomOut() { setZoom(PageZoom.previous(before: zoom)) }
    public func resetZoom() { setZoom(1) }
    private func setZoom(_ value: Double) {
        zoom = value
        webView.pageZoom = value
    }

    // MARK: The address bar's place (D-035)

    /// Room the page leaves for what floats over it: `side` for the sidebar, `bar` for the address bar
    /// while it is out.
    public func leaveRoom(side: Double, bar: Double) {
        guard side != sideInset || bar != barHeight else { return }
        (sideInset, barHeight) = (side, bar)
        applyInsets()
    }

    private func applyInsets() {
        webView.obscuredContentInsets = NSEdgeInsets(top: folding.isFolded ? 0 : barHeight, left: sideInset, bottom: 0, right: 0)
    }

    /// Open Location and the address in the sidebar bring the bar back.
    public func showBar() {
        guard folding.isFolded else { return }
        folding.set(folded: false)
        barMoved()
    }

    /// A tab coming to the front takes the bar as it is, so the tab list does not move under the pointer.
    /// Nothing the user was reading is covered: it starts where the page now starts.
    public func takeBar(folded: Bool) {
        following?.cancel()
        folding.set(folded: folded)
        isBarFolded = folded
        applyInsets()
    }

    private func userScrolled(_ distance: Double?, _ event: NSEvent) {
        let point = webView.convert(event.locationInWindow, from: nil)
        guard let distance else { return followPage(near: point) }
        guard mayFold else { return }
        let couldMove = folding.shouldLook(afterScrolling: distance)
        if folding.comesBack() { return barMoved() }
        guard couldMove, !isLooking else { return }
        isLooking = true
        Task {
            let position = await scrollPosition(near: point)
            isLooking = false
            if let position { look(at: position) }
        }
    }

    private var mayFold: Bool { mayProceed && failure == nil && committedURL != nil && !keepsBar }

    private func look(at position: BarFolding.Position) {
        lastPosition = position
        if mayFold, folding.comesBack() || folding.look(at: position, barHeight: barHeight) { barMoved() }
    }

    /// After a key or the end of a drag only the page knows how far it goes, and it glides there: ask
    /// until it has stopped.
    private func followPage(near point: CGPoint) {
        guard mayFold else { return }
        following?.cancel()
        following = Task {
            var quiet = 0
            var mayMove = false
            for _ in 0..<30 where quiet < 3 {
                try? await Task.sleep(for: .milliseconds(80))
                guard !Task.isCancelled, let position = await scrollPosition(near: point), !Task.isCancelled else { return }
                let moved = position.page - lastPosition.page
                quiet = moved == 0 ? quiet + 1 : 0
                lastPosition = position
                // Moving the bar now would cut the glide short.
                if folding.shouldLook(afterScrolling: moved) { mayMove = true }
            }
            if mayMove { look(at: lastPosition) }
        }
    }

    /// The page gets the bar's room, or gives it back, and scrolls by as much, so the text stays where it
    /// is. Both must be in the same frame, or the text flickers (seen on Wikipedia, 15 Dec 2026), so the
    /// page is told first, and scrolls when its size changes: that is before the frame is drawn.
    private func barMoved() {
        isBarFolded = folding.isFolded
        let room = barHeight / zoom
        lastPosition.page += folding.isFolded ? -barHeight : barHeight
        // Near the top the page belongs below the bar, and glides there.
        let glide = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? "instant" : "smooth"
        let move = folding.isFolded ? "scrollBy({ top: \(-room), behavior: 'instant' });" : """
            const isNearTop = scrollY < \(room);
            scrollBy({ top: \(room), behavior: 'instant' });
            if (isNearTop) scrollTo({ top: 0, behavior: '\(glide)' });
            """
        webView.evaluateJavaScript("""
            (() => {
              let done = false;
              const move = () => { if (done) return; done = true; \(move) };
              addEventListener('resize', move, { capture: true, once: true });
              setTimeout(move, 400); // a page that keeps the event from us
            })()
            """, in: nil, in: .defaultClient) { _ in }
        applyInsets()
    }

    /// Asked in Nameless's own world: the page can neither see nor change the question.
    private func scrollPosition(near point: CGPoint) async -> BarFolding.Position? {
        let x = (point.x - sideInset) / zoom
        let y = ((webView.isFlipped ? point.y : webView.bounds.height - point.y) - (folding.isFolded ? 0 : barHeight)) / zoom
        let script = """
            (() => {
              let inner = 0;
              for (let e = document.elementFromPoint(\(x), \(y)); e && e !== document.body && e !== document.documentElement; e = e.parentElement)
                if (e.scrollTop > 0 && e.clientHeight >= innerHeight * 0.7 && e.clientWidth >= innerWidth * 0.5) { inner = e.scrollTop; break; }
              return [scrollY, inner];
            })()
            """
        guard let answer = try? await webView.evaluateJavaScript(script, in: nil, contentWorld: .defaultClient) as? [Double], answer.count == 2,
              answer.allSatisfy(\.isFinite) else { return nil }
        return .init(page: answer[0] * zoom, inner: answer[1] * zoom)
    }

    // MARK: Lifecycle

    /// Tunnel loss: stop everything and hide content (NET-02: target within 500 ms).
    func suspendContent() {
        isSuspended = true
        webView.stopLoading()
        webView.pauseAllMediaPlayback()
        webView.setAllMediaPlaybackSuspended(true)
        webView.closeAllMediaPresentations {}
        webView.isHidden = true
        cancelPrompts()
        downloads.cancelAll(of: capsule.id, why: "Cancelled: the VPN tunnel closed. Start it again from the page.")
    }

    /// Back from full screen, and any picture in picture.
    public func leaveFullScreen() { webView.closeAllMediaPresentations {} }

    /// Resumes after the capsule has been re-activated with a fresh pass.
    public func resumeIfAllowed() -> Bool {
        guard capsule.mayLoadContent else { return false }
        isSuspended = false
        webView.setAllMediaPlaybackSuspended(false)
        webView.isHidden = false
        // A first page refused only because the gate was closed at that moment: load it now, like an
        // address typed while waiting. Never over a page already shown, and never any other refusal.
        if committedURL == nil, failure == .blocked(.gateClosed) || failure == .blocked(.capsuleNotActive), let url = failedURL {
            load(url)
        }
        return true
    }

    func tearDown() {
        cancelPrompts()
        downloads.cancelAll(of: capsule.id, why: "Cancelled: its tab was closed.")
        observations.removeAll()
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.removeFromSuperview()
        permissions.clearAll()
        committedURL = nil
        originDisplay = nil
        title = ""
    }

    private func cancelPrompts() {
        pendingExternalScheme = nil
        if let continuation = permissionContinuation {
            permissionContinuation = nil
            pendingPermission = nil
            continuation.resume(returning: false)
        }
        if let continuation = downloadContinuation {
            downloadContinuation = nil
            pendingDownload = nil
            continuation.resume(returning: nil)
        }
        if let dialog = pendingDialog { answerDialog(id: dialog.id, .cancel, silence: dialogsSilenced) }
        if let upload = pendingUpload { answerUpload(id: upload.id, files: nil) }
    }

    // MARK: Downloads (PD-02 to PD-04)

    /// May a download fetch this address? The same rules as a page (gate, local addresses, user
    /// info), plus HTTPS. `blob:` and `data:` files are made by the page and follow its address.
    private func refusal(for url: URL?, gesture: Bool = true, others: Int = 0) -> DownloadPreconditions.Refusal? {
        guard let url, let scheme = url.scheme?.lowercased() else { return .addressNotAllowed }
        if let refusal = DownloadPreconditions.check(
            gateOpen: mayProceed, scheme: scheme, pageScheme: committedURL?.scheme?.lowercased() ?? "",
            hadUserGesture: gesture, downloadsInCurrentGesture: others,
            secureSchemes: scope.testScheme.map { ["https", $0] } ?? ["https"]
        ) { return refusal }
        if scheme == "blob" || scheme == "data" { return nil }
        let request = NavigationRequest(url: url, isMainFrame: true, isUserInitiated: true)
        let decision = NavigationPolicy.decide(request, gateOpen: latch.isOpen, capsuleActive: capsule.mayLoadContent, scope: scope)
        return decision == .allow ? nil : .addressNotAllowed
    }

    /// A download the user chose from the right-click menu: the same checks and question as any other.
    public func startDownload(of url: URL) {
        guard refusal(for: url) == nil else { downloads.refused(.addressNotAllowed); return }
        Task {
            let download = await webView.startDownload(using: URLRequest(url: url))
            loadIsUsers = true
            begin(download, from: url)
        }
    }

    /// WebKit turned a navigation into a download: refuse it, or ask the user.
    private func begin(_ download: WKDownload, from url: URL?) {
        let gesture = download.isUserInitiated || loadIsUsers
        loadIsUsers = false
        if let refusal = refusal(for: url, gesture: gesture, others: [.proposed, .awaitingUserDecision].contains(undecidedDownload?.state) ? 1 : 0) {
            download.cancel { _ in }
            downloads.refused(refusal)
            return
        }
        undecidedDownload = downloads.add(
            download, capsuleID: capsule.id,
            vet: { [weak self] in self?.refusal(for: $0) == nil && self != nil },
            respond: { [weak self] in self?.mayProceed == true ? TrustDecision.disposition(for: $0) : .cancelAuthenticationChallenge },
            ask: { [weak self] item, response, name in await self?.confirm(item, response, name) },
            fetch: { [weak self] request in
                guard let self, self.refusal(for: request.url) == nil else { return nil }
                return await self.webView.startDownload(using: request)
            }
        )
    }

    private func confirm(_ item: DownloadItem, _ response: URLResponse, _ suggestedFilename: String) async -> URL? {
        guard mayProceed, pendingDownload == nil else { return nil }
        let prompt = DownloadPrompt(response: response, suggestedFilename: suggestedFilename, pageURL: committedURL)
        let destination = await withCheckedContinuation { continuation in
            downloadContinuation = continuation
            pendingDownload = prompt
        }
        if undecidedDownload === item { undecidedDownload = nil }
        return destination
    }

    // MARK: Helpers

    private var mayProceed: Bool { latch.isOpen && capsule.mayLoadContent }

    /// TLS-01 applies to web addresses. WebKit also applies `.errorOnFailure` to non-web schemes and
    /// turns them into `about:blank` (found 13 Dec 2026, macOS 27.2), so other schemes that policy
    /// allowed (`about:`, the harness scheme) keep their request as-is.
    nonisolated static func httpsPolicy(for url: URL) -> WKWebpagePreferences.UpgradeToHTTPSPolicy {
        switch url.scheme?.lowercased() {
        case "http", "https": return .errorOnFailure
        default: return .keepAsRequested
        }
    }

    private func observeWebView() {
        observations.append(webView.observe(\.underPageBackgroundColor, options: [.initial, .new]) { [weak self] webView, _ in
            MainActor.assumeIsolated { self?.pageColor = webView.underPageBackgroundColor }
        })
        observations.append(webView.observe(\.fullscreenState, options: [.initial, .new]) { [weak self] webView, _ in
            MainActor.assumeIsolated { self?.isFullScreen = webView.fullscreenState == .enteringFullscreen || webView.fullscreenState == .inFullscreen }
        })
        // KVO fires on the main thread for WKWebView properties.
        func watch<Value>(_ keyPath: KeyPath<WKWebView, Value>, _ apply: @escaping @MainActor (BrowserTabController, WKWebView) -> Void) {
            observations.append(webView.observe(keyPath, options: [.initial, .new]) { [weak self] webView, _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    apply(self, webView)
                }
            })
        }
        watch(\.title) { tab, webView in tab.title = webView.title ?? "" }
        watch(\.isLoading) { tab, webView in tab.isLoading = webView.isLoading }
        watch(\.estimatedProgress) { tab, webView in tab.progress = webView.estimatedProgress }
        watch(\.canGoBack) { tab, webView in tab.canGoBack = webView.canGoBack }
        watch(\.canGoForward) { tab, webView in tab.canGoForward = webView.canGoForward }
    }

    private func showFailure(_ failure: NavigationFailure, url: URL?) {
        self.failure = failure
        self.failedURL = url
    }

    private func topLevelOrigin() -> SecurityOriginKey? {
        guard let url = committedURL, let scheme = url.scheme, let host = url.host(percentEncoded: false) else { return nil }
        return SecurityOriginKey(scheme: scheme, host: host, port: url.port ?? Self.defaultPort(for: scheme))
    }

    private static func originKey(_ origin: WKSecurityOrigin) -> SecurityOriginKey {
        let port = origin.port == 0 ? defaultPort(for: origin.protocol) : origin.port
        return SecurityOriginKey(scheme: origin.protocol, host: origin.host, port: port)
    }

    private static func defaultPort(for scheme: String) -> Int {
        switch scheme.lowercased() {
        case "https", "wss": return 443
        case "http", "ws": return 80
        default: return 0
        }
    }

    private func decidePermission(_ capability: Capability, origin: WKSecurityOrigin) async -> WKPermissionDecision {
        guard mayProceed, let top = topLevelOrigin() else {
            SecurityLog.record(.permissionDenied, code: 0)
            return .deny
        }
        let request = PermissionRequest(
            capsuleID: capsule.id, capability: capability,
            topLevelOrigin: top, requestingOrigin: Self.originKey(origin)
        )
        switch permissions.decide(request, now: .now) {
        case .grant:
            return .grant
        case .deny(let reason):
            SecurityLog.record(.permissionDenied, code: reason.rawValue)
            return .deny
        case .prompt:
            // One prompt at a time: a second request while one is showing is denied.
            guard pendingPermission == nil else {
                SecurityLog.record(.permissionDenied, code: PermissionDenialReason.rateLimited.rawValue)
                return .deny
            }
            let prompt = PermissionPrompt(id: UUID(), capability: capability, origin: originDisplay?.named ?? top.host)
            let granted = await withCheckedContinuation { continuation in
                permissionContinuation = continuation
                pendingPermission = prompt
            }
            permissions.record(granted, for: request)
            // The gate may have closed while the prompt was up.
            guard granted, mayProceed else {
                SecurityLog.record(.permissionDenied, code: granted ? 0 : 98)
                return .deny
            }
            return .grant
        }
    }

    private func requestExternalScheme(_ scheme: String, url: URL) {
        // One prompt per gesture: ignore further requests while one is showing.
        guard pendingExternalScheme == nil else { return }
        let appName = NSWorkspace.shared.urlForApplication(toOpen: url).map {
            FileManager.default.displayName(atPath: $0.path).replacingOccurrences(of: ".app", with: "")
        }
        pendingExternalScheme = ExternalSchemePrompt(
            id: UUID(), scheme: scheme, url: url, appName: appName,
            requestingOrigin: originDisplay?.named ?? "this page"
        )
    }
}

// MARK: - WKNavigationDelegate

extension BrowserTabController {
    /// The user clicked this link or form button, with the mouse or the keyboard.
    ///
    /// The navigation type alone does not say so: WebKit also reports `.linkActivated` and
    /// `.formSubmitted` when a script clicks or submits, with or without the user (found 14 Dec 2026).
    /// Its button number is 0 for those, also when a script replays a real click event
    /// (`ClickTests`). It comes from the page's process, so a compromised one could lie about it; the
    /// question itself is the protection then.
    static func isUsersClick(_ action: WKNavigationAction) -> Bool {
        (action.navigationType == .linkActivated || action.navigationType == .formSubmitted) && action.buttonNumber != 0
    }

    /// Whether the current top-level load began as `http://` (TLS-01), across WebKit's own HTTPS
    /// upgrade. WebKit asks the policy again for the upgraded `https://` copy of the same address;
    /// treating that as a fresh HTTPS request lost the fact that the user asked for `http://`, so a
    /// failed upgrade showed a generic error instead of "this site does not offer HTTPS"
    /// (live TLS check, 13 Dec 2026).
    nonisolated static func requestedHTTP(after previous: URL?, wasHTTP: Bool, next: URL) -> Bool {
        if next.scheme?.lowercased() == "http" { return true }
        guard wasHTTP, let previous, previous.scheme?.lowercased() == "http",
              var upgraded = URLComponents(url: previous, resolvingAgainstBaseURL: false) else { return false }
        upgraded.scheme = "https"
        if upgraded.port == 80 { upgraded.port = nil }
        var candidate = URLComponents(url: next, resolvingAgainstBaseURL: false)
        if candidate?.port == 443 { candidate?.port = nil }
        return upgraded.url == candidate?.url
    }
}

extension BrowserTabController: WKNavigationDelegate {
    public func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        preferences: WKWebpagePreferences
    ) async -> (WKNavigationActionPolicy, WKWebpagePreferences) {
        if navigationAction.shouldPerformDownload {
            // Whether the user asked is known once WebKit has made it a download (`begin`).
            if let refusal = refusal(for: navigationAction.request.url) {
                downloads.refused(refusal)
                return (.cancel, preferences)
            }
            return (.download, preferences)
        }
        guard let url = navigationAction.request.url else { return (.cancel, preferences) }

        let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? true
        let request = NavigationRequest(
            url: url,
            isMainFrame: isMainFrame,
            isUserInitiated: Self.isUsersClick(navigationAction)
        )
        let decision = NavigationPolicy.decide(request, gateOpen: latch.isOpen, capsuleActive: capsule.mayLoadContent, scope: scope)

        // ⌘-click or a middle click on a link: a new tab, behind unless Shift is held (D-045).
        if decision == .allow, isMainFrame, navigationAction.targetFrame != nil, navigationAction.navigationType == .linkActivated,
           navigationAction.modifierFlags.contains(.command) || (webView as? PageWebView)?.takeMiddleClick() == true {
            onOpen?(url, .newTab(inBackground: !navigationAction.modifierFlags.contains(.shift)))
            return (.cancel, preferences)
        }

        switch decision {
        case .allow:
            if isMainFrame {
                requestedHTTP = Self.requestedHTTP(after: lastRequestedURL, wasHTTP: requestedHTTP, next: url)
                lastRequestedURL = url
                trustFailureSeen = false
                applyExceptions(for: url)
            }
            // Re-assert the hardened engine for every navigation (ISO-03, TLS-01). A site the user relaxed
            // gets WebKit's compatible mode: never unrestricted, and never with JIT.
            preferences.securityRestrictionMode = isMainFrame && relaxedSites.contains(url) ? .maximizeCompatibility : .lockdown
            // CS-07: the privacy signal on every request of the page, and no tracking tags in its address.
            preferences.globalPrivacyControlEnabled = true
            if isMainFrame {
                preferences.allowsContentJavaScript = !scriptlessSites.contains(url)
                if let clean = LinkCleaner.clean(url) {
                    var request = navigationAction.request
                    request.url = clean
                    preferences.alternateRequest = request
                }
            }
            preferences.preferredHTTPSNavigationPolicy = Self.httpsPolicy(for: url)
            return (.allow, preferences)
        case .block(let reason):
            SecurityLog.record(reason == .gateClosed || reason == .capsuleNotActive
                               ? .navigationCancelledGateClosed : .navigationBlocked, code: reason.rawValue)
            if isMainFrame { showFailure(.blocked(reason), url: url) }
            return (.cancel, preferences)
        case .confirmExternalScheme(let scheme):
            requestExternalScheme(scheme, url: url)
            return (.cancel, preferences)
        }
    }

    public func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse
    ) async -> WKNavigationResponsePolicy {
        guard mayProceed else { return .cancel }
        // A file WebKit cannot show, or one the server says is to be saved.
        let disposition = (navigationResponse.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition")
        let isAttachment = disposition?.lowercased().trimmingCharacters(in: .whitespaces).hasPrefix("attachment") == true
        return navigationResponse.canShowMIMEType && !isAttachment ? .allow : .download
    }

    public func webView(
        _ webView: WKWebView,
        respondTo challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        guard mayProceed else { return (.cancelAuthenticationChallenge, nil) }
        let disposition = TrustDecision.disposition(for: challenge)
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           disposition == .cancelAuthenticationChallenge {
            trustFailureSeen = true
        }
        return (disposition, nil)
    }

    public func webView(
        _ webView: WKWebView,
        shouldAllowDeprecatedTLSFor challenge: URLAuthenticationChallenge
    ) async -> Bool {
        if !TrustDecision.allowsDeprecatedTLS {
            SecurityLog.record(.deprecatedTLSRefused)
            trustFailureSeen = true
        }
        return TrustDecision.allowsDeprecatedTLS
    }

    public func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        failure = nil
        failedURL = nil
    }

    public func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        loadIsUsers = false
        committedURL = webView.url
        // A new page starts with the bar out.
        takeBar(folded: false)
        lastPosition = .init()
        originDisplay = OriginDisplay.make(for: webView.url, trustFailureSeen: trustFailureSeen)
        // A page cannot get its message boxes back by reloading itself.
        if dialogSite != topLevelOrigin() {
            dialogSite = topLevelOrigin()
            dialogsShown = 0
            dialogsSilenced = false
        }
    }

    public func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        recordFailure(error, url: (error as NSError).userInfo[NSURLErrorFailingURLErrorKey] as? URL)
    }

    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        recordFailure(error, url: webView.url)
    }

    private func recordFailure(_ error: any Error, url: URL?) {
        guard let classified = NavigationFailure.classify(error as NSError, requestedHTTP: requestedHTTP, trustFailureSeen: trustFailureSeen) else { return }
        showFailure(classified, url: url ?? failedURL)
    }

    public func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        begin(download, from: navigationAction.request.url)
    }

    public func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        begin(download, from: navigationResponse.response.url)
    }

    public func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        // Never auto-reload: a crash may be an exploit attempt. Leave the tab on an error page.
        cancelPrompts()
        showFailure(.contentProcessTerminated, url: committedURL)
    }
}

// MARK: - WKUIDelegate

extension BrowserTabController: WKUIDelegate {
    /// PD-05: no new windows a page controls. WebKit only calls this on a user gesture because
    /// `javaScriptCanOpenWindowsAutomatically` is false.
    public func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        // Never a window the page controls: the address goes to a new tab of its own (D-045), and the page
        // gets no handle on it. Only after the user's own click; WebKit asks for nothing else.
        SecurityLog.record(.popupRefused)
        guard let url = navigationAction.request.url, mayProceed else { return nil }
        if isWeb(url) {
            onOpen?(url, place(for: navigationAction))
        } else if navigationAction.navigationType == .linkActivated {
            load(url) // mailto: and the like: the usual question, in this tab
        }
        return nil
    }

    public func webView(
        _ webView: WKWebView,
        decideMediaCapturePermissionsFor origin: WKSecurityOrigin,
        initiatedBy frame: WKFrameInfo,
        type: WKMediaCaptureType
    ) async -> WKPermissionDecision {
        let capability: Capability
        switch type {
        case .camera: capability = .camera
        case .microphone: capability = .microphone
        case .cameraAndMicrophone: capability = .cameraAndMicrophone
        @unknown default: return .deny
        }
        return await decidePermission(capability, origin: origin)
    }

    public func webView(
        _ webView: WKWebView,
        requestGeolocationPermissionFor origin: WKSecurityOrigin,
        initiatedBy frame: WKFrameInfo
    ) async -> WKPermissionDecision {
        await decidePermission(.geolocation, origin: origin)
    }
}

// MARK: - Message boxes and uploads

extension BrowserTabController {
    public func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo) async {
        _ = await showDialog(.alert, message, frame)
    }

    public func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo) async -> Bool {
        await showDialog(.confirm, message, frame) != .cancel
    }

    public func webView(
        _ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?, initiatedByFrame frame: WKFrameInfo
    ) async -> String? {
        let text = PageDialog.clean(defaultText ?? "")
        guard case .ok(let answer) = await showDialog(.prompt(defaultText: text), prompt, frame) else { return nil }
        return answer ?? ""
    }

    /// Shows one message box at a time, and only for the page itself: a frame from another site would
    /// seem to speak for the page it is in, so it gets the answer "cancel" at once.
    private func showDialog(_ kind: PageDialog.Kind, _ message: String, _ frame: WKFrameInfo) async -> PageDialogAnswer {
        guard mayProceed, pendingDialog == nil, !dialogsSilenced,
              let top = topLevelOrigin(), Self.originKey(frame.securityOrigin) == top else { return .cancel }
        dialogsShown += 1
        let dialog = PageDialog(
            id: UUID(), kind: kind, origin: originDisplay?.named ?? top.host,
            message: PageDialog.clean(message), canBeSilenced: dialogsShown > 1
        )
        return await withCheckedContinuation { continuation in
            dialogContinuation = continuation
            pendingDialog = dialog
        }
    }

    /// WebKit asks only after a user gesture on the page. The page learns the names and contents of the
    /// files that are picked, not where they are.
    public func webView(
        _ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo
    ) async -> [URL]? {
        guard mayProceed, pendingUpload == nil, let top = topLevelOrigin() else { return nil }
        let origin = Self.originKey(frame.securityOrigin)
        let page = originDisplay?.named ?? top.host
        let prompt = UploadPrompt(
            id: UUID(), site: origin == top ? page : Self.display(frame.securityOrigin),
            page: origin == top ? nil : page,
            allowsMultiple: parameters.allowsMultipleSelection, wantsFolder: parameters.allowsDirectories
        )
        let files = await withCheckedContinuation { continuation in
            uploadContinuation = continuation
            pendingUpload = prompt
        }
        // The tunnel may have closed while the panel was up.
        return mayProceed ? files : nil
    }

    private static func display(_ origin: WKSecurityOrigin) -> String {
        var components = URLComponents()
        components.scheme = origin.protocol
        components.host = origin.host
        if origin.port != 0 { components.port = origin.port }
        return OriginDisplay.make(for: components.url)?.named ?? "an unknown site"
    }
}

/// Reports the end of a print operation, which AppKit does through a selector and, when it has been
/// drawing on a thread of its own, from that thread.
private final class PrintObserver: NSObject, @unchecked Sendable {
    /// Set once, before the operation starts; used once, when it ends.
    var continuation: CheckedContinuation<Bool, Never>?

    @objc func didRun(_ operation: NSPrintOperation, success: Bool, context: UnsafeMutableRawPointer?) {
        continuation?.resume(returning: success)
        continuation = nil
    }
}
