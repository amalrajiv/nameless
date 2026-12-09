import Foundation

/// Normalises server-suggested filenames before showing them or proposing them in a save panel (PD-04).
public enum FilenameSanitizer {
    public struct Result: Sendable, Hashable {
        public let filename: String
        /// Bidi controls, path separators or other unsafe characters were removed.
        public let wasModified: Bool
        /// The name has more than one extension, e.g. `invoice.pdf.app`.
        public let hasMultipleExtensions: Bool
    }

    public static let maxUTF8Length = 255
    public static let fallbackName = "download"

    /// Bidirectional formatting characters used to disguise extensions (e.g. U+202E RLO).
    static let bidiControls: Set<Unicode.Scalar> = [
        "\u{200E}", "\u{200F}", "\u{061C}",
        "\u{202A}", "\u{202B}", "\u{202C}", "\u{202D}", "\u{202E}",
        "\u{2066}", "\u{2067}", "\u{2068}", "\u{2069}",
    ]

    /// Invisible characters that can hide part of a name.
    static let invisibles: Set<Unicode.Scalar> = ["\u{200B}", "\u{200C}", "\u{200D}", "\u{2060}", "\u{FEFF}", "\u{00AD}"]

    public static func sanitize(_ suggested: String) -> Result {
        var scalars = String.UnicodeScalarView()
        for scalar in suggested.unicodeScalars {
            if bidiControls.contains(scalar) || invisibles.contains(scalar) { continue }
            if scalar.properties.generalCategory == .control { continue }
            switch scalar {
            case "/", "\\", ":": scalars.append("_")
            default: scalars.append(scalar)
            }
        }
        var name = String(scalars).precomposedStringWithCanonicalMapping
        name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        // No hidden files and no trailing dots/spaces that some tools strip later.
        while name.hasPrefix(".") { name.removeFirst() }
        while name.hasSuffix(".") || name.hasSuffix(" ") { name.removeLast() }
        if name.isEmpty { name = fallbackName }

        name = truncate(name)

        let parts = name.split(separator: ".", omittingEmptySubsequences: true)
        let multiple = parts.count > 2

        return Result(filename: name, wasModified: name != suggested, hasMultipleExtensions: multiple)
    }

    /// Truncates to `maxUTF8Length` bytes, keeping the last extension intact.
    static func truncate(_ name: String) -> String {
        guard name.utf8.count > maxUTF8Length else { return name }
        let ext = (name as NSString).pathExtension
        let suffix = ext.isEmpty ? "" : "." + ext
        var base = ext.isEmpty ? name : String(name.dropLast(suffix.count))
        while (base + suffix).utf8.count > maxUTF8Length, !base.isEmpty {
            base.removeLast()
        }
        return base.isEmpty ? fallbackName + suffix : base + suffix
    }
}
