import Foundation
import Testing
@testable import DownloadProtection

@Suite("FilenameSanitizer (PD-04)")
struct FilenameSanitizerTests {
    @Test func removesRightToLeftOverride() {
        // "invoice\u{202E}fdp.app" renders as "invoiceppa.pdf".
        let r = FilenameSanitizer.sanitize("invoice\u{202E}fdp.app")
        #expect(r.filename == "invoicefdp.app")
        #expect(r.wasModified)
    }

    @Test func removesInvisibleAndControlCharacters() {
        let r = FilenameSanitizer.sanitize("re\u{200B}port\u{0007}.pdf")
        #expect(r.filename == "report.pdf")
    }

    @Test func neutralisesPathSeparators() {
        #expect(FilenameSanitizer.sanitize("../../.ssh/authorized_keys").filename == "_.._.ssh_authorized_keys")
        #expect(FilenameSanitizer.sanitize("a:b\\c").filename == "a_b_c")
    }

    @Test func noHiddenOrEmptyNames() {
        #expect(FilenameSanitizer.sanitize(".bashrc").filename == "bashrc")
        #expect(FilenameSanitizer.sanitize("...").filename == "download")
        #expect(FilenameSanitizer.sanitize("   ").filename == "download")
        #expect(FilenameSanitizer.sanitize("file.pdf. . ").filename == "file.pdf")
    }

    @Test func flagsDoubleExtensions() {
        #expect(FilenameSanitizer.sanitize("invoice.pdf.app").hasMultipleExtensions)
        #expect(!FilenameSanitizer.sanitize("invoice.pdf").hasMultipleExtensions)
    }

    @Test func truncatesLongNamesKeepingExtension() {
        let long = String(repeating: "a", count: 400) + ".dmg"
        let r = FilenameSanitizer.sanitize(long)
        #expect(r.filename.utf8.count <= 255)
        #expect(r.filename.hasSuffix(".dmg"))
    }

    @Test func plainNamesAreUnchanged() {
        let r = FilenameSanitizer.sanitize("report-2026.pdf")
        #expect(r.filename == "report-2026.pdf")
        #expect(!r.wasModified)
    }
}

@Suite("FileTypePolicy (PD-04)")
struct FileTypePolicyTests {
    let machO = Data([0xCF, 0xFA, 0xED, 0xFE, 0x0C, 0x00, 0x00, 0x01])
    let pdf = Data("%PDF-1.7\n".utf8)
    let zip = Data([0x50, 0x4B, 0x03, 0x04, 0, 0, 0, 0])

    @Test(arguments: ["x.app", "x.dmg", "x.pkg", "x.command", "x.terminal", "x.scpt", "x.jar",
                      "x.webloc", "x.inetloc", "x.mobileconfig", "x.sh", "x.zip"])
    func warnedTypesAreDangerous(name: String) {
        #expect(FileTypePolicy.assess(sanitizedFilename: name, header: Data()).risk == .dangerous)
    }

    @Test func pdfIsNormal() {
        let a = FileTypePolicy.assess(sanitizedFilename: "paper.pdf", header: pdf)
        #expect(a.risk == .normal)
        #expect(!a.extensionMismatch)
    }

    @Test func executableDisguisedAsPdfIsCaught() {
        let a = FileTypePolicy.assess(sanitizedFilename: "paper.pdf", header: machO)
        #expect(a.risk == .dangerous)
        #expect(a.extensionMismatch)
        #expect(a.sniffed == .machO)
    }

    @Test func dangerousInnerExtensionIsCaught() {
        #expect(FileTypePolicy.assess(sanitizedFilename: "photo.app.jpg", header: Data()).risk == .dangerous)
    }

    @Test func zipContentIsDangerousEvenWithBenignName() {
        #expect(FileTypePolicy.assess(sanitizedFilename: "notes.txt", header: zip).risk == .dangerous)
    }

    @Test func distinguishesJavaClassFromFatBinary() {
        let java = Data([0xCA, 0xFE, 0xBA, 0xBE, 0x00, 0x00, 0x00, 0x41])
        let fat = Data([0xCA, 0xFE, 0xBA, 0xBE, 0x00, 0x00, 0x00, 0x02])
        #expect(FileTypePolicy.sniff(java) == .javaClass)
        #expect(FileTypePolicy.sniff(fat) == .universalBinary)
    }

    @Test func scriptsAreDetected() {
        #expect(FileTypePolicy.sniff(Data("#!/bin/sh\n".utf8)) == .script)
        #expect(FileTypePolicy.assess(sanitizedFilename: "readme.txt", header: Data("#!/bin/sh\n".utf8)).risk == .dangerous)
    }
}

@Suite("Download lifecycle (PD-02)")
struct DownloadLifecycleTests {
    @Test func happyPath() {
        #expect(DownloadState.proposed.canTransition(to: .awaitingUserDecision))
        #expect(DownloadState.awaitingUserDecision.canTransition(to: .downloading))
        #expect(DownloadState.downloading.canTransition(to: .quarantined))
        #expect(DownloadState.quarantined.canTransition(to: .exported))
    }

    @Test func noSilentDownloadOrSkippedQuarantine() {
        #expect(!DownloadState.proposed.canTransition(to: .downloading))
        #expect(!DownloadState.downloading.canTransition(to: .exported))
        #expect(!DownloadState.exported.canTransition(to: .downloading))
        #expect(!DownloadState.cancelled.canTransition(to: .downloading))
    }

    @Test func preconditions() {
        #expect(DownloadPreconditions.check(gateOpen: false, scheme: "https", pageScheme: "https", hadUserGesture: true, downloadsInCurrentGesture: 0) == .gateClosed)
        #expect(DownloadPreconditions.check(gateOpen: true, scheme: "http", pageScheme: "https", hadUserGesture: true, downloadsInCurrentGesture: 0) == .insecureScheme)
        #expect(DownloadPreconditions.check(gateOpen: true, scheme: "blob", pageScheme: "http", hadUserGesture: true, downloadsInCurrentGesture: 0) == .insecureScheme)
        #expect(DownloadPreconditions.check(gateOpen: true, scheme: "https", pageScheme: "https", hadUserGesture: false, downloadsInCurrentGesture: 0) == .noUserGesture)
        #expect(DownloadPreconditions.check(gateOpen: true, scheme: "https", pageScheme: "https", hadUserGesture: true, downloadsInCurrentGesture: 1) == .tooManyAutomaticDownloads)
        #expect(DownloadPreconditions.check(gateOpen: true, scheme: "blob", pageScheme: "https", hadUserGesture: true, downloadsInCurrentGesture: 0) == nil)
    }
}
