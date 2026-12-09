public import Foundation

/// Type-aware download warnings (PD-04). Swift-only parsing of a few leading bytes; no archive
/// is ever expanded and nothing is executed or previewed.
public enum FileTypePolicy {
    public enum SniffedKind: String, Sendable, Hashable {
        case machO
        case universalBinary
        case javaClass
        case script
        case zip
        case xar           // .pkg installers
        case pdf
        case png
        case jpeg
        case gif
        case unknown
    }

    public enum Risk: Int, Sendable, Hashable, Comparable {
        case normal = 0
        /// Executable-capable content: blocking warning, explicit confirmation required.
        case dangerous = 1

        public static func < (lhs: Risk, rhs: Risk) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    public struct Assessment: Sendable, Hashable {
        public let risk: Risk
        public let sniffed: SniffedKind
        /// The file's content does not match its extension (e.g. `.pdf` that is a Mach-O).
        public let extensionMismatch: Bool
        public let hasMultipleExtensions: Bool
    }

    /// Extensions that are executable-capable on macOS (spec PD-04 list plus common equivalents).
    public static let dangerousExtensions: Set<String> = [
        "app", "dmg", "pkg", "mpkg", "command", "terminal", "tool", "scpt", "scptd", "applescript",
        "jar", "webloc", "inetloc", "fileloc", "mobileconfig", "sh", "bash", "zsh", "csh", "ksh", "fish",
        "py", "pl", "rb", "php", "js", "jxa", "workflow", "action", "prefpane", "saver", "kext",
        "plugin", "bundle", "dylib", "so", "osax", "qlgenerator", "mdimporter", "service", "shortcut",
        "iso", "img", "sparseimage", "sparsebundle", "toast",
    ]

    /// Archives can contain an `.app`; they get the dangerous warning too because Nameless never
    /// looks inside them.
    public static let archiveExtensions: Set<String> = ["zip", "tar", "tgz", "gz", "bz2", "xz", "7z", "rar", "xip", "cpio", "aar"]

    public static func sniff(_ header: Data) -> SniffedKind {
        let b = [UInt8](header.prefix(8))
        func starts(_ sig: [UInt8]) -> Bool { b.count >= sig.count && Array(b.prefix(sig.count)) == sig }

        if starts([0xCF, 0xFA, 0xED, 0xFE]) || starts([0xCE, 0xFA, 0xED, 0xFE])
            || starts([0xFE, 0xED, 0xFA, 0xCF]) || starts([0xFE, 0xED, 0xFA, 0xCE]) {
            return .machO
        }
        if starts([0xCA, 0xFE, 0xBA, 0xBE]) {
            // Fat Mach-O and Java class files share this magic. Java's next u16 is a minor
            // version and its following u16 a major version >= 45; fat headers store a small arch count.
            if b.count >= 8 {
                let major = UInt16(b[6]) << 8 | UInt16(b[7])
                return major >= 45 ? .javaClass : .universalBinary
            }
            return .universalBinary
        }
        if starts([0x23, 0x21]) { return .script }                       // "#!"
        if starts([0x50, 0x4B, 0x03, 0x04]) || starts([0x50, 0x4B, 0x05, 0x06]) { return .zip }
        if starts([0x78, 0x61, 0x72, 0x21]) { return .xar }               // "xar!"
        if starts([0x25, 0x50, 0x44, 0x46]) { return .pdf }               // "%PDF"
        if starts([0x89, 0x50, 0x4E, 0x47]) { return .png }
        if starts([0xFF, 0xD8, 0xFF]) { return .jpeg }
        if starts([0x47, 0x49, 0x46, 0x38]) { return .gif }
        return .unknown
    }

    public static func assess(sanitizedFilename: String, header: Data) -> Assessment {
        let ext = (sanitizedFilename as NSString).pathExtension.lowercased()
        let allExtensions = sanitizedFilename.lowercased().split(separator: ".").dropFirst().map(String.init)
        let sniffed = sniff(header)

        let executableContent: Set<SniffedKind> = [.machO, .universalBinary, .javaClass, .script, .xar]
        let anyDangerousExtension = allExtensions.contains { dangerousExtensions.contains($0) || archiveExtensions.contains($0) }
        let dangerous = anyDangerousExtension || executableContent.contains(sniffed) || sniffed == .zip

        return Assessment(
            risk: dangerous ? .dangerous : .normal,
            sniffed: sniffed,
            extensionMismatch: mismatch(ext: ext, sniffed: sniffed),
            hasMultipleExtensions: allExtensions.count > 1
        )
    }

    /// Extensions each sniffed kind may legitimately use. Unknown content is never a mismatch.
    static func mismatch(ext: String, sniffed: SniffedKind) -> Bool {
        let allowed: Set<String>
        switch sniffed {
        case .unknown: return false
        case .machO, .universalBinary: allowed = ["", "dylib", "so", "bundle", "plugin", "kext", "o"]
        case .javaClass: allowed = ["class"]
        case .script: allowed = ["sh", "bash", "zsh", "csh", "ksh", "fish", "command", "tool", "py", "pl", "rb", "php", "js", ""]
        case .zip: allowed = ["zip", "jar", "docx", "xlsx", "pptx", "odt", "ods", "odp", "epub", "apk", "ipa", "xpi", "pages", "numbers", "key", "aar"]
        case .xar: allowed = ["pkg", "mpkg", "xar", "xip"]
        case .pdf: allowed = ["pdf", "ai"]
        case .png: allowed = ["png"]
        case .jpeg: allowed = ["jpg", "jpeg", "jpe"]
        case .gif: allowed = ["gif"]
        }
        return !allowed.contains(ext)
    }
}
