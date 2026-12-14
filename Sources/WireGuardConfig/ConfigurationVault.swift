public import Foundation
import Security

/// Where the tunnel keeps the WireGuard configuration (and its private key) between
/// starts (NET-07). Abstracted so the start-up decision can be unit-tested without a keychain.
public protocol ConfigurationStore: Sendable {
    func load() throws -> String?
    func save(_ configuration: String) throws
    func delete() throws
}

/// Stores the configuration as a generic-password item.
///
/// **Whole-Mac mode** (`.extensionSystemKeychain`): the packet-tunnel System Extension runs as root in a global context, so its default keychain is
/// the file-based **System keychain** (`/Library/Keychains/System.keychain`): encrypted at rest,
/// root-owned, and the item's access list trusts only the creating (signed) extension. The app
/// never reads it: it cannot (spec §8.11, DTS forum 133933), and it does not need to.
///
/// Limitation: root can read it, and the key is in the extension's memory while the tunnel is up
/// (spec NET-07 limitations).
///
/// **Nameless-only mode** (`.appKeychain`): the app itself runs the tunnel, so the item is in the
/// user's data-protection keychain, readable only by apps signed with Nameless's identity, only
/// while the Mac is unlocked, and never synced or restored to another Mac (D-027).
public struct KeychainConfigurationVault: ConfigurationStore {
    public enum Place: Sendable { case extensionSystemKeychain, appKeychain }

    public static let service = "app.nameless.tunnel.wireguard-configuration"
    public static let account = "active"

    private let place: Place

    public init(_ place: Place = .extensionSystemKeychain) { self.place = place }

    public enum VaultError: Error, Equatable {
        case status(OSStatus)
        case undecodable
    }

    private var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: Self.account,
            // false: the file-based keychain, which is the System keychain for the root extension.
            kSecUseDataProtectionKeychain as String: place == .appKeychain,
        ]
    }

    public func load() throws -> String? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw VaultError.status(status) }
        guard let data = result as? Data, let text = String(data: data, encoding: .utf8) else { throw VaultError.undecodable }
        return text
    }

    public func save(_ configuration: String) throws {
        let data = Data(configuration.utf8)
        let update = SecItemUpdate(baseQuery as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else { throw VaultError.status(update) }
        var add = baseQuery
        add[kSecValueData as String] = data
        add[kSecAttrLabel as String] = "Nameless WireGuard configuration"
        if place == .appKeychain { add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly }
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else { throw VaultError.status(status) }
    }

    public func delete() throws {
        let status = SecItemDelete(baseQuery as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw VaultError.status(status) }
    }
}

/// Which configuration a start uses (pure, unit-tested).
public enum StartConfigurationSource: Equatable, Sendable {
    /// The app supplied one: use it and store it (replacing any stored one).
    case supplied(String)
    /// No configuration supplied (user Connect without re-importing, or on-demand): use the stored one.
    case stored(String)
    case none
}

public enum StartConfigurationResolver {
    public static func resolve(options: [String: NSObject]?, store: any ConfigurationStore) -> (StartConfigurationSource, storeError: (any Error)?) {
        if let supplied = options?[TunnelStartOption.wireGuardConfiguration] as? String {
            return (.supplied(supplied), nil)
        }
        do {
            if let stored = try store.load() { return (.stored(stored), nil) }
            return (.none, nil)
        } catch {
            return (.none, error)
        }
    }
}
