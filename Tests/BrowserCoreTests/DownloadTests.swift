import DownloadProtection
import Foundation
import GuardianTestSupport
import NetworkGuardian
import SessionIsolation
import Testing
import WebKit
@testable import BrowserCore

/// Real WebKit downloads, offline: a page offers `blob:` files, which take the same path as any
/// other download from the policy decision to the file on disk.
@Suite("Downloads (PD-02, PD-03, PD-04)", .serialized)
@MainActor
struct DownloadTests {
    @MainActor
    final class Page {
        let fake = FakeTunnel()
        let guardian: NetworkGuardian
        let registry: CapsuleRegistry
        let capsule: Capsule
        let tab: BrowserTabController
        let center: DownloadCenter
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("nameless-download-tests-\(UUID().uuidString)")
        var staging: URL { folder.appendingPathComponent("staging") }

        init() async throws {
            guardian = NetworkGuardian.withFake(fake)
            registry = CapsuleRegistry(latch: guardian.latch)
            registry.apply(await guardian.refresh())
            capsule = registry.makeCapsule()
            center = DownloadCenter(stagingRoot: folder.appendingPathComponent("staging"))
            tab = try BrowserTabController(
                capsule: capsule, latch: guardian.latch, ruleLists: [],
                scope: .offlineHarness(scheme: StringSchemeHandler.scheme),
                schemeHandlers: [StringSchemeHandler.scheme: StringSchemeHandler()], downloads: center
            )
            tab.load(URL(string: "\(StringSchemeHandler.scheme)://test/index.html")!)
            for _ in 0..<100 where tab.title != "Scheme OK" { try await Task.sleep(for: .milliseconds(20)) }
            #expect(tab.title == "Scheme OK")
        }

        deinit { try? FileManager.default.removeItem(at: folder) }

        /// Clicks a link to a file the page made. `evaluateJavaScript` counts as a user gesture.
        func offer(_ name: String, _ bytes: [UInt8], delay: Int? = nil) async throws {
            let click = "const a = document.createElement('a'); a.download = name; a.href = URL.createObjectURL(new Blob([new Uint8Array(bytes)])); document.body.append(a); a.click();"
            let call = "const name = '\(name)', bytes = \(bytes);"
            let script = delay.map { "setTimeout(() => { \(call) \(click) }, \($0));" } ?? "{ \(call) \(click) }"
            _ = try await tab.webView.evaluateJavaScript(script + "; 1")
        }

        func prompt() async throws -> DownloadPrompt? {
            for _ in 0..<150 where tab.pendingDownload == nil && center.notice == nil { try await Task.sleep(for: .milliseconds(20)) }
            return tab.pendingDownload
        }

        func settled(_ item: DownloadItem) async throws {
            for _ in 0..<250 where !item.state.isTerminal && item.warning == nil { try await Task.sleep(for: .milliseconds(20)) }
        }

        func target(_ name: String) -> URL { folder.appendingPathComponent(name) }
        var stagedFiles: [String] { (try? FileManager.default.contentsOfDirectory(atPath: staging.path)) ?? [] }
    }

    @Test func nothingIsWrittenUntilConfirmedAndTheFileIsMarked() async throws {
        let page = try await Page()
        try await page.offer("report.txt", Array("hello".utf8))
        let prompt = try #require(try await page.prompt())
        #expect(prompt.filename == "report.txt" && !prompt.isDangerous && prompt.claimedType.lowercased().contains("text"))
        #expect(prompt.source == "test" && prompt.page == nil, "a file made by the page comes from the page")
        #expect(page.stagedFiles.isEmpty)

        let target = page.target("report.txt")
        page.tab.answerDownload(id: prompt.id, destination: target)
        let item = try #require(page.center.items.first)
        try await page.settled(item)
        #expect(item.state == .exported && item.problem == nil)
        #expect(try Data(contentsOf: target) == Data("hello".utf8))
        #expect(FinishedFile.has(FinishedFile.quarantine, target), "macOS must check it on first open")
        #expect(!FinishedFile.has(FinishedFile.whereFroms, target), "no record of where it came from")
        #expect(page.stagedFiles.isEmpty)
        #expect(page.center.visibleItems.count == 1)
    }

    @Test func declinedMeansNoFile() async throws {
        let page = try await Page()
        try await page.offer("report.txt", Array("hello".utf8))
        let prompt = try #require(try await page.prompt())
        page.tab.answerDownload(id: UUID(), destination: page.target("report.txt"))
        #expect(page.tab.pendingDownload != nil, "an answer to another question is ignored")
        page.tab.answerDownload(id: prompt.id, destination: nil)
        let item = try #require(page.center.items.first)
        try await page.settled(item)
        #expect(item.state == .refused)
        #expect(page.stagedFiles.isEmpty && page.center.visibleItems.isEmpty)
    }

    /// The classic drive-by: opening the page is enough.
    @Test func aPageThatDownloadsOnOpeningIsRefused() async throws {
        let page = try await Page()
        page.tab.load(URL(string: "\(StringSchemeHandler.scheme)://test/drive-by.html")!)
        for _ in 0..<250 where page.center.notice == nil && page.tab.pendingDownload == nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(page.tab.pendingDownload == nil)
        #expect(page.center.notice?.contains("by itself") == true)
        #expect(page.center.items.isEmpty && page.stagedFiles.isEmpty)
    }

    /// Started by a timer, after the click that came before it no longer counts.
    @Test func aDownloadThePageStartsByItselfIsRefused() async throws {
        let page = try await Page()
        try await page.offer("drive-by.txt", Array("x".utf8), delay: 1500)
        for _ in 0..<500 where page.center.notice == nil && page.tab.pendingDownload == nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(page.tab.pendingDownload == nil)
        #expect(page.center.notice?.contains("by itself") == true)
        #expect(page.center.items.isEmpty && page.stagedFiles.isEmpty)
    }

