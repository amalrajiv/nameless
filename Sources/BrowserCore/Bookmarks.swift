public import Foundation
public import Observation
import CryptoKit
import Security

/// A site the user chose to keep.
public struct Bookmark: Codable, Identifiable, Sendable, Hashable {
    public let id: UUID
    public var title: String
    public let url: URL

    static let maxTitle = 200

    /// `nil` unless it is a web address. The title comes from the page, so it is cleaned.
    init?(title: String, url: URL) {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""), let host = url.host(percentEncoded: false), !host.isEmpty,
              url.user(percentEncoded: false) == nil, url.absoluteString.utf8.count <= URLIntake.maxLength else { return nil }
        id = UUID()
        self.url = url
        self.title = Self.clean(title) ?? host
    }

    static func clean(_ title: String) -> String? {
        let line = PageDialog.clean(title).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return line.isEmpty ? nil : String(line.prefix(maxTitle))
    }
}

/// Where the key to the bookmarks file is kept.
public protocol BookmarkKeySource: Sendable {
    /// The key, or `nil` when there is none yet. Throws when it exists but cannot be had now.
    func existingKey() throws -> Data?
    func makeKey() throws -> Data
}

/// Bookmarks (D-031): in memory, and in one encrypted file. The only thing Nameless saves about sites.
///
/// A file that cannot be read is never overwritten: adding is refused until the user starts over, so a
/// locked keychain or a damaged file does not cost them their bookmarks.
@MainActor
@Observable
public final class BookmarkStore {
    public enum Problem: Sendable, Hashable {
        /// The file is there, but the key is not or the file is damaged.
        case unreadable
        case notSaved
    }

    public private(set) var items: [Bookmark] = []
    public private(set) var problem: Problem?

    @ObservationIgnored private let file: URL?
    @ObservationIgnored private let keys: any BookmarkKeySource
    private static let purpose = Data("nameless-bookmarks-v1".utf8)
    /// The file grows in steps, so its size does not give away how many there are.
    static let padding = 4096

    /// `file` is `nil` to keep bookmarks in memory only (the offline harness).
    public init(file: URL?, keys: any BookmarkKeySource) {
        self.file = file
        self.keys = keys
        load()
    }

    public static func production() -> BookmarkStore {
        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        return BookmarkStore(file: folder?.appendingPathComponent("Nameless", isDirectory: true).appendingPathComponent("store.sealed"),
                             keys: KeychainBookmarkKey())
    }

    public static func inMemory() -> BookmarkStore { BookmarkStore(file: nil, keys: KeychainBookmarkKey()) }

    /// Reads the file again, for when the keychain was locked.
    public func load() {
        guard let file, FileManager.default.fileExists(atPath: file.path) else { return }
        do {
            guard let key = try keys.existingKey() else { problem = .unreadable; return }
            let box = try AES.GCM.SealedBox(combined: Data(contentsOf: file))
            let plain = try AES.GCM.open(box, using: SymmetricKey(data: key), authenticating: Self.purpose)
            items = try JSONDecoder().decode([Bookmark].self, from: plain)
            problem = nil
        } catch {
            problem = .unreadable
        }
    }

    public func bookmark(for url: URL?) -> Bookmark? { url.flatMap { url in items.first { $0.url == url } } }

    @discardableResult
    public func add(title: String, url: URL) -> Bool {
        guard problem != .unreadable, bookmark(for: url) == nil, let new = Bookmark(title: title, url: url) else { return false }
        return change { $0.append(new) }
    }

    public func remove(_ id: Bookmark.ID) { change { $0.removeAll { $0.id == id } } }

    public func rename(_ id: Bookmark.ID, to title: String) {
        guard let title = Bookmark.clean(title) else { return }
        change { items in
            if let index = items.firstIndex(where: { $0.id == id }) { items[index].title = title }
        }
    }

    public func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        change { items in
            let moving = source.map { items[$0] }
            let target = destination - source.count { $0 < destination }
            for index in source.reversed() { items.remove(at: index) }
            items.insert(contentsOf: moving, at: target)
        }
    }

    /// Deletes every bookmark and the file. Also the way out of `unreadable`.
    public func removeAll() {
        items = []
        problem = nil
        if let file, FileManager.default.fileExists(atPath: file.path), (try? FileManager.default.removeItem(at: file)) == nil { problem = .notSaved }
    }

    @discardableResult
    private func change(_ edit: (inout [Bookmark]) -> Void) -> Bool {
        guard problem != .unreadable else { return false }
        edit(&items)
        do {
            try save()
            problem = nil
            return true
        } catch {
            problem = .notSaved
            return false
        }
    }

    private func save() throws {
        guard let file else { return }
        var plain = try JSONEncoder().encode(items)
        plain.append(Data(repeating: 0x20, count: Self.padding - plain.count % Self.padding)) // spaces: still JSON
        let key = try keys.existingKey() ?? keys.makeKey()
        guard let sealed = try AES.GCM.seal(plain, using: SymmetricKey(data: key), authenticating: Self.purpose).combined else { throw CocoaError(.fileWriteUnknown) }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try sealed.write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}

/// The key in the data-protection keychain: Nameless's own access group, only while this Mac is
/// unlocked, never synced or moved to another Mac. So a copy of the file (a backup, a stolen disk) is
/// of no use without this Mac's keychain, and bookmarks do not survive a move to a new Mac.
struct KeychainBookmarkKey: BookmarkKeySource {
    struct Unavailable: Error { let status: OSStatus }

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "app.nameless.NamelessBrowser.store-key",
         kSecAttrAccount as String: "bookmarks", kSecUseDataProtectionKeychain as String: true]
    }

    func existingKey() throws -> Data? {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query.merging([kSecReturnData as String: true]) { $1 } as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let key = result as? Data, key.count == 32 else { throw Unavailable(status: status) }
        return key
    }

    func makeKey() throws -> Data {
        let key = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        let item = query.merging([
            kSecValueData as String: key, kSecAttrSynchronizable as String: false,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]) { $1 }
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else { throw Unavailable(status: status) }
        return key
    }
}
