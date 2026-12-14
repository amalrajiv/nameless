public import Foundation

/// A message box the page asked for: `alert()`, `confirm()` or `prompt()`. The page waits for the
/// answer. Everything in it was written by the page, so the UI says whose words they are.
public struct PageDialog: Identifiable, Sendable, Hashable {
    public enum Kind: Sendable, Hashable {
        case alert
        case confirm
        case prompt(defaultText: String)
    }

    public let id: UUID
    public let kind: Kind
    /// The page's origin, in display form.
    public let origin: String
    public let message: String
    /// The page has shown one before, so the user is offered a way to stop them.
    public let canBeSilenced: Bool

    static let maxLength = 1_000
    static let maxLines = 20

    /// Shortens the page's text and removes characters that hide or reorder it.
    static func clean(_ text: String) -> String {
        let visible = text.prefix(maxLength + 1).unicodeScalars.filter { scalar in
            scalar == "\n" || !(scalar.properties.generalCategory == .control || scalar.properties.generalCategory == .format)
        }
        var lines = String(String.UnicodeScalarView(visible)).split(separator: "\n", omittingEmptySubsequences: false)
        let shortened = text.count > maxLength || lines.count > maxLines
        lines = Array(lines.prefix(maxLines))
        return String(lines.joined(separator: "\n").prefix(maxLength)) + (shortened ? "\u{2026}" : "")
    }
}

public enum PageDialogAnswer: Sendable, Hashable {
    case cancel
    /// OK, with the typed text for a prompt.
    case ok(String?)
}

/// A page asked for files (an upload button). It gets only what the user picks.
public struct UploadPrompt: Identifiable, Sendable, Hashable {
    public let id: UUID
    /// Who gets the files, in display form.
    public let site: String
    /// The page it is part of, when that is another site.
    public let page: String?
    public let allowsMultiple: Bool
    /// The page asks for a whole folder: everything in it is handed over.
    public let wantsFolder: Bool
}

/// Page zoom, in the steps other browsers use.
enum PageZoom {
    static let steps: [Double] = [0.5, 0.67, 0.75, 0.8, 0.9, 1, 1.1, 1.25, 1.5, 1.75, 2, 2.5, 3]

    static func next(after zoom: Double) -> Double { steps.first { $0 > zoom + 0.001 } ?? steps.last! }
    static func previous(before zoom: Double) -> Double { steps.last { $0 < zoom - 0.001 } ?? steps.first! }
}
