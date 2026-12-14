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

    var body: some View {
        VStack(spacing: 0) {
            if let harnessBanner {
                Text(harnessBanner)
                    .font(.callout.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                    .background(.orange)
                    .foregroundStyle(.black)
            }
            HStack(spacing: 8) {
                TabStrip(model: model)
                // Always visible: never moved into a toolbar overflow menu.
                ZoomButton(controller: activeController)
                ShieldButton(model: model)
                BookmarksButton(model: model)
                DownloadsButton(center: model.downloads)
                GuardianBadge(state: model.guardianState, isFakeTunnel: harnessBanner != nil)
                    .font(.callout)
                    .padding(.trailing, 10)
                    .fixedSize()
            }
            Divider()
            if let controller = activeController, controller.isLoading {
                ProgressView(value: controller.progress)
                    .progressViewStyle(.linear)
                    .frame(height: 2)
            }
            if model.isFinding, let controller = activeController {
                FindBar(model: model, controller: controller)
                Divider()
            }
            if activeController != nil, let feedback = model.addressFeedback {
                HStack {
                    Text(feedback)
                    Spacer()
                    Button { model.addressFeedback = nil } label: { Image(systemName: "xmark") }
                        .buttonStyle(.plain).accessibilityLabel("Dismiss")
                }
                .font(.callout)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(.yellow.opacity(0.18))
            }
            content
        }
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                NavigationButtons(controller: activeController)
            }
            ToolbarItem(placement: .principal) {
                AddressBar(model: model, controller: activeController, feedback: model.addressFeedback,
                           focusRequests: model.addressFocusRequests) { text in
                    model.submitAddress(text)
                }
                .frame(minWidth: 280, idealWidth: 560, maxWidth: 760)
            }
        }
        // ⌘= zooms in too: "+" needs Shift on most keyboards.
        .background {
            Button("Zoom In") { activeController?.zoomIn() }
                .keyboardShortcut("=")
                .hidden()
                .accessibilityHidden(true)
        }
        .navigationTitle("Nameless") // Generic title: no page title in window lists or previews.
        .toolbar(removing: .title)   // Keep the toolbar's width for the address bar.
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
            get: { savePanel == nil ? activeController?.pendingDownload : nil },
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

    /// Every tab's page stays in the window (see `WebViewHost`). While browsing is blocked the page is
    /// hidden by its tab and the opaque blocked screen is over it.
    private var content: some View {
        ZStack {
            WebViewHost(webViews: model.tabs.compactMap { $0.controller?.webView }, selected: model.selectedTab?.controller?.webView)
            if let controller = activeController {
                if let failure = controller.failure {
                    ErrorPage(failure: failure, url: controller.failedURL) { controller.reload() }
                } else if controller.committedURL == nil {
                    StartPage(model: model)
                }
            } else {
                GateBlockedView(
                    state: model.guardianState,
                    feedback: model.contentShieldFailed
                        ? "Nameless's content rules failed to load, so no page can be opened. Quit and reopen Nameless."
                        : model.addressFeedback,
                    model: model
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.background)
            }
        }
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
            get: { activeController?.pendingDialog },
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
            get: { activeController?.pendingPermission },
            set: { newValue in
                if newValue == nil, let prompt = activeController?.pendingPermission {
                    activeController?.answerPermission(id: prompt.id, granted: false)
                }
            }
        )
    }

    private var externalSchemeBinding: Binding<ExternalSchemePrompt?> {
        Binding(
            get: { activeController?.pendingExternalScheme },
            set: { newValue in
                if newValue == nil, let prompt = activeController?.pendingExternalScheme {
                    _ = activeController?.answerExternalScheme(id: prompt.id, open: false)
                }
            }
        )
    }
}

// MARK: - Toolbar

struct NavigationButtons: View {
    let controller: BrowserTabController?

    var body: some View {
        Button { controller?.goBack() } label: { Image(systemName: "chevron.left") }
            .disabled(!(controller?.canGoBackOrDismiss ?? false))
            .help("Back")
            .keyboardShortcut("[", modifiers: .command)
        Button { controller?.goForward() } label: { Image(systemName: "chevron.right") }
            .disabled(!(controller?.canGoForward ?? false))
            .help("Forward")
            .keyboardShortcut("]", modifiers: .command)
        if controller?.isLoading == true {
            Button { controller?.stopLoading() } label: { Image(systemName: "xmark") }
                .help("Stop")
                .keyboardShortcut(".", modifiers: .command)
        } else {
            Button { controller?.reload() } label: { Image(systemName: "arrow.clockwise") }
                .disabled(controller == nil)
                .help("Reload")
                .keyboardShortcut("r", modifiers: .command)
        }
    }
}

/// UI-01: shows the committed origin when not editing; never suggests, never sends keystrokes anywhere.
struct AddressBar: View {
    let model: BrowserModel
    let controller: BrowserTabController?
    let feedback: String?
    var focusRequests = 0
    let onSubmit: (String) -> Void

    @State private var text = ""
    @FocusState private var isEditing: Bool

