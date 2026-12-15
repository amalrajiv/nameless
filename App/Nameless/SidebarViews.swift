import AppKit
import SwiftUI
import BrowserCore

/// Tabs and bookmarks, and the address while the bar is folded.
struct Sidebar: View {
    @Bindable var model: BrowserModel
    /// No room for the tools beside the bar.
    let isNarrow: Bool
    let isFakeTunnel: Bool
    /// Out over the page for as long as the pointer is on it.
    var isPeeking = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                if !isPeeking { Spacer() } // the window's own buttons are here
                Button { model.isSidebarShown.toggle() } label: { Image(systemName: "sidebar.left") }
                    .buttonStyle(.panel)
                    .help(isPeeking ? "Keep Sidebar Open" : "Hide Sidebar. It slides out when you point at the left edge.")
                    .accessibilityLabel(isPeeking ? "Keep Sidebar Open" : "Hide Sidebar")
                if isPeeking { Spacer() }
                HideNamesButton(model: model)
            }
            .frame(height: Look.firstRow)
            // The rest starts below the title bar. Anything of ours in the title bar's area below this row, such as
            // the address once the bar had folded, stopped the row's buttons taking clicks (found 15 Dec 2026).
            if !isPeeking { Color.clear.frame(height: max(0, model.titleBarHeight - Look.margin - Look.firstRow)) }

            // Not when it slides out from hiding: the strip above already shows the address.
            if model.isBarFolded && !isPeeking {
                AddressCard(model: model, isFakeTunnel: isFakeTunnel)
                    .padding(.top, 4)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }

            Button { model.newTab() } label: {
                HStack(spacing: 10) {
                    Image(systemName: "plus").font(.system(size: 12, weight: .semibold)).frame(width: 18)
                    Text("New Tab").font(.system(size: 13, weight: .medium))
                    Spacer()
                }
                .foregroundStyle(Look.dim)
                .rowShape(isSelected: false)
            }
            .buttonStyle(.plain)
            .padding(.top, model.isBarFolded ? 8 : 4)

            ScrollView {
                VStack(spacing: 2) {
                    ForEach(Array(model.tabs.enumerated()), id: \.element.id) { index, tab in
                        TabRow(model: model, tab: tab, number: index + 1)
                    }
                }
            }
            .scrollIndicators(.never)
            .scrollBounceBehavior(.basedOnSize)

            if !model.bookmarks.items.isEmpty || model.bookmarks.problem != nil { SidebarBookmarks(model: model) }

            if model.isBarFolded || isNarrow {
                HStack(spacing: 2) { Tools(model: model) }.frame(maxWidth: .infinity, alignment: .trailing).padding(.top, 6)
            }
        }
        .padding([.horizontal, .bottom], 8)
        .frame(width: Look.sidebarWidth)
        .frame(maxHeight: .infinity)
    }
}

private extension View {
    func rowShape(isSelected: Bool, isHovered: Bool = false) -> some View {
        padding(.horizontal, 10)
            .frame(height: 34)
            .background(isSelected ? Look.fill : isHovered ? Color.white.opacity(0.07) : .clear, in: .rect(cornerRadius: 9))
            .contentShape(.rect(cornerRadius: 9))
    }
}

/// Turns the names of other tabs and of bookmarks into blanks, for when someone can see the screen.
struct HideNamesButton: View {
    @Bindable var model: BrowserModel

    var body: some View {
        let isOn = model.hidesNames
        Button { model.hidesNames.toggle() } label: {
            HStack(spacing: 5) {
                Image(systemName: isOn ? "eye.slash.fill" : "eye").font(.system(size: 11.5, weight: .semibold))
                Text(isOn ? "Hidden" : "Hide").font(.system(size: 11.5, weight: .semibold))
            }
            .foregroundStyle(isOn ? Look.onYellow : Look.dim)
            // As far from the top of the panel as from its side. The same width for both words, so nothing beside it moves.
            .frame(width: 86, height: Look.firstRow - 16)
            .background(isOn ? Look.yellow : Look.fill, in: .capsule)
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help(isOn ? "Show the names of tabs and bookmarks" : "Hide the names of tabs and bookmarks")
        .accessibilityLabel("Hide names of tabs and bookmarks")
        .accessibilityValue(isOn ? "On" : "Off")
    }
}

struct TabRow: View {
    let model: BrowserModel
    let tab: Tab
    let number: Int
    @State private var isHovered = false