    @Test func onlyOneQuestionAtATime() async throws {
        let page = try await Page()
        try await page.offer("one.txt", [1])
        let first = try #require(try await page.prompt())
        try await page.offer("two.txt", [2])
        for _ in 0..<100 where page.center.notice == nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(page.center.notice?.contains("one at a time") == true)
        #expect(page.tab.pendingDownload == first)
        page.tab.answerDownload(id: first.id, destination: nil)
        try await page.settled(page.center.items[0])
        try await page.offer("three.txt", [3])
        for _ in 0..<150 where page.tab.pendingDownload == nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(page.tab.pendingDownload?.filename == "three.txt", "answered: the next one may ask")
    }

    /// A program dressed up as a document. The name gave no warning, so the content must.
    @Test(arguments: [
        ("invoice.pdf", [0xCF, 0xFA, 0xED, 0xFE, 7, 0, 0, 1] as [UInt8], DownloadWarning.containsSoftware),
        ("photo.jpg", Array("#!/bin/sh\necho hi\n".utf8), .containsSoftware),
        ("notes.txt", Array("%PDF-1.7 ...".utf8), .notWhatItSays),
    ])
    func contentThatDoesNotMatchTheNameIsHeldBack(name: String, bytes: [UInt8], expected: DownloadWarning) async throws {
        for keep in [false, true] {
            let page = try await Page()
            let attention = page.center.attention
            try await page.offer(name, bytes)
            let prompt = try #require(try await page.prompt())
            #expect(!prompt.isDangerous, "nothing about the name says so")
            let target = page.target(name)
            page.tab.answerDownload(id: prompt.id, destination: target)
            let item = page.center.items[0]
            try await page.settled(item)
            #expect(item.warning == expected && item.state == .quarantined)
            #expect(page.center.attention > attention)
            #expect(!FileManager.default.fileExists(atPath: target.path), "not in the user's folder yet")
            await item.resolveWarning(keep: keep)
            #expect(item.state == (keep ? .exported : .refused))
            #expect(FileManager.default.fileExists(atPath: target.path) == keep)
            #expect(page.stagedFiles.isEmpty)
        }
    }

    @Test(arguments: ["setup.dmg", "tool.command", "archive.zip", "invoice.pdf.app", "profile.mobileconfig"])
    func namesThatCanRunSoftwareAreWarnedAboutFirst(name: String) async throws {
        let page = try await Page()
        try await page.offer(name, Array("x".utf8))
        #expect(try await page.prompt()?.isDangerous == true)
    }

    @Test func disguisedNamesAreCleaned() async throws {
        let response = URLResponse(url: URL(string: "https://files.example/x")!, mimeType: "application/octet-stream", expectedContentLength: 10, textEncodingName: nil)
        let prompt = DownloadPrompt(response: response, suggestedFilename: "invoice\u{202E}fdp.app", pageURL: URL(string: "https://shop.example/"))
        #expect(prompt.filename == "invoicefdp.app" && prompt.filenameWasCleaned && prompt.isDangerous)
        #expect(prompt.source == "files.example" && prompt.page == "shop.example", "both hosts are named")
        #expect(DownloadPrompt(response: response, suggestedFilename: "../../etc/x", pageURL: nil).filename.contains("/") == false)
    }

    /// PD-02: the tunnel closing ends the question and the download.
    @Test func theTunnelClosingCancels() async throws {
        let page = try await Page()
        try await page.offer("report.txt", Array("hello".utf8))
        _ = try #require(try await page.prompt())
        page.fake.update { $0.status = .disconnected }
        page.registry.apply(await page.guardian.refresh())
        let item = page.center.items[0]
        try await page.settled(item)
        #expect(page.tab.pendingDownload == nil && item.state == .refused)
        #expect(page.stagedFiles.isEmpty)
    }

    @Test func anExistingFileIsReplacedOnlyByACompleteOne() async throws {
        let page = try await Page()
        let target = page.target("report.txt")
        try FileManager.default.createDirectory(at: page.folder, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: target)
        try await page.offer("report.txt", Array("new".utf8))
        let prompt = try #require(try await page.prompt())
        #expect(try Data(contentsOf: target) == Data("old".utf8))
        page.tab.answerDownload(id: prompt.id, destination: target)
        try await page.settled(page.center.items[0])
        #expect(try Data(contentsOf: target) == Data("new".utf8))
    }

    @Test func wipingForgetsEverythingAndLeftoversGoAtLaunch() async throws {
        let page = try await Page()
        try await page.offer("report.txt", Array("hello".utf8))
        let prompt = try #require(try await page.prompt())
        page.tab.answerDownload(id: prompt.id, destination: page.target("report.txt"))
        try await page.settled(page.center.items[0])
        page.center.wipe()
        #expect(page.center.items.isEmpty && !FileManager.default.fileExists(atPath: page.staging.path))
        try FileManager.default.createDirectory(at: page.staging, withIntermediateDirectories: true)
        try Data([1]).write(to: page.staging.appendingPathComponent("left"))
        _ = DownloadCenter(stagingRoot: page.staging)
        #expect(!FileManager.default.fileExists(atPath: page.staging.path))
    }

    /// Without the mark a file is not handed over.
    @Test func anUnmarkedFileIsNotAccepted() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("x".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(FinishedFile.check(file, named: "x.txt") == .unmarked)
        let target = file.appendingPathExtension("moved")
        #expect(!FinishedFile.move(file, to: target))
        #expect(!FileManager.default.fileExists(atPath: target.path))
    }
}
