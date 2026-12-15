import SwiftUI
import BrowserCore
import NetworkGuardian

/// Behind everything Nameless draws itself: the new tab, the error page and the blocked screen.
struct Backdrop: View {
    var isStopped = false

    var body: some View {
        ZStack {
            if isStopped {
                LinearGradient(colors: [Color(red: 0.36, green: 0.15, blue: 0.13), Color(red: 0.13, green: 0.055, blue: 0.067)], startPoint: .topLeading, endPoint: .bottomTrailing)
            } else {
                Look.deepInk
                GeometryReader { room in
                    let reach = max(room.size.width, room.size.height)
                    RadialGradient(colors: [Color(red: 0.29, green: 0.23, blue: 0.37).opacity(0.9), .clear], center: .init(x: 0.25, y: 0.1), startRadius: 0, endRadius: reach * 0.58)
                    RadialGradient(colors: [Color(red: 0.73, green: 0.47, blue: 0.12).opacity(0.4), .clear], center: .init(x: 0.95, y: 1.05), startRadius: 0, endRadius: reach * 0.55)
                }
            }
        }
        .accessibilityHidden(true)
    }
}

/// Centred while it fits, scrolling when it does not.
private struct CentredScroll<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        GeometryReader { room in
            ScrollView { content.frame(maxWidth: .infinity, minHeight: room.size.height) }
                .scrollBounceBehavior(.basedOnSize)
        }
    }
}

/// What an empty tab shows. Drawn by Nameless, not a web page: it loads nothing.
struct StartPage: View {
    let model: BrowserModel

    var body: some View {
        CentredScroll {
            VStack(spacing: 34) {
                StartField(model: model)
                BookmarkProblem(model: model).frame(maxWidth: 560)
                if model.bookmarks.items.isEmpty, model.bookmarks.problem == nil {
                    Text("Click the star beside an address to keep the page here.")
                        .font(.system(size: 13)).foregroundStyle(Look.dim)
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 84, maximum: 104), spacing: 14)], spacing: 20) {
                        ForEach(model.bookmarks.items) { StartBookmark(model: model, bookmark: $0) }
                    }
                    .frame(maxWidth: min(560, CGFloat(model.bookmarks.items.count) * 118))
                }
            }
            .padding(.horizontal, 32)
            .padding(.bottom, 60)
        }
    }
}

struct StartField: View {
    let model: BrowserModel
    @State private var text = ""
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(spacing: 14) {
            Blanks(width: 16, height: 4.5, gap: 5, color: Look.yellow)
            TextField("Search or enter an address", text: $text)
                .textFieldStyle(.plain)
                .font(.system(size: 17))
                .autocorrectionDisabled()
                .textContentType(nil)
                .focused($isFocused)
                .onSubmit { model.submitAddress(text) }
            if !isFocused { Text("\u{2318}L").font(.system(size: 12)).foregroundStyle(Look.dim).accessibilityHidden(true) }
        }
        .padding(.horizontal, 20)
        .frame(height: 54)
        .frame(maxWidth: 560)
        .background(Color.white.opacity(0.08), in: .rect(cornerRadius: 16))
        .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(Look.yellow.opacity(isFocused ? 0.9 : 0.4), lineWidth: 1) }
        .contentShape(.rect)
        .onTapGesture { isFocused = true }
        .task(id: model.selectedTabID) {
            text = ""
            await takeKeyboard()
        }
        .onChange(of: model.addressFocusRequests) { _, _ in Task { await takeKeyboard() } }
    }
}

extension StartField {
    /// A page that just left the front still has the keyboard for a moment, and then asking does nothing.
    private func takeKeyboard() async {
        for _ in 0..<5 {
            isFocused = true
            try? await Task.sleep(for: .milliseconds(60))
            if Task.isCancelled || isFocused { return }
        }
    }
}

struct StartBookmark: View {
    let model: BrowserModel
    let bookmark: Bookmark
    @State private var isHovered = false

    var body: some View {
        let isHidden = model.hidesNames && !isHovered
        Button { model.open(bookmark) } label: {
            VStack(spacing: 8) {
                if isHidden { HiddenTile(size: 52) } else { SiteTile(url: bookmark.url, size: 52) }
                Group {
                    if isHidden { Blanks(width: 12, height: 3.5, gap: 4) } else { Text(bookmark.title).font(.system(size: 12.5)).lineLimit(1) }
                }
                .frame(height: 16)
            }
            .frame(maxWidth: .infinity)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityLabel(bookmark.title)
        .help(model.hidesNames ? "" : OriginDisplay.make(for: bookmark.url)?.summary ?? "")
    }
}

/// Nothing loads until the VPN is verified. Says what is wrong and, where the user can do something
/// about it, offers the controls.
struct GateBlockedView: View {
    let state: GuardianState
    let feedback: String?
    let model: BrowserModel

    /// The VPN comes back by itself: no controls needed, only patience.
    private var returnsByItself: Bool {
        switch state {
        case .connecting, .verifying, .reconnecting, .blocked: return true
        case .unconfigured, .disconnected, .protected: return false
        }
    }

    var body: some View {
        CentredScroll {
            VStack(alignment: .leading, spacing: 16) {
                Image(systemName: "lock.fill").font(.system(size: 26, weight: .semibold)).foregroundStyle(model.isStopped ? Look.coral : Look.yellow)
                    .accessibilityHidden(true)
                Text(model.isStopped ? "Browsing is stopped" : "Nothing loads yet").font(.system(size: 28, weight: .bold))
                Text(GuardianText.explanation(for: state))
                if model.isStopped { Text("Your pages are hidden, not lost. They come back once the VPN is verified again.") }

                let failures = GuardianText.failures(for: state)
                if !failures.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Checks that have not passed").fontWeight(.semibold)
                        ForEach(failures, id: \.self) { Text("• " + $0) }
                    }
                }
                if let feedback { Text(feedback).foregroundStyle(Look.dim) }

                if model.isStopped && returnsByItself {
                    HStack(spacing: 12) {
                        Blanks(width: 20, height: 5, gap: 6, color: Look.coral)
                        // The bar already says what state the VPN is in.
                        Text("Waiting for the VPN").font(.system(size: 13, weight: .medium))
                        if model.hasSetup { SettingsLink { Text("VPN Settings") }.controlSize(.large) }
                    }
                    .padding(.top, 4)
                } else if model.hasSetup {
                    ProtectionSetupView(model: model)
                    Text("Nameless loads nothing, creates no website storage and never falls back to your normal network until the VPN is connected and verified.")
                        .font(.system(size: 13)).foregroundStyle(Look.dim)
                }
            }
            .font(.system(size: 15))
            .fixedSize(horizontal: false, vertical: true)
            .padding(32)
            .frame(maxWidth: 600, alignment: .leading)
        }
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
            Image(systemName: text.symbol).font(.system(size: 26, weight: .semibold)).foregroundStyle(Look.yellow).accessibilityHidden(true)
            Text(text.title).font(.system(size: 28, weight: .bold))
            if let host = OriginDisplay.make(for: url)?.summary {
                Text(host).font(.body.monospaced()).foregroundStyle(Look.dim).lineLimit(2).truncationMode(.head)
            }
            Text(text.detail).font(.system(size: 15))
            if text.canRetry {
                Button("Try Again", action: retry).keyboardShortcut(.defaultAction).controlSize(.large).padding(.top, 4)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(32)
        .frame(maxWidth: 560, alignment: .leading)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
