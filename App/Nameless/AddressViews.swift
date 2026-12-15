import SwiftUI
import WebKit
import BrowserCore
import NetworkGuardian

/// The floating bar: where you are, whether the VPN is verified, and how to go elsewhere.
struct FloatingBar: View {
    let model: BrowserModel
    let isFakeTunnel: Bool
    let showsTools: Bool

    var body: some View {
        let color = model.isStopped ? Look.stopped : Look.ink
        HStack(spacing: Look.margin) {
            Spacer(minLength: 0)
            HStack(spacing: 10) {
                HStack(spacing: 2) { NavigationButtons(controller: model.activeController) }
                AddressBar(model: model, controller: model.activeController)
                    .frame(minWidth: 130, idealWidth: 340, maxWidth: 420)
                ZoomButton(controller: model.activeController)
                GuardianBadge(state: model.guardianState, isFakeTunnel: isFakeTunnel)
            }
            .padding(.leading, 8)
            .padding(.trailing, 16)
            .frame(height: Look.barHeight)
            .overlay(alignment: .bottom) { LoadingLine(controller: model.activeController) }
            .glassPanel(.capsule, color: color)
            Spacer(minLength: 0)
            if showsTools {
                HStack(spacing: 2) { Tools(model: model) }
                    .padding(.horizontal, 10)
                    .frame(height: Look.barHeight)
                    .glassPanel(.capsule, color: color)
            }
        }
    }
}

/// Replaces the sidebar when it is tucked away. It takes its own space, so it never covers the page.
/// While the bar is folded away it names the site and the VPN's state (UI-01); while the bar is out, the
/// bar does, and saying it twice would only be noise.
struct Strip: View {
    let model: BrowserModel
    let isFakeTunnel: Bool

    var body: some View {
        HStack(spacing: 14) {
            Button { model.isSidebarShown = true } label: { Image(systemName: "sidebar.left") }
                .buttonStyle(.panel).help("Show Sidebar").accessibilityLabel("Show Sidebar")
            if model.isBarFolded { HStack(spacing: 0) { NavigationButtons(controller: model.activeController) } }
            Spacer(minLength: 0)
            if model.isBarFolded { address }
            Spacer(minLength: 0)
        }
        .padding(.leading, 78) // the window's own buttons
        .padding(.trailing, model.isBarFolded ? 182 : 106)
        .frame(height: Look.stripHeight)
        .frame(maxWidth: .infinity)
        .foregroundStyle(Look.text)
        .background { (model.isStopped ? Look.stopped : Look.ink).contentShape(.rect).gesture(WindowDragGesture()) }
        .environment(\.colorScheme, .dark)
    }

