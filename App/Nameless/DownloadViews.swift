import AppKit
import SwiftUI
import BrowserCore

/// PD-02, PD-04: what is being offered and by whom, before anything is written.
struct DownloadSheet: View {
    let prompt: DownloadPrompt
    let answer: (Bool) -> Void

    var body: some View {
        DelayedConfirmation(
            symbol: prompt.isDangerous ? "exclamationmark.triangle.fill" : "arrow.down.circle",
            title: "Save \u{201C}\(prompt.filename)\u{201D}?",
            detail: Self.detail(prompt),
            confirmTitle: prompt.isDangerous ? "Save Anyway\u{2026}" : "Save\u{2026}",
            cancelTitle: "Don't Save",
            confirmEnabled: true,
            answer: answer
        )
    }

    static func detail(_ prompt: DownloadPrompt) -> String {
        var lines = [
            "From: \(prompt.source)" + (prompt.page.map { ", through a page on \($0)" } ?? ""),
            "Type: \(prompt.claimedType)" + (prompt.size.map { " \u{00B7} \($0.formatted(.byteCount(style: .file)))" } ?? " \u{00B7} size unknown"),
        ]
        if prompt.isDangerous {
            lines.append("\nThis kind of file can contain software, and opening it can give that software access to your Mac. Save it only if you expected it and trust the site.")
        }
        if prompt.hasMultipleExtensions { lines.append("\nThe name has more than one extension. Only the last one counts.") }
        if prompt.filenameWasCleaned { lines.append("\nThe site's name for it had hidden or misleading characters. Nameless removed them.") }
        return lines.joined(separator: "\n")
    }
}

/// Opens the downloads list. Appears once there is something to show.
struct DownloadsButton: View {
    let center: DownloadCenter
    @State private var isOpen = false

    var body: some View {
        Group {
            if !center.visibleItems.isEmpty || center.notice != nil {
                Button { isOpen.toggle() } label: {
                    Image(systemName: needsAnswer ? "exclamationmark.triangle.fill" : center.activeCount > 0 ? "arrow.down.circle.fill" : "arrow.down.circle")
                        .foregroundStyle(needsAnswer ? Look.coral : Look.text)
                }
                .buttonStyle(.panel)
                .help("Downloads")
                .accessibilityLabel("Downloads")
                .popover(isPresented: $isOpen, arrowEdge: .bottom) { DownloadsList(center: center).preferredColorScheme(.dark) }
            }
        }
        .onChange(of: center.attention) { _, _ in isOpen = true }
    }

    private var needsAnswer: Bool { center.items.contains { $0.warning != nil } }
}

struct DownloadsList: View {
    let center: DownloadCenter

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Downloads").font(.headline)
                Spacer()
                Button("Clear List") { center.clear() }.controlSize(.small)
            }
            if let notice = center.notice {
                Label(notice, systemImage: "hand.raised").font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            ForEach(center.visibleItems) { DownloadRow(item: $0) }
            Text("Nameless never opens downloads. This list is forgotten when you quit; the files stay.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(width: 360)
    }
}

struct DownloadRow: View {
    let item: DownloadItem

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(item.filename).lineLimit(1).truncationMode(.middle)
                Spacer()
                if item.state == .downloading {
                    Button("Cancel") { item.cancel() }.controlSize(.small)
                } else if item.state == .exported, let destination = item.destination {
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([destination]) }.controlSize(.small)
                }
            }
            if item.state == .downloading, item.totalBytes > 0 {
                ProgressView(value: min(1, Double(item.receivedBytes) / Double(item.totalBytes)))
            }
            if let warning = item.warning {
                Label(Self.describe(warning), systemImage: "exclamationmark.triangle.fill")
                    .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Spacer()
                    Button("Keep Anyway") { Task { await item.resolveWarning(keep: true) } }
                    Button("Delete") { Task { await item.resolveWarning(keep: false) } }.keyboardShortcut(.defaultAction)
                }
                .controlSize(.small)
            } else {
                Text(status).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var status: String {
        switch item.state {
        case .downloading:
            let received = item.receivedBytes.formatted(.byteCount(style: .file))
            return item.totalBytes > 0 ? "\(received) of \(item.totalBytes.formatted(.byteCount(style: .file)))" : received
        case .exported: return "Saved. macOS checks it the first time you open it."
        case .quarantined: return "Checking\u{2026}"
        default: return item.problem ?? "Stopped."
        }
    }

    static func describe(_ warning: DownloadWarning) -> String {
        switch warning {
        case .containsSoftware: return "This file can run software, although its name does not say so. That is a common trick. Delete it unless you are sure."
        case .notWhatItSays: return "The content is a different kind of file than its name says."
        }
    }
}
