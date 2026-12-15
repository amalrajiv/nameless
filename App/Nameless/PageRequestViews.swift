import AppKit
import SwiftUI
import BrowserCore

/// A page's message box. The site is named above its words, which are set apart, so a page cannot pass
/// them off as Nameless's own.
struct PageDialogSheet: View {
    let dialog: PageDialog
    let answer: (PageDialogAnswer, _ silence: Bool) -> Void

    @State private var text = ""
    @State private var silence = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("\(dialog.origin) says:", systemImage: "text.bubble")
                .font(.headline)
                .lineLimit(2)
                .truncationMode(.head)
            ScrollView {
                Text(verbatim: dialog.message)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
            .frame(maxHeight: 220)
            .fixedSize(horizontal: false, vertical: true)
            .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 8))
            if case .prompt = dialog.kind {
                TextField("Answer to the page", text: $text)
                    .autocorrectionDisabled()
                    .onSubmit { answer(.ok(text), silence) }
            }
            if dialog.canBeSilenced {
                Toggle("Stop messages from this site in this tab", isOn: $silence)
            }
            HStack {
                Spacer()
                if dialog.kind != .alert {
                    Button("Cancel") { answer(.cancel, silence) }.keyboardShortcut(.cancelAction)
                }
                Button("OK") { answer(.ok(text), silence) }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 420)
        .onAppear { if case .prompt(let defaultText) = dialog.kind { text = defaultText } }
    }
}

/// Shows the file panel for a page's upload button. The page gets what the user picks, nothing else.
@MainActor
enum UploadPanel {
    static func make(for prompt: UploadPrompt) -> NSOpenPanel {
        let panel = NSOpenPanel()
        let site = prompt.page.map { "\(prompt.site), inside a page on \($0)," } ?? prompt.site
        panel.message = prompt.wantsFolder
            ? "Choose a folder for \(site). Every file inside it is handed over."
            : "Choose what to give to \(site). Photos can contain the place they were taken."
        panel.prompt = "Upload"
        panel.canChooseFiles = !prompt.wantsFolder
        panel.canChooseDirectories = prompt.wantsFolder
        panel.allowsMultipleSelection = prompt.allowsMultiple
        panel.canCreateDirectories = false
        #if DEBUG
        // Tests start in a folder of their own, away from the user's files.
        if let folder = ProcessInfo.processInfo.environment["NAMELESS_DEBUG_UPLOAD_FOLDER"] {
            panel.directoryURL = URL(fileURLWithPath: folder, isDirectory: true)
        }
        #endif
        return panel
    }
}

/// Find on page. What is typed stays in Nameless: the page is not told.
struct FindBar: View {
    @Bindable var model: BrowserModel
    let controller: BrowserTabController
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(Look.dim)
            TextField("Find on page", text: $model.findText)
                .textFieldStyle(.plain)
                .autocorrectionDisabled()
                .frame(width: 180)
                .focused($isFocused)
                .onSubmit { model.findNext(); isFocused = true }
                .onExitCommand { model.closeFind() }
            Button { model.findNext(backwards: true) } label: { Image(systemName: "chevron.up") }
                .help("Find Previous").accessibilityLabel("Find Previous")
            Button { model.findNext() } label: { Image(systemName: "chevron.down") }
                .help("Find Next").accessibilityLabel("Find Next")
            if model.findFailed {
                Text("Not found").foregroundStyle(Look.coral)
            }
            Button { model.closeFind() } label: { Image(systemName: "xmark") }
                .help("Done").accessibilityLabel("Done")
        }
        .buttonStyle(.panel)
        .font(.system(size: 13))
        .padding(.leading, 16)
        .padding(.trailing, 8)
        .frame(height: 40)
        .glassPanel(.capsule)
        .fixedSize()
        .onAppear { isFocused = true }
        .onChange(of: model.findRequests) { _, _ in isFocused = true }
        .onChange(of: model.selectedTabID) { _, _ in model.forgetFindResult() }
        .task(id: model.findText) { await model.findWhileTyping(in: controller) }
    }
}

/// Shown only while the page is not at its actual size.
struct ZoomButton: View {
    let controller: BrowserTabController?

    var body: some View {
        if let controller, controller.zoom != 1 {
            Button { controller.resetZoom() } label: { Text(controller.zoom, format: .percent.precision(.fractionLength(0))) }
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: .medium).monospacedDigit())
                .foregroundStyle(Look.dim)
                .fixedSize()
                .help("Page zoom. Click for actual size.")
                .accessibilityLabel("Page zoom \(Int((controller.zoom * 100).rounded())) percent. Reset to actual size")
        }
    }
}

struct SearchSettings: View {
    @Bindable var model: BrowserModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Search").font(.headline)
            Picker("Search with", selection: $model.searchEngine) {
                ForEach(SearchEngine.allCases) { Text($0.displayName).tag(SearchEngine?.some($0)) }
                Divider()
                Text("Off: only open addresses").tag(SearchEngine?.none)
            }
            .fixedSize()
            Text("Words typed in the address bar go to this search engine through the VPN, and only when you press Return. Nothing is sent while you type.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 10))
    }
}
