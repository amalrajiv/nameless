import AppKit
import SwiftUI
import BrowserCore

/// The star in the address bar: keeps or forgets the page that is showing.
struct BookmarkStar: View {
    let model: BrowserModel

    var body: some View {
        if model.canBookmark {
            let isKept = model.currentBookmark != nil
            Button { model.toggleBookmark() } label: {
                Image(systemName: isKept ? "star.fill" : "star").foregroundStyle(isKept ? .yellow : .secondary)
            }
            .buttonStyle(.plain)
            .help(isKept ? "Remove Bookmark" : "Bookmark This Page")
            .accessibilityLabel(isKept ? "Remove Bookmark" : "Bookmark This Page")
        }
    }
}

struct BookmarksButton: View {
    @Bindable var model: BrowserModel

    var body: some View {
        Button { model.isShowingBookmarks.toggle() } label: { Image(systemName: "book") }
            .buttonStyle(.plain)
            .help("Bookmarks")
            .accessibilityLabel("Bookmarks")
            .popover(isPresented: $model.isShowingBookmarks, arrowEdge: .bottom) { BookmarksList(model: model) }
    }
}

struct BookmarksList: View {
    let model: BrowserModel
    @State private var filter = ""

    private var shown: [Bookmark] {
        filter.isEmpty ? model.bookmarks.items : model.bookmarks.items.filter {
            $0.title.localizedCaseInsensitiveContains(filter) || $0.url.absoluteString.localizedCaseInsensitiveContains(filter)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Bookmarks").font(.headline)
            BookmarkProblem(model: model)
            if model.bookmarks.items.isEmpty {
                if model.bookmarks.problem != .unreadable {
                    Text("None yet. Click the star in the address bar to keep a page.").foregroundStyle(.secondary)
                }
            } else {
                if model.bookmarks.items.count > 8 {
                    TextField("Filter", text: $filter).textFieldStyle(.roundedBorder).autocorrectionDisabled()
                }
                List {
                    ForEach(shown) { BookmarkRow(bookmark: $0, model: model) }
                        .onMove { source, destination in model.bookmarks.move(fromOffsets: source, toOffset: destination) }
                        .moveDisabled(!filter.isEmpty)
                }
                .listStyle(.plain)
                .frame(height: min(420, CGFloat(max(1, shown.count)) * 46 + 8))
            }
            Text("Encrypted on this Mac and never synced. Drag to reorder.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(width: 360)
    }
}

struct BookmarkRow: View {
    let bookmark: Bookmark
    let model: BrowserModel
    @State private var newTitle: String?
    @FocusState private var isRenaming: Bool

    var body: some View {
        HStack(spacing: 8) {
            if newTitle != nil {
                TextField("Name", text: Binding(get: { newTitle ?? "" }, set: { newTitle = $0 }))
                    .textFieldStyle(.roundedBorder)
                    .focused($isRenaming)
                    .onSubmit { finish() }
                    .onExitCommand { newTitle = nil }
                    .onChange(of: isRenaming) { _, focused in if !focused { finish() } }
                    .onAppear { isRenaming = true }
            } else {
                Button { model.open(bookmark) } label: {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(bookmark.title).lineLimit(1)
                        // The address, because a title can claim to be any site.
                        Text(OriginDisplay.make(for: bookmark.url)?.summary ?? "").font(.caption).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.head)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                Button { newTitle = bookmark.title } label: { Image(systemName: "pencil") }
                    .buttonStyle(.borderless).help("Rename").accessibilityLabel("Rename \(bookmark.title)")
                Button { model.bookmarks.remove(bookmark.id) } label: { Image(systemName: "trash") }
                    .buttonStyle(.borderless).help("Delete").accessibilityLabel("Delete \(bookmark.title)")
            }
        }
        .frame(height: 34)
        .contextMenu {
            Button("Open") { model.open(bookmark) }
            Button("Open in New Tab") { model.open(bookmark, inNewTab: true) }
            Divider()
            Button("Rename") { newTitle = bookmark.title }
            Button("Delete") { model.bookmarks.remove(bookmark.id) }
        }
    }

    private func finish() {
        if let newTitle { model.bookmarks.rename(bookmark.id, to: newTitle) }
        newTitle = nil
    }
}

struct BookmarkProblem: View {
    let model: BrowserModel
    @State private var confirmsReset = false

    var body: some View {
        switch model.bookmarks.problem {
        case .unreadable?:
            VStack(alignment: .leading, spacing: 8) {
                Label("Your bookmarks cannot be read. The key in your keychain is locked or missing, or the file is damaged. Nothing was changed.", systemImage: "exclamationmark.triangle.fill")
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Try Again") { model.bookmarks.load() }
                    Button("Start Over\u{2026}") { confirmsReset = true }
                }
            }
            .confirmationDialog("Delete all bookmarks and start over?", isPresented: $confirmsReset) {
                Button("Delete All Bookmarks", role: .destructive) { model.bookmarks.removeAll() }
            } message: { Text("They cannot be brought back.") }
        case .notSaved?:
            Label("The last change could not be saved. It will be lost when you quit.", systemImage: "exclamationmark.triangle.fill")
                .fixedSize(horizontal: false, vertical: true)
        case nil:
            EmptyView()
        }
    }
}

/// What an empty tab shows. Drawn by Nameless, not a web page: it loads nothing.
struct StartPage: View {
    let model: BrowserModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("Bookmarks").font(.title2.weight(.semibold))
                BookmarkProblem(model: model)
                if model.bookmarks.items.isEmpty, model.bookmarks.problem == nil {
                    Text("Search or enter an address above. Click the star in the address bar to keep a page here.")
                        .foregroundStyle(.secondary)
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 190), spacing: 12)], alignment: .leading, spacing: 12) {
                    ForEach(model.bookmarks.items) { bookmark in
                        Button { model.open(bookmark) } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(bookmark.title).fontWeight(.medium).lineLimit(1)
                                Text(OriginDisplay.make(for: bookmark.url)?.summary ?? "").font(.caption).foregroundStyle(.secondary)
                                    .lineLimit(1).truncationMode(.head)
                            }
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 10))
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(32)
            .frame(maxWidth: 860, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.background)
    }
}
