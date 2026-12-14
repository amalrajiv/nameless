import Foundation
import Testing
import WebKit
@testable import ContentShield

@Suite("Ad and tracker lists (CS-01, CS-02)", .serialized)
@MainActor
struct TrackerShieldTests {
    final class Web: @unchecked Sendable {
        var answers: [String: Data] = [:]
        var asked = 0
        func fetch(_ url: URL) throws -> Data { asked += 1; guard let data = answers[url.lastPathComponent] else { throw URLError(.notConnectedToInternet) }; return data }
    }

    @MainActor final class Place {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("nameless-filters-\(UUID().uuidString)")
        let name = "nameless-filters-\(UUID().uuidString)"
        let web = Web()
        lazy var store = WKContentRuleListStore(url: folder)!
        lazy var defaults = UserDefaults(suiteName: name)!
        let sources = [FilterSource(name: "a", url: URL(string: "https://lists.example/a.txt")!, authors: "", licence: "", title: "A", minimumLines: 3),
                       FilterSource(name: "b", url: URL(string: "https://lists.example/b.txt")!, authors: "", licence: "", title: "B", minimumLines: 3)]

        init() { web.answers = ["a.txt": Self.list("A", ["||ads.example^", "||more.example^$script"]), "b.txt": Self.list("B", ["||spy.example^$third-party"])] }
        deinit { try? FileManager.default.removeItem(at: folder); UserDefaults.standard.removePersistentDomain(forName: name) }

        static func list(_ title: String, _ rules: [String]) -> Data { Data((["[Adblock Plus 2.0]", "! Title: \(title)", "!"] + rules + [""]).joined(separator: "\n").utf8) }
        func shield() -> TrackerShield { let web = web; return TrackerShield(sources: sources, store: store, defaults: defaults) { try web.fetch($0) } }
        func stored() async -> Set<String> { Set((await store.availableIdentifiers() ?? []).filter { $0.hasPrefix("nameless.") }) }
    }

    @Test func listsAreFetchedUsedAndThereAtTheNextLaunch() async throws {
        let place = Place()
        let shield = place.shield()
        await shield.load()
        #expect(!shield.isReady && shield.isDue())
        var changes = 0
        shield.onChange = { changes += 1 }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        await shield.update(now: now)
        #expect(shield.isReady && shield.filters == 3 && shield.problem == nil && changes == 1)
        #expect(!shield.isDue(at: now.addingTimeInterval(3600)) && shield.isDue(at: now.addingTimeInterval(86_400)))

        let next = place.shield()
        await next.load()
        #expect(next.isReady && next.filters == 3 && next.updated == now && place.web.asked == 2)

        // A later update replaces the rules and leaves none of the old ones behind.
        let before = await place.stored()
        await next.update(now: now.addingTimeInterval(90_000))
        let after = await place.stored()
        #expect(next.isReady && before.isDisjoint(with: after) && after.count == before.count)
    }

    @Test(arguments: ["missing", "error page", "wrong list", "cut off", "emptied", "not text"])
    func whateverGoesWrongTheRulesInUseStay(fault: String) async throws {
        let place = Place()
        let shield = place.shield()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        await shield.update(now: now)
        let (rules, stored) = (shield.ruleLists, await place.stored())
        switch fault {
        case "missing": place.web.answers["b.txt"] = nil
        case "error page": place.web.answers["b.txt"] = Data("<html>\n\n\n\n\n503</html>".utf8)
        case "wrong list": place.web.answers["b.txt"] = Place.list("Something else", ["||x.example^", "||y.example^"])
        case "cut off": place.web.answers["b.txt"] = Data("[Adblock Plus 2.0]\n! Title: B".utf8)
        case "emptied": place.web.answers = ["a.txt": Place.list("A", ["||ads.example^", "! nothing"]), "b.txt": Place.list("B", ["! nothing", "!"])]
        default: place.web.answers["b.txt"] = Data([0xff, 0xfe, 0x00])
        }
        let later = now.addingTimeInterval(90_000)
        await shield.update(now: later)
        #expect(shield.problem != nil && shield.ruleLists == rules && shield.updated == now)
        #expect(await place.stored() == stored)
        #expect(!shield.isDue(at: later.addingTimeInterval(60)) && shield.isDue(at: later.addingTimeInterval(16 * 60)), "tries again, but not at once")
    }

    @Test func aRuleWebKitRefusesIsLeftOut() async throws {
        let place = Place()
        func rule(_ filter: String) -> String { "{\"trigger\":{\"url-filter\":\"\(filter)\"},\"action\":{\"type\":\"block\"}}" }
        let rules = (0..<40).map { rule("site\($0)") } + [rule("a{2}")] + (40..<70).map { rule("site\($0)") } + [rule("(x|y)")]
        #expect(await RuleCompiler(store: place.store).compile("[\(rules.joined(separator: ","))]", identifier: "nameless.test") != nil)
        #expect(await place.stored() == ["nameless.test"], "nothing of the search is left")
        #expect(await RuleCompiler(store: place.store).compile("not json", identifier: "nameless.test2") == nil)
    }

    @Test func theRealListsAreTheOnesExpected() {
        #expect(FilterSource.all.allSatisfy { $0.url.scheme == "https" && $0.url.host() == "easylist.to" && $0.url.query() == nil })
        let text = "[Adblock Plus 2.0]\n! Version: 1\n! Title: EasyList\n" + String(repeating: "||x^\n", count: 20_000)
        #expect(FilterSource.all[0].accepts(text) && !FilterSource.all[1].accepts(text))
    }

    @Test func nothingIsFetchedWithoutATunnelOrInTheClear() async {
        let fetcher = ListFetcher { nil }
        await #expect(throws: (any Error).self) { try await fetcher.fetch(URL(string: "https://example.com/")!) }
        let clear = ListFetcher { .ephemeral }
        await #expect(throws: (any Error).self) { try await clear.fetch(URL(string: "http://example.com/")!) }
    }

    @Test func switchingOffCoversTheSiteAndWhatIsBelowIt() {
        let exceptions = SiteExceptions()
        func url(_ s: String) -> URL { URL(string: s)! }
        exceptions.set(true, for: url("https://www.news.example/a"))
        #expect(exceptions.contains(url("https://news.example/")) && exceptions.contains(url("https://live.news.example/")))
        #expect(!exceptions.contains(url("https://othernews.example/")) && !exceptions.contains(url("https://example/")))
        exceptions.set(false, for: url("https://live.news.example/"))
        #expect(!exceptions.contains(url("https://news.example/")), "on again for the page the user is looking at")
    }
}