    var body: some View {
        let isSelected = tab.id == model.selectedTabID
        let isHidden = model.hidesNames && !isSelected && !isHovered
        Button { model.selectedTabID = tab.id } label: {
            HStack(spacing: 10) {
                if isHidden {
                    HiddenTile(number: number)
                    Blanks()
                } else {
                    if let url = tab.controller?.committedURL ?? tab.pendingURL {
                        SiteTile(url: url, isDimmed: !model.isProtected)
                    } else {
                        Blanks(width: 4.5, height: 2.5, gap: 2, color: Look.yellow).frame(width: 18)
                    }
                    Text(tab.title).font(.system(size: 13, weight: isSelected ? .semibold : .medium)).foregroundStyle(Look.text).lineLimit(1)
                }
                Spacer(minLength: isSelected || isHovered ? 18 : 0)
            }
            .rowShape(isSelected: isSelected, isHovered: isHovered)
        }
        .buttonStyle(.plain)
        // Hiding is for eyes on the screen; VoiceOver still reads the name.
        .accessibilityLabel(tab.title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .overlay(alignment: .trailing) {
            if isSelected || isHovered {
                Button { model.close(tab) } label: { Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)).foregroundStyle(Look.dim) }
                    .buttonStyle(.panel).help("Close Tab").accessibilityLabel("Close \(tab.title)").padding(.trailing, 3)
            }
        }
        .onHover { isHovered = $0 }
        // Only the tab's number travels with the drag, never its title or address.
        .draggable(tab.id.uuidString) { Text("Tab").padding(6) }
        .dropDestination(for: String.self) { dropped, _ in
            guard let id = dropped.first.flatMap(UUID.init(uuidString:)) else { return false }
            withAnimation { model.move(id, to: tab.id) }
            return true
        }
        .contextMenu {
            let url = tab.controller?.committedURL
            Button("Reload") { tab.controller?.reload() }.disabled(tab.controller == nil)
            Button("Duplicate Tab") { if let url { model.open(url, at: .newTab(inBackground: false), from: tab) } }.disabled(url == nil)
            Button("Open in New Window") { if let url { model.app.openInNewWindow(url) } }.disabled(url == nil)
            Button("Copy Address") {
                NSPasteboard.general.clearContents()
                if let url { NSPasteboard.general.setString(url.absoluteString, forType: .string) }
            }
            .disabled(url == nil)
            Divider()
            Button("Close Tab") { model.close(tab) }
            Button("Close Other Tabs") { model.closeOthers(than: tab) }.disabled(model.tabs.count < 2)
        }
    }
}

struct SidebarBookmarks: View {
    @Bindable var model: BrowserModel

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text("Bookmarks").font(.system(size: 11, weight: .semibold)).foregroundStyle(Look.dim)
                Spacer()
                Button { model.isShowingBookmarks.toggle() } label: {
                    Image(systemName: model.bookmarks.problem == nil ? "ellipsis" : "exclamationmark.triangle.fill")
                }
                .buttonStyle(.panel).help("Edit Bookmarks").accessibilityLabel("Edit Bookmarks")
                .popover(isPresented: $model.isShowingBookmarks, arrowEdge: .trailing) { BookmarksList(model: model).preferredColorScheme(.dark) }
            }
            .padding(.leading, 10)
            ScrollView {
                VStack(spacing: 2) { ForEach(model.bookmarks.items) { SidebarBookmark(model: model, bookmark: $0) } }
            }
            .scrollIndicators(.never)
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: CGFloat(min(6, model.bookmarks.items.count)) * 36)
        }
        .padding(.top, 8)
    }
}

struct SidebarBookmark: View {
    let model: BrowserModel
    let bookmark: Bookmark
    @State private var isHovered = false

    var body: some View {
        Button { model.open(bookmark) } label: {
            HStack(spacing: 10) {
                if model.hidesNames && !isHovered {
                    HiddenTile()
                    Blanks()
                } else {
                    SiteTile(url: bookmark.url, isDimmed: !model.isProtected)
                    Text(bookmark.title).font(.system(size: 13, weight: .medium)).foregroundStyle(Look.text).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .rowShape(isSelected: false, isHovered: isHovered)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityLabel(bookmark.title)
        // The address, because a title can claim to be any site. Not while names are hidden.
        .help(model.hidesNames ? "" : OriginDisplay.make(for: bookmark.url)?.summary ?? "")
        .contextMenu {
            Button("Open") { model.open(bookmark) }
            Button("Open in New Tab") { model.open(bookmark, inNewTab: true) }
            Divider()
            Button("Edit Bookmarks\u{2026}") { model.isShowingBookmarks = true }
            Button("Delete") { model.bookmarks.remove(bookmark.id) }
        }
    }
}

/// The address and the VPN's state while the bar is folded: the page is never without them (UI-01).
struct AddressCard: View {
    let model: BrowserModel
    let isFakeTunnel: Bool

    var body: some View {
        let controller = model.activeController
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button { model.focusAddressBar() } label: {
                    HStack(spacing: 8) {
                        SecurityIcon(display: controller?.originDisplay).font(.system(size: 11, weight: .semibold))
                        CommittedOrigin(display: controller?.originDisplay).font(.system(size: 13, weight: .semibold))
                        InternationalBadge(display: controller?.originDisplay)
                        RelaxedBadge(controller: controller)
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .help("Change the address")
                BookmarkStar(model: model)
            }
            .padding(.horizontal, 12)
            .frame(height: 38)
            Rectangle().fill(.white.opacity(0.12)).frame(height: 1)
            HStack(spacing: 2) {
                GuardianBadge(state: model.guardianState, isFakeTunnel: isFakeTunnel)
                Spacer(minLength: 4)
                NavigationButtons(controller: controller)
            }
            .padding(.leading, 12)
            .padding(.trailing, 4)
            .frame(height: 34)
        }
        .background(Look.fill)
        .overlay(alignment: .bottom) { LoadingLine(controller: controller) }
        .clipShape(.rect(cornerRadius: 12))
    }
}
