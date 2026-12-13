#if DEBUG
import Foundation
import Observation
import SwiftUI

/// DEBUG ONLY: ISO-02 disk-trace audit (docs/experiments/ISO-02.md). Nameless's sandbox container
/// can be read only by Nameless, so the audit's in-container part runs here: it walks the container
/// and reports every file that contains a marker string (as UTF-8 or UTF-16), the files changed
/// recently, and the size of each folder. It reads only; it writes nothing.
@MainActor
@Observable
final class DiskTraceAudit {
    var marker = ""
    var recentMinutes = "30"
    private(set) var lines: [String] = []
    private(set) var running = false

    func run() async {
        guard !running else { return }
        running = true
        defer { running = false }
        lines = ["Scanning \(NSHomeDirectory())…"]
        let marker = self.marker.trimmingCharacters(in: .whitespaces)
        let since = Date().addingTimeInterval(-60 * (Double(recentMinutes) ?? 30))
        let root = URL(fileURLWithPath: NSHomeDirectory())
        var found = await Task.detached { Self.scan(root: root, marker: marker, since: since) }.value
        let leftover = AppDelegate.savedStateRemovedAtLaunch
        found.insert("Saved window state left by the previous run (removed at launch): \(leftover.isEmpty ? "none" : leftover.joined(separator: ", "))", at: 0)
        let keys = UserDefaults.standard.persistentDomain(forName: Bundle.main.bundleIdentifier ?? "")?.keys.sorted() ?? []
        found.insert("Stored preference keys: \(keys.isEmpty ? "none" : keys.joined(separator: ", "))", at: 1)
        lines = found
    }

    nonisolated static func scan(root: URL, marker: String, since: Date) -> [String] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys, options: []) else {
            return ["Could not read \(root.path)"]
        }
        let needles = marker.isEmpty ? [] : [Data(marker.utf8), marker.data(using: .utf16LittleEndian) ?? Data()]
        var matches: [String] = []
        var recent: [(Date, String)] = []
        var folders: [String: (files: Int, bytes: Int)] = [:]
        var files = 0
        var bytes = 0
        let prefix = root.path.count + 1
        for case let url as URL in walker {
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true, values.isSymbolicLink != true else { continue }
            let relative = String(url.path.dropFirst(prefix))
            let size = values.fileSize ?? 0
            files += 1
            bytes += size
            let folder = relative.split(separator: "/").prefix(3).dropLast().joined(separator: "/")
            folders[folder, default: (0, 0)].files += 1
            folders[folder, default: (0, 0)].bytes += size
            if let modified = values.contentModificationDate, modified > since { recent.append((modified, relative)) }
            if !needles.isEmpty, size <= 64_000_000,
               let data = try? Data(contentsOf: url, options: .mappedIfSafe),
               needles.contains(where: { !$0.isEmpty && data.range(of: $0) != nil }) {
                matches.append(relative)
            }
        }
        let format = ByteCountFormatter()
        var out = ["\(files) files, \(format.string(fromByteCount: Int64(bytes))) under the container"]
        out.append(marker.isEmpty ? "No marker given." : "Files containing the marker: \(matches.count)")
        out += matches.sorted().map { "  MATCH \($0)" }
        out.append("Changed in the last period: \(recent.count)")
        out += recent.sorted { $0.0 > $1.0 }.prefix(60).map { "  \($0.1)" }
        // What AppKit's saved window state describes (key names and window titles only).
        let savedWindows = root.appendingPathComponent("tmp/\(Bundle.main.bundleIdentifier ?? "").savedState/windows.plist")
        if let data = try? Data(contentsOf: savedWindows),
           let windows = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [[String: Any]] {
            out.append("Saved window state describes \(windows.count) window(s):")
            for window in windows {
                let title = window["NSTitle"] as? String ?? "?"
                out.append("  title \"\(title)\" keys: \(window.keys.sorted().joined(separator: ", "))")
            }
        }
        out.append("By folder:")
        out += folders.sorted { $0.value.bytes > $1.value.bytes }.prefix(40).map {
            "  \($0.key.isEmpty ? "." : $0.key): \($0.value.files) files, \(format.string(fromByteCount: Int64($0.value.bytes)))"
        }
        return out
    }
}

struct DiskTraceAuditView: View {
    @State var audit = DiskTraceAudit()

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Disk-trace audit (Debug build)").font(.callout.weight(.semibold))
                Spacer()
                TextField("marker", text: $audit.marker).frame(width: 160)
                TextField("minutes", text: $audit.recentMinutes).frame(width: 50)
                Button(audit.running ? "Scanning…" : "Scan") { Task { await audit.run() } }.disabled(audit.running)
            }
            Text("Searches this app's own container for a marker and lists recently changed files. Reads only.")
                .font(.caption).foregroundStyle(.secondary)
            Text(audit.lines.joined(separator: "\n"))
                .font(.caption2.monospaced())
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(12)
        .background(.blue.opacity(0.06), in: .rect(cornerRadius: 8))
    }
}
#endif
