import AppKit
import SwiftUI
import WebKit
import BrowserCore
import NetworkGuardian

struct BrowserWindow: View {
    @Bindable var model: BrowserModel
    /// Shown only by the DEBUG offline harness, which runs with a fake tunnel.
    var harnessBanner: String? = nil
    /// While it is up, the confirmation sheet steps aside (which is not a refusal).
    @State private var savePanel: NSSavePanel?
    @State private var uploadPanel: NSOpenPanel?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The hidden sidebar is out over the page.
    @State private var isPeeking = false
    /// The pointer is at the edge, or has left the sidebar: wait a moment before doing anything about it.
    @State private var change: Task<Void, Never>?

    var body: some View {
        Group {
            if model.showsSetup, let setup = model.appTunnelSetup {
                FirstRunSetup(model: model, setup: setup)
            } else {
                // The pages stay in the window while it is locked (taking them out left them blank, D-035 era),
                // under an opaque cover, and out of reach of accessibility.
                GeometryReader { room in layout(room.size) }
                    .accessibilityHidden(model.isLocked)
                    .overlay { if model.isLocked { LockScreen(model: model).transition(.opacity) } }
            }
        }
            .ignoresSafeArea()
            .background(WindowSetup(
                isTall: model.isSidebarShown, becameFront: { [model] in model.app.frontWindow = model }, closed: { [model] in model.app.unregister(model) },
                titleBar: { [model] in if model.titleBarHeight != $0 { model.titleBarHeight = $0 } }
            ))
            .background(Look.deepInk.ignoresSafeArea())
        // ⌘= zooms in too: "+" needs Shift on most keyboards.
        .background {
            Button("Zoom In") { activeController?.zoomIn() }
                .keyboardShortcut("=")
                .hidden()
                .accessibilityHidden(true)
        }
        .navigationTitle("Nameless") // Generic title: no page title in window lists or previews.
        .sheet(item: permissionBinding) { prompt in
            PermissionSheet(prompt: prompt) { granted in
                activeController?.answerPermission(id: prompt.id, granted: granted)
            }
        }
        // The tunnel closed or the tab went away while the save panel was up: there is nothing to save.
        .onChange(of: activeController?.pendingDownload) { _, pending in
            if pending == nil { savePanel?.cancel(nil) }
        }
        .sheet(item: downloadBinding) { prompt in
            DownloadSheet(prompt: prompt) { save in
                let controller = activeController
                if save { chooseDestination(for: prompt, in: controller) }
                else { controller?.answerDownload(id: prompt.id, destination: nil) }
            }
        }
        .sheet(item: dialogBinding) { dialog in
            PageDialogSheet(dialog: dialog) { answer, silence in
                activeController?.answerDialog(id: dialog.id, answer, silence: silence)
            }
            .id(dialog.id)
        }
        .onChange(of: activeController?.pendingUpload) { _, prompt in
            // Answered, the tunnel closed, or another tab is in front: that panel is over.
            uploadPanel?.cancel(nil)
            if let prompt, let controller = activeController { chooseFiles(for: prompt, in: controller) }
        }
        .sheet(item: externalSchemeBinding) { prompt in
            ExternalSchemeSheet(prompt: prompt) { open in
                if let url = activeController?.answerExternalScheme(id: prompt.id, open: open) {
                    NSWorkspace.shared.open(url)
                }
            }
        }
    }

    private var downloadBinding: Binding<DownloadPrompt?> {
        Binding(
            get: { savePanel == nil && !model.isLocked ? activeController?.pendingDownload : nil },
            set: { newValue in
                if newValue == nil, savePanel == nil, let prompt = activeController?.pendingDownload {
                    activeController?.answerDownload(id: prompt.id, destination: nil)
                }
            }
        )
    }

    /// Asks where to save, every time. The panel also asks before replacing a file.
    private func chooseDestination(for prompt: DownloadPrompt, in controller: BrowserTabController?) {
        let panel = NSSavePanel()
        savePanel = panel
        panel.message = "Nameless will not open this file. macOS checks it the first time you do."
        panel.prompt = "Save"
        panel.nameFieldStringValue = prompt.filename
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.canSelectHiddenExtension = false
        panel.showsTagField = false
        panel.begin { response in
            savePanel = nil
            controller?.answerDownload(id: prompt.id, destination: response == .OK ? panel.url : nil)
            AppDelegate.clearOpenPanelMemory()
        }
    }

    private var activeController: BrowserTabController? { model.activeController }

    // MARK: Layout (D-035)

    private var fold: Animation { reduceMotion ? .easeOut(duration: 0.12) : .snappy(duration: 0.28) }