    var body: some View {
        HStack(spacing: 6) {
            SecurityIcon(display: controller?.originDisplay)
            ZStack(alignment: .leading) {
                TextField("Search or enter address", text: $text)
                    .textFieldStyle(.plain)
                    .autocorrectionDisabled()
                    .textContentType(nil)
                    .focused($isEditing)
                    .onSubmit { onSubmit(text); isEditing = false }
                    .opacity(isEditing ? 1 : 0)
                if !isEditing {
                    CommittedOrigin(display: controller?.originDisplay)
                        .contentShape(.rect)
                        .onTapGesture { isEditing = true }
                }
            }
            if controller?.originDisplay?.isInternationalized == true {
                Text("IDN")
                    .font(.caption2.weight(.bold))
                    .padding(.horizontal, 4)
                    .background(.orange.opacity(0.25), in: .rect(cornerRadius: 3))
                    .help("This address contains international characters, shown in punycode (xn--) form so look-alike names are visible.")
            }
            if !isEditing { BookmarkStar(model: model) }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 7))
        .onChange(of: isEditing) { _, editing in
            if editing { text = controller?.originDisplay?.editableText ?? "" }
        }
        .onChange(of: focusRequests) { _, _ in isEditing = true }
        .onChange(of: controller?.committedURL) { _, _ in
            if !isEditing { text = controller?.originDisplay?.editableText ?? "" }
        }
    }
}

struct CommittedOrigin: View {
    let display: OriginDisplay?

    var body: some View {
        if let display {
            // Host elided from the left so the registrable end of the name stays visible.
            Text(display.summary)
                .lineLimit(1)
                .truncationMode(.head)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            Text("Search or enter address")
                .foregroundStyle(.tertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct SecurityIcon: View {
    let display: OriginDisplay?

    var body: some View {
        switch display?.security {
        case .secure?:
            Image(systemName: "lock.fill").foregroundStyle(.secondary).help("Encrypted connection (HTTPS)")
        case .notSecure?:
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red).help("Not secure")
        default:
            Image(systemName: "globe").foregroundStyle(.tertiary)
        }
    }
}

struct TabStrip: View {
    @Bindable var model: BrowserModel

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(model.tabs) { tab in
                    TabButton(title: tab.title, isSelected: tab.id == model.selectedTabID,
                              select: { model.selectedTabID = tab.id },
                              close: { model.close(tab) })
                        // Only the tab's number travels with the drag, never its title or address.
                        .draggable(tab.id.uuidString) { Text("Tab").padding(6) }
                        .dropDestination(for: String.self) { dropped, _ in
                            guard let id = dropped.first.flatMap(UUID.init(uuidString:)) else { return false }
                            withAnimation { model.move(id, to: tab.id) }
                            return true
                        }
                        .contextMenu {
                            Button("Close Tab") { model.close(tab) }
                            Button("Close Other Tabs") { model.closeOthers(than: tab) }.disabled(model.tabs.count < 2)
                        }
                }
                Button { model.newTab() } label: { Image(systemName: "plus") }
                    .buttonStyle(.borderless)
                    .help("New Tab")
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
        }
    }
}

struct TabButton: View {
    let title: String
    let isSelected: Bool
    let select: () -> Void
    let close: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Text(title).lineLimit(1).frame(maxWidth: 160, alignment: .leading)
            Button(action: close) { Image(systemName: "xmark").imageScale(.small) }
                .buttonStyle(.borderless)
                .help("Close Tab")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(isSelected ? Color.secondary.opacity(0.18) : .clear, in: .rect(cornerRadius: 6))
        .contentShape(.rect)
        .onTapGesture(perform: select)
    }
}

/// Truthful status label (spec §17.2 rule 10): configured / connected / verified / blocked.
/// "Tunnel verified" appears only when the Guardian's gate is open.
struct GuardianBadge: View {
    let state: GuardianState
    /// The DEBUG harness runs a fake tunnel; it must never show a green "verified" badge.
    var isFakeTunnel = false

    var body: some View {
        if isFakeTunnel {
            Label("Fake tunnel (test)", systemImage: "exclamationmark.shield")
                .labelStyle(.titleAndIcon)
                .foregroundStyle(.orange)
                .help("Offline test harness: the tunnel checks are simulated. Nothing is protected.")
        } else {
            realBadge
        }
    }

    private var realBadge: some View {
        Label(GuardianText.title(for: state), systemImage: state.isProtected ? "checkmark.shield" : "xmark.shield")
            .labelStyle(.titleAndIcon)
            .foregroundStyle(state.isProtected ? .green : .red)
            .help(GuardianText.explanation(for: state))
    }
}

// MARK: - Content

struct GateBlockedView: View {
    let state: GuardianState
    let feedback: String?
    let model: BrowserModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Label("Browsing is blocked", systemImage: "lock.shield")
                    .font(.title2.weight(.semibold))
                Text(GuardianText.explanation(for: state))
                    .fixedSize(horizontal: false, vertical: true)

                let failures = GuardianText.failures(for: state)
                if !failures.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Checks that have not passed").font(.headline)
                        ForEach(failures, id: \.self) { Text("• " + $0) }
                    }
                }

                if let feedback {
                    Text(feedback).foregroundStyle(.secondary)
                }

                if model.tunnelSetup != nil || model.appTunnelSetup != nil {
                    ProtectionSetupView(model: model)
                }

                Divider()
                Text("Nameless does not load any web content, create any website storage, or fall back to your normal network until the VPN tunnel is connected and independently verified.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(32)
            .frame(maxWidth: 640, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Native error page. No "proceed anyway" exists for any failure (TLS-03).
struct ErrorPage: View {
    let failure: NavigationFailure
    let url: URL?
    let retry: () -> Void

    var body: some View {
        let text = ErrorText.describe(failure)
        VStack(alignment: .leading, spacing: 14) {
            Label(text.title, systemImage: text.symbol)
                .font(.title2.weight(.semibold))
            if let host = OriginDisplay.make(for: url)?.summary {
                Text(host).font(.body.monospaced()).foregroundStyle(.secondary)
            }
            Text(text.detail).fixedSize(horizontal: false, vertical: true)
            if text.canRetry {
                Button("Try Again", action: retry).keyboardShortcut(.defaultAction)
            }
        }
        .padding(32)
        .frame(maxWidth: 560, alignment: .leading)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.background)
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
