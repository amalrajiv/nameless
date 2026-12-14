import Foundation
import Testing
@testable import BrowserCore

@Suite("Bookmarks (D-031)")
@MainActor
struct BookmarkTests {
    final class Keys: BookmarkKeySource, @unchecked Sendable {
        var key: Data?
        var locked = false
        var made = 0
        func existingKey() throws -> Data? { if locked { throw CocoaError(.fileReadNoPermission) }; return key }
        func makeKey() throws -> Data {
            if locked { throw CocoaError(.fileReadNoPermission) }
            made += 1
            key = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
            return key!
        }
    }

    @MainActor final class Place {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("nameless-bookmarks-\(UUID().uuidString)/store.sealed")
        let keys = Keys()
        func open() -> BookmarkStore { BookmarkStore(file: file, keys: keys) }
        var bytes: Data? { try? Data(contentsOf: file) }
        deinit { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    }

    let url = URL(string: "https://example.com/a?b=c")!

    @Test func nothingIsWrittenUntilThereIsABookmark() {
        let place = Place()
        _ = place.open()
        #expect(place.bytes == nil && place.keys.made == 0)
    }

    @Test func theyComeBackAndTheFileGivesNothingAway() throws {
        let place = Place()
        let store = place.open()
        #expect(store.add(title: "  My \u{202E}bank\n page ", url: url))
        #expect(!store.add(title: "again", url: url), "once per address")
        #expect(store.bookmark(for: url)?.title == "My bank page")
        let one = try #require(place.bytes)
        for secret in ["example", "bank", "https"] { #expect(one.range(of: Data(secret.utf8)) == nil) }
        #expect(try FileManager.default.attributesOfItem(atPath: place.file.path)[.posixPermissions] as? Int == 0o600)
        store.add(title: "Two", url: URL(string: "https://two.example")!)
        #expect(place.bytes?.count == one.count, "the size does not show how many there are")
        #expect(place.bytes != one)
        #expect(place.open().items == store.items)
        #expect(place.keys.made == 1)
    }

    @Test func anUnreadableFileIsNeverOverwritten() throws {
        let place = Place()
        place.open().add(title: "Keep", url: url)
        let saved = try #require(place.bytes)

        // Keychain locked at launch, then unlocked.
        place.keys.locked = true
        let store = place.open()
        #expect(store.problem == .unreadable && store.items.isEmpty)
        #expect(!store.add(title: "New", url: URL(string: "https://new.example")!))
        #expect(place.bytes == saved)
        place.keys.locked = false
        store.load()
        #expect(store.problem == nil && store.items.map(\.title) == ["Keep"])

        // Key gone, or another key.
        let key = place.keys.key
        place.keys.key = nil
        #expect(place.open().problem == .unreadable)
        place.keys.key = Data(repeating: 7, count: 32)
        #expect(place.open().problem == .unreadable)
        place.keys.key = key

        // Changed by someone else.
        var changed = saved
        changed[changed.count / 2] ^= 1
        try changed.write(to: place.file)
        let damaged = place.open()
        #expect(damaged.problem == .unreadable && damaged.items.isEmpty)
        damaged.removeAll()
        #expect(damaged.problem == nil && place.bytes == nil)
        #expect(damaged.add(title: "Fresh", url: url))
    }

    @Test func aFailedSaveIsReported() {
        let place = Place()
        place.keys.locked = true
        let store = place.open()
        #expect(!store.add(title: "x", url: url))
        #expect(store.problem == .notSaved)
    }

    @Test func renameMoveAndRemove() {
        let store = BookmarkStore(file: nil, keys: Keys())
        for name in ["a", "b", "c", "d"] { store.add(title: name, url: URL(string: "https://\(name).example")!) }
        store.move(fromOffsets: [0], toOffset: 3)
        #expect(store.items.map(\.title) == ["b", "c", "a", "d"])
        store.move(fromOffsets: [1, 3], toOffset: 0)
        #expect(store.items.map(\.title) == ["c", "d", "b", "a"])
        store.move(fromOffsets: [0], toOffset: 4)
        #expect(store.items.map(\.title) == ["d", "b", "a", "c"])
        store.rename(store.items[0].id, to: " new  name ")
        store.rename(store.items[1].id, to: "   ")
        #expect(store.items.map(\.title) == ["new name", "b", "a", "c"])
        store.remove(store.items[0].id)
        #expect(store.items.map(\.title) == ["b", "a", "c"])
    }

    @Test(arguments: ["javascript:alert(1)", "file:///etc/passwd", "data:text/html,x", "https://me:pw@example.com", "about:blank"])
    func onlyPlainWebAddresses(address: String) {
        #expect(Bookmark(title: "x", url: URL(string: address)!) == nil)
    }

    @Test func aPageWithoutATitleGetsItsHost() { #expect(Bookmark(title: " \u{200B} ", url: url)?.title == "example.com") }
}