    /// The page fills the window. What floats over it never covers what the user reads: the page is laid
    /// out beside the sidebar, starts below the bar, and gets the bar's room once the bar folds away.
    private func layout(_ size: CGSize) -> some View {
        let isTucked = !model.isSidebarShown
        let side = isTucked ? 0 : Look.sidebarWidth + 2 * Look.margin
        let top = isTucked ? Look.stripHeight : 0
        let isNarrow = size.width - side < 620
        let color = model.isStopped ? Look.stopped : Look.ink
        return ZStack(alignment: .topLeading) {
            content(side: side).padding(.top, top)

            FloatingBar(model: model, isFakeTunnel: harnessBanner != nil, showsTools: isTucked || !isNarrow)
            .padding([.vertical, .trailing], Look.margin)
            .padding(.leading, max(side, Look.margin))
            .padding(.top, top)
            // Kept, not removed, so Open Location can put the keyboard in it as it comes back.
            .offset(y: model.isBarFolded && !reduceMotion ? -(Look.barRoom + 10) : 0)
            .opacity(model.isBarFolded ? 0 : 1)
            .allowsHitTesting(!model.isBarFolded)
            .accessibilityHidden(model.isBarFolded)

            // Below the bar, or at the top once it has folded away: never hidden with it.
            VStack(alignment: .trailing, spacing: Look.margin) {
                if model.isFinding, let controller = activeController { FindBar(model: model, controller: controller) }
                notices.frame(maxWidth: .infinity)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding([.vertical, .trailing], Look.margin)
            .padding(.leading, max(side, Look.margin))
            .padding(.top, top + (model.isBarFolded ? 0 : Look.barRoom - Look.margin))

            if isTucked {
                Strip(model: model, isFakeTunnel: harnessBanner != nil)
                PointerWatch { pointerMoved(to: $0) }
                if isPeeking {
                    Sidebar(model: model, isNarrow: isNarrow, isFakeTunnel: harnessBanner != nil, isPeeking: true)
                        .glassPanel(.rect(cornerRadius: 20), color: color)
                        .padding([.leading, .vertical], Look.margin)
                        .padding(.top, top)
                        .transition(reduceMotion ? .opacity : .move(edge: .leading))
                }
            } else {
                Sidebar(model: model, isNarrow: isNarrow, isFakeTunnel: harnessBanner != nil)
                    .glassPanel(.rect(cornerRadius: 20), color: color)
                    .padding([.leading, .vertical], Look.margin)
                    .transition(.move(edge: .leading))
            }

            if let link = activeController?.hoveredLink, !model.isLocked {
                LinkPreview(url: link)
                    .padding(.leading, side + Look.margin)
                    .padding(Look.margin)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                    .transition(.opacity)
            }

            if let harnessBanner {
                Text(harnessBanner)
                    .font(.system(size: 11, weight: .semibold)).lineLimit(1)
                    .foregroundStyle(.black)
                    .padding(.horizontal, 12).padding(.vertical, 5)
                    .background(.orange, in: .capsule)
                    .padding(.leading, side).padding(12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .allowsHitTesting(false)
            }
        }
        .animation(fold, value: model.isBarFolded)
        .animation(fold, value: model.isSidebarShown)
        .animation(fold, value: isPeeking)
        .onChange(of: model.isSidebarShown) { _, _ in isPeeking = false }
        .animation(.easeOut(duration: 0.2), value: model.isStopped)
        .onChange(of: side, initial: true) { _, side in model.leaveRoom(side: side) }
        // D-043: name the real site the moment a page takes the whole screen.
        .onChange(of: activeController?.isFullScreen == true) { _, isFull in
            if isFull, let controller = activeController {
                FullScreenBanner.show(for: controller.originDisplay, on: controller.webView.window?.screen ?? NSScreen.main)
            } else {
                FullScreenBanner.hide()
            }
        }
    }

    private static let peek = SidebarPeek(reach: Look.sidebarWidth + 2 * Look.margin, button: CGRect(x: 76, y: 0, width: 32, height: Look.stripHeight))

    /// The hidden sidebar comes out at the window's left edge, or at its button in the strip, and stays
    /// for as long as the pointer is over it.
    private func pointerMoved(to place: CGPoint?) {
        let wantsIt = Self.peek.wants(at: place, isOut: isPeeking)
        if wantsIt == isPeeking {
            change?.cancel()
            change = nil
        } else if change == nil {
            change = Task {
                // Not for a pointer that only passes by, and not away from under its own list of bookmarks.
                repeat { try? await Task.sleep(for: SidebarPeek.patience(opening: wantsIt)) } while !Task.isCancelled && !wantsIt && model.isShowingBookmarks
                guard !Task.isCancelled else { return }
                isPeeking = wantsIt
                change = nil
            }
        }
    }

    @ViewBuilder private var notices: some View {
        IncomingLinkCards(model: model)
        if activeController != nil, let feedback = model.addressFeedback {
            HStack(spacing: 10) {
                Text(feedback).font(.system(size: 13, weight: .medium))
                Button { model.addressFeedback = nil } label: { Image(systemName: "xmark") }
                    .buttonStyle(.panel).accessibilityLabel("Dismiss")
            }
            .padding(.leading, 16).padding(.trailing, 6).frame(minHeight: 40)
            .glassPanel(.rect(cornerRadius: 20))
        }
    }

    /// Every tab's page stays in the window (see `WebViewHost`). While browsing is blocked the page is
    /// hidden by its tab and the opaque blocked screen is over it.
    private func content(side: CGFloat) -> some View {
        ZStack {
            WebViewHost(webViews: model.tabs.compactMap { $0.controller?.webView }, selected: model.selectedTab?.controller?.webView)
            if let controller = activeController {
                if let failure = controller.failure {
                    screen(side: side) { ErrorPage(failure: failure, url: controller.failedURL) { controller.reload() } }
                } else if controller.committedURL == nil {
                    screen(side: side) { StartPage(model: model) }
                } else if side > 0 {
                    // WebKit leaves the space beside the page grey.
                    Color(nsColor: controller.pageColor).frame(width: side).frame(maxWidth: .infinity, alignment: .leading)
                        .allowsHitTesting(false)
                }
            } else {
                screen(side: side) {
                    GateBlockedView(
                        state: model.guardianState,
                        feedback: model.contentShieldFailed
                            ? "Nameless's content rules failed to load, so no page can be opened. Quit and reopen Nameless."
                            : model.addressFeedback,
                        model: model
                    )
                }
            }
        }
    }

    /// Something Nameless draws itself, in place of a page.
    private func screen(side: CGFloat, @ViewBuilder _ view: () -> some View) -> some View {
        view()
            .padding(.leading, side)
            .padding(.top, Look.barRoom)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .foregroundStyle(Look.text)
            .tint(Look.yellow)
            .background { Backdrop(isStopped: model.isStopped) }
            .environment(\.colorScheme, .dark)
    }

    private func chooseFiles(for prompt: UploadPrompt, in controller: BrowserTabController) {
        let panel = UploadPanel.make(for: prompt)
        uploadPanel = panel
        panel.begin { response in
            if uploadPanel === panel { uploadPanel = nil }
            controller.answerUpload(id: prompt.id, files: response == .OK ? panel.urls : nil)
            AppDelegate.clearOpenPanelMemory()
        }
    }

    private var dialogBinding: Binding<PageDialog?> {
        Binding(
            get: { model.isLocked ? nil : activeController?.pendingDialog },
            set: { newValue in
                if newValue == nil, let dialog = activeController?.pendingDialog {
                    activeController?.answerDialog(id: dialog.id, .cancel)
                }
            }
        )
    }

    // Dismissing a sheet any other way (Esc, window close) counts as "Don't Allow" / "Cancel".
    private var permissionBinding: Binding<PermissionPrompt?> {
        Binding(
            get: { model.isLocked ? nil : activeController?.pendingPermission },
            set: { newValue in
                if newValue == nil, let prompt = activeController?.pendingPermission {
                    activeController?.answerPermission(id: prompt.id, granted: false)
                }
            }
        )
    }

    private var externalSchemeBinding: Binding<ExternalSchemePrompt?> {
        Binding(
            get: { model.isLocked ? nil : activeController?.pendingExternalScheme },
            set: { newValue in
                if newValue == nil, let prompt = activeController?.pendingExternalScheme {
                    _ = activeController?.answerExternalScheme(id: prompt.id, open: false)
                }
            }
        )
    }
}

// MARK: - Prompts

/// PD-01: names the top-level origin; buttons stay disabled for 500 ms after showing and after
/// any focus change.
struct PermissionSheet: View {
    let prompt: PermissionPrompt
    let answer: (Bool) -> Void

    var body: some View {
        DelayedConfirmation(
            symbol: "hand.raised",
            title: "\(prompt.origin) wants to \(prompt.capability.displayName).",
            detail: "This permission lasts only until you close this tab. Nameless never remembers it.",
            confirmTitle: "Allow",
            cancelTitle: "Don't Allow",
            confirmEnabled: true,
            answer: answer
        )
    }
}

/// PD-05: names the scheme and the app; nothing launches without an explicit click.
struct ExternalSchemeSheet: View {
    let prompt: ExternalSchemePrompt
    let answer: (Bool) -> Void

    var body: some View {
        let target = prompt.appName.map { "open \($0)" } ?? "open another app"
        DelayedConfirmation(
            symbol: "arrow.up.forward.app",
            title: "\(prompt.requestingOrigin) wants to \(target).",
            detail: prompt.appName == nil
                ? "No app on this Mac can open “\(prompt.scheme):” links, so nothing will happen."
                : "The link uses “\(prompt.scheme):”. Opening it hands the link to another app, outside Nameless's protections.",
            confirmTitle: "Open",
            cancelTitle: "Cancel",
            confirmEnabled: prompt.appName != nil,
            answer: answer
        )
    }
}

struct DelayedConfirmation: View {
    let symbol: String
    let title: String
    let detail: String
    let confirmTitle: String
    let cancelTitle: String
    let confirmEnabled: Bool
    let answer: (Bool) -> Void

    @State private var gate = PromptActivationGate(shownAt: .now)
    @State private var tick = 0

    var body: some View {
        let enabled = gate.isEnabled(at: .now)
        VStack(alignment: .leading, spacing: 14) {
            Label(title, systemImage: symbol)
                .font(.headline)
                .fixedSize(horizontal: false, vertical: true)
            Text(detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(cancelTitle) { answer(false) }
                    .keyboardShortcut(.cancelAction)
                    .disabled(!enabled)
                Button(confirmTitle) { answer(true) }
                    .disabled(!enabled || !confirmEnabled)
            }
        }
        .padding(20)
        .frame(width: 420)
        .id(tick)
        .task(id: tick) {
            let wait = gate.remaining(at: .now)
            if wait > .zero {
                try? await Task.sleep(for: wait)
                tick += 1
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in focusChanged() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in focusChanged() }
    }

    private func focusChanged() {
        gate.focusChanged(at: .now)
        tick += 1
    }
}

/// Holds every tab's web view and shows only the selected one.
///
/// A web view stays in the window for as long as its tab is open. Taking it out while the gate was
/// closed and putting it back could leave the page blank until it was reloaded (14 Dec 2026, NET-05).
struct WebViewHost: NSViewRepresentable {
    let webViews: [WKWebView]
    let selected: WKWebView?

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        update(container)
        return container
    }

    /// Also runs when the selected tab changes. SwiftUI keeps the view from `makeNSView`, so returning
    /// the web view itself there left the first tab's page on screen under every other tab's address
    /// (UI-01; found 14 Dec 2026).
    func updateNSView(_ container: NSView, context: Context) { update(container) }

    /// Each web view gets a holder to hide: its own `isHidden` belongs to its tab, which sets it when
    /// the gate closes (`BrowserTabController.suspendContent`).
    private func update(_ container: NSView) {
        for holder in container.subviews where !webViews.contains(where: { $0.superview === holder }) {
            holder.removeFromSuperview()
        }
        for webView in webViews {
            if webView.superview?.superview !== container {
                let holder = NSView(frame: container.bounds)
                holder.autoresizingMask = [.width, .height]
                holder.isHidden = true
                webView.frame = holder.bounds
                webView.autoresizingMask = [.width, .height]
                holder.addSubview(webView)
                container.addSubview(holder)
            }
            let hide = webView !== selected
            if let holder = webView.superview, holder.isHidden != hide { holder.isHidden = hide }
        }
    }
}

/// One browser window and its own model (D-044).
struct BrowserWindowRoot: View {
    let app: BrowserApp
    var harnessBanner: String? = nil
    let onFirstAppear: () -> Void
    @State private var model: BrowserModel
    @Environment(\.openWindow) private var openWindow

    init(app: BrowserApp, harnessBanner: String? = nil, onFirstAppear: @escaping () -> Void = {}) {
        self.app = app
        self.harnessBanner = harnessBanner
        self.onFirstAppear = onFirstAppear
        _model = State(initialValue: BrowserModel(app: app))
    }

    var body: some View {
        BrowserWindow(model: model, harnessBanner: harnessBanner)
            .frame(minWidth: 720, minHeight: 480)
            .focusedSceneValue(\.browserWindow, model)
            .task { await model.start() }
            .onAppear {
                onFirstAppear()
                if app.openWindow == nil { app.openWindow = { [openWindow] in openWindow(id: "browser") } }
            }
    }
}

extension FocusedValues {
    /// The window in front, for the menus.
    @Entry var browserWindow: BrowserModel?
}
