public import Foundation

/// A Curve25519 key or preshared key: exactly 32 bytes, written as base64 in config files.
///
/// Never printed: `description`, `debugDescription` and the reflection mirror are redacted, so a
/// key cannot reach a log, a crash report or `dump()` by accident (NET-07, APP-08).
/// Limitation: Swift cannot guarantee the bytes are wiped from memory after use.
public struct WireGuardKey: Sendable, Hashable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public static let length = 32
    public let rawValue: Data

    public init?(base64: String) {
        let trimmed = base64.trimmingCharacters(in: .whitespaces)
        // WireGuard keys are 44 base64 characters ending in a single "=".
        guard trimmed.count == 44, trimmed.hasSuffix("="),
              let data = Data(base64Encoded: trimmed), data.count == Self.length else { return nil }
        self.init(rawValue: data)
    }

    public init?(rawValue: Data) {
        guard rawValue.count == Self.length, rawValue.contains(where: { $0 != 0 }) else { return nil }
        self.rawValue = rawValue
    }

    public var base64: String { rawValue.base64EncodedString() }

    public var description: String { "<WireGuard key redacted>" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

    /// A short, non-secret fingerprint for UI (NET-10): first 8 characters of the base64 public key.
    /// Never call this on a private key.
    public var publicFingerprint: String { String(base64.prefix(8)) }
}