    private var address: some View {
        HStack(spacing: 14) {
            Button { model.focusAddressBar() } label: {
                HStack(spacing: 6) {
                    SecurityIcon(display: model.activeController?.originDisplay).font(.system(size: 10, weight: .semibold))
                    Group {
                        if let display = model.activeController?.originDisplay { OriginText(display: display) }
                        else { Text("Search or enter address").lineLimit(1) }
                    }
                    .font(.system(size: 12, weight: .semibold))
                    InternationalBadge(display: model.activeController?.originDisplay)
                    RelaxedBadge(controller: model.activeController)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .help("Change the address")
            GuardianBadge(state: model.guardianState, isFakeTunnel: isFakeTunnel)
        }
        .transition(.opacity)
    }
}

/// UI-01: shows the committed origin when not editing; never suggests, never sends keystrokes anywhere.
struct AddressBar: View {
    let model: BrowserModel
    let controller: BrowserTabController?

    @State private var text = ""
    @FocusState private var isEditing: Bool

    var body: some View {
        HStack(spacing: 8) {
            if model.isOnStartPage, !isEditing {
                Blanks(width: 13, height: 3.5, gap: 4, color: Look.yellow)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    .contentShape(.rect)
                    .onTapGesture { model.focusAddressBar() }
            } else {
                SecurityIcon(display: controller?.originDisplay).font(.system(size: 11, weight: .semibold))
                ZStack(alignment: .leading) {
                    TextField("Search or enter address", text: $text)
                        .textFieldStyle(.plain)
                        .autocorrectionDisabled()
                        .textContentType(nil)
                        .focused($isEditing)
                        .onSubmit { model.submitAddress(text); isEditing = false }
                        .onExitCommand { isEditing = false }
                        .opacity(isEditing ? 1 : 0)
                    if !isEditing {
                        CommittedOrigin(display: controller?.originDisplay)
                            .frame(maxHeight: .infinity)
                            .contentShape(.rect)
                            .onTapGesture { isEditing = true }
                    }
                }
                InternationalBadge(display: controller?.originDisplay)
                if !isEditing { RelaxedBadge(controller: controller); BookmarkStar(model: model) }
            }
        }
        .font(.system(size: 13.5, weight: .medium))
        .onChange(of: isEditing) { _, editing in
            controller?.keepsBar = editing
            if editing { text = controller?.originDisplay?.editableText ?? "" }
        }
        .onChange(of: model.addressFocusRequests) { _, _ in if !model.isOnStartPage { isEditing = true } }
        .onChange(of: controller?.committedURL) { _, _ in
            if !isEditing { text = controller?.originDisplay?.editableText ?? "" }
        }
        .onChange(of: model.selectedTabID) { _, _ in isEditing = false }
    }
}

struct CommittedOrigin: View {
    let display: OriginDisplay?

    var body: some View {
        if let display {
            OriginText(display: display).frame(maxWidth: .infinity, alignment: .leading)
        } else {
            Text("Search or enter address")
                .foregroundStyle(Look.dim)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// A site's name with the owner's part plain and everything before it quieter (UI-01). Elided from the
/// left, so a long name cannot push the owner's part out of sight.
struct OriginText: View {
    let display: OriginDisplay

    var body: some View {
        let parts = display.emphasis
        var lead = AttributedString(parts.lead)
        lead.foregroundColor = Look.dim.opacity(0.8)
        var owner = AttributedString(parts.owner)
        owner.foregroundColor = Look.text
        return Text(lead + owner)
            .lineLimit(1)
            .truncationMode(.head)
            .accessibilityLabel(parts.lead.isEmpty ? parts.owner : "\(parts.owner), at \(display.summary)")
    }
}

struct InternationalBadge: View {
    let display: OriginDisplay?

    var body: some View {
        if display?.isInternationalized == true {
            Text("IDN")
                .font(.caption2.weight(.bold))
                .foregroundStyle(Look.onYellow)
                .padding(.horizontal, 4)
                .background(Look.yellow, in: .rect(cornerRadius: 3))
                .help("This address contains international characters, shown in punycode (xn--) form so look-alike names are visible.")
        }
    }
}

struct SecurityIcon: View {
    let display: OriginDisplay?

    var body: some View {
        switch display?.security {
        case .secure?:
            Image(systemName: "lock.fill").foregroundStyle(Look.dim).help("Encrypted connection (HTTPS)").accessibilityLabel("Encrypted connection")
        case .notSecure?:
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Look.coral).help("Not secure").accessibilityLabel("Not secure")
        default:
            Image(systemName: "globe").foregroundStyle(Look.dim).accessibilityHidden(true)
        }
    }
}

struct NavigationButtons: View {
    let controller: BrowserTabController?

    var body: some View {
        Group {
            Button { controller?.goBack() } label: { Image(systemName: "chevron.left") }
                .disabled(!(controller?.canGoBackOrDismiss ?? false))
                .help("Back. Right-click for earlier pages.").accessibilityLabel("Back")
                .contextMenu { pages(controller?.backPages ?? []) }
            Button { controller?.goForward() } label: { Image(systemName: "chevron.right") }
                .disabled(!(controller?.canGoForward ?? false))
                .help("Forward. Right-click for later pages.").accessibilityLabel("Forward")
                .contextMenu { pages(controller?.forwardPages ?? []) }
            if controller?.isLoading == true {
                Button { controller?.stopLoading() } label: { Image(systemName: "xmark") }
                    .help("Stop").accessibilityLabel("Stop")
            } else {
                Button { controller?.reload() } label: { Image(systemName: "arrow.clockwise") }
                    .disabled(controller == nil)
                    .help("Reload").accessibilityLabel("Reload")
            }
        }
        .buttonStyle(.panel)
    }
}

extension NavigationButtons {
    /// This tab's earlier or later pages. Kept by WebKit in memory for the tab, and gone with it.
    @ViewBuilder func pages(_ list: [WKBackForwardListItem]) -> some View {
        ForEach(Array(list.prefix(15).enumerated()), id: \.offset) { _, page in
            Button(page.title.flatMap { $0.isEmpty ? nil : $0 } ?? OriginDisplay.make(for: page.url)?.summary ?? "Page") { controller?.go(to: page) }
        }
    }
}

/// Where the link under the pointer leads (D-045), the owner's part set apart, so a link cannot pass
/// for someone else's. Read from the page as the pointer moves.
struct LinkPreview: View {
    let url: URL

    var body: some View {
        HStack(spacing: 6) {
            if let display = OriginDisplay.make(for: url) {
                SecurityIcon(display: display).font(.system(size: 10, weight: .semibold))
                OriginText(display: display).font(.system(size: 12, weight: .semibold)).layoutPriority(1)
                let rest = url.path(percentEncoded: false) + (url.query().map { "?" + $0 } ?? "")
                if rest.count > 1 { Text(rest).font(.system(size: 12)).foregroundStyle(Look.dim).lineLimit(1).truncationMode(.middle) }
            } else {
                Text(url.absoluteString).font(.system(size: 12)).lineLimit(1).truncationMode(.middle)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 28)
        .frame(maxWidth: 520, alignment: .leading)
        .fixedSize(horizontal: true, vertical: false)
        .glassPanel(.capsule)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// How far the page has loaded, as a line along the bottom of the address.
struct LoadingLine: View {
    let controller: BrowserTabController?

    var body: some View {
        if let controller, controller.isLoading {
            GeometryReader { room in
                Rectangle().fill(Look.yellow).frame(width: room.size.width * max(0.04, controller.progress))
            }
            .frame(height: 2)
            .animation(.easeOut(duration: 0.2), value: controller.progress)
            .accessibilityHidden(true)
        }
    }
}

/// Truthful status label (spec §17.2 rule 10): configured / connected / verified / blocked.
/// "VPN verified" appears only when the Guardian's gate is open.
struct GuardianBadge: View {
    let state: GuardianState
    /// The DEBUG harness runs a fake tunnel; it must never show a "verified" badge.
    var isFakeTunnel = false

    var body: some View {
        Group {
            if isFakeTunnel {
                badge("Fake tunnel", "exclamationmark.shield.fill", Look.coral)
                    .help("Offline test harness: the tunnel checks are simulated. Nothing is protected.")
            } else {
                badge(GuardianText.badge(for: state), state.isProtected ? "checkmark.shield.fill" : "xmark.shield.fill", state.isProtected ? Look.yellow : Look.coral)
                    .help(GuardianText.explanation(for: state))
            }
        }
        .fixedSize()
    }

    private func badge(_ text: String, _ symbol: String, _ color: Color) -> some View {
        HStack(spacing: 5) {
            Image(systemName: symbol).font(.system(size: 12, weight: .semibold)).foregroundStyle(color)
            Text(text).font(.system(size: 12, weight: .semibold)).foregroundStyle(Look.text)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Blocking, downloads, settings, and wiping everything.
struct Tools: View {
    let model: BrowserModel
    @State private var confirmsWipe = false

    var body: some View {
        ShieldButton(model: model)
        DownloadsButton(center: model.downloads)
        if model.hasSetup {
            SettingsLink { Image(systemName: "gearshape") }
                .buttonStyle(.panel).help("Settings").accessibilityLabel("Settings")
        }
        Button { confirmsWipe = true } label: { Image(systemName: "flame") }
            .buttonStyle(.panel).help("New Session: close every tab and forget everything in them").accessibilityLabel("New Session")
            .confirmationDialog("Close every tab and forget everything in them?", isPresented: $confirmsWipe) {
                Button("Wipe and Start Over", role: .destructive) { model.newSession() }
            } message: { Text("Sign-ins, cookies and the list of downloads go too. Bookmarks and saved files stay.") }
    }
}

/// Links other apps sent, each waiting for Open or Ignore (D-040). The owner's part of the address stands
/// out, and the whole address is there to read, because the app that sent it may not be honest.
struct IncomingLinkCards: View {
    let model: BrowserModel

    var body: some View {
        let waiting = model.incomingLinks.waiting
        // Only in the window the user is in, not once per window.
        let isFront = model.app.frontWindow === model || model.app.frontWindow == nil
        if isFront, let url = waiting.first {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("A link from another app", systemImage: "arrow.down.forward.app").font(.system(size: 12, weight: .semibold)).foregroundStyle(Look.dim)
                    Spacer()
                    if waiting.count > 1 { Text("\(waiting.count - 1) more waiting").font(.system(size: 12)).foregroundStyle(Look.dim) }
                }
                if let display = OriginDisplay.make(for: url) {
                    HStack(spacing: 6) {
                        SecurityIcon(display: display).font(.system(size: 11, weight: .semibold))
                        OriginText(display: display).font(.system(size: 15, weight: .semibold))
                        InternationalBadge(display: display)
                    }
                    Text(display.editableText).font(.system(size: 12).monospaced()).foregroundStyle(Look.dim)
                        .lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                }
                HStack {
                    Text("Nothing has loaded. Open it only if you meant to.").font(.system(size: 12)).foregroundStyle(Look.dim)
                    Spacer()
                    Button("Ignore") { model.ignoreIncoming(url) }.buttonStyle(QuietButtonStyle())
                    Button("Open") { model.openIncoming(url) }.buttonStyle(YellowButtonStyle())
                }
            }
            .padding(16)
            .frame(width: 460)
            .glassPanel(.rect(cornerRadius: 18))
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }
}
