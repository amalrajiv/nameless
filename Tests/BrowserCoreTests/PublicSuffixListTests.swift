import Foundation
import Testing
@testable import BrowserCore

@Suite("Public Suffix List (UI-01)")
struct PublicSuffixListTests {
    /// The rule kinds the real list uses, in its own format.
    let list = PublicSuffixList(text: """
        // ===BEGIN ICANN DOMAINS===
        com
        uk
        co.uk
        jp
        *.kawasaki.jp
        !city.kawasaki.jp
        日本
        // ===BEGIN PRIVATE DOMAINS===
        github.io
        """)

    @Test func theOwnersPartOfAName() {
        #expect(list.registrableDomain(of: "www.example.com") == "example.com")
        #expect(list.registrableDomain(of: "example.com") == "example.com")
        #expect(list.registrableDomain(of: "a.b.c.example.co.uk") == "example.co.uk")
    }

    @Test func aLongNameCannotPassForSomeoneElses() {
        #expect(list.registrableDomain(of: "paypal.com.secure-login.example.com") == "example.com")
        #expect(list.registrableDomain(of: "accounts.google.com.evil.co.uk") == "evil.co.uk")
    }

    @Test func privateSuffixesBelongToTheirUsers() {
        #expect(list.registrableDomain(of: "evil.github.io") == "evil.github.io")
        #expect(list.registrableDomain(of: "github.io") == nil)
    }

    @Test func wildcardsAndTheirExceptions() {
        #expect(list.registrableDomain(of: "www.shop.kawasaki.jp") == "www.shop.kawasaki.jp")
        #expect(list.registrableDomain(of: "shop.kawasaki.jp") == nil)
        #expect(list.registrableDomain(of: "www.city.kawasaki.jp") == "city.kawasaki.jp")
    }

    @Test func internationalSuffixesMatchTheirPunycode() {
        // 日本 is xn--wgv71a.
        #expect(list.suffix(of: "xn--eckwd4c7c.xn--wgv71a") == "xn--wgv71a")
        #expect(list.registrableDomain(of: "www.xn--eckwd4c7c.xn--wgv71a") == "xn--eckwd4c7c.xn--wgv71a")
    }

    @Test func namesNotOnTheListUseTheirLastLabel() {
        #expect(list.registrableDomain(of: "a.b.unknowntld") == "b.unknowntld")
    }

    @Test func addressesAndBareSuffixesHaveNoOwnerPart() {
        #expect(list.registrableDomain(of: "93.184.216.34") == nil)
        #expect(list.registrableDomain(of: "[2606:4700::1111]") == nil)
        #expect(list.registrableDomain(of: "co.uk") == nil)
        #expect(list.registrableDomain(of: "") == nil)
    }

    @Test func caseAndTrailingDotsDoNotMatter() {
        #expect(list.registrableDomain(of: "WWW.Example.COM.") == "example.com")
    }
}

@Suite("The bundled Public Suffix List (UI-01)")
struct BundledPublicSuffixListTests {
    let list = PublicSuffixList.bundled

    @Test func isTheRealList() {
        #expect(!list.isEmpty)
        #expect(list.suffix(of: "example.co.uk") == "co.uk")
    }

    @Test func realNames() {
        #expect(list.registrableDomain(of: "accounts.google.co.uk") == "google.co.uk")
        #expect(list.registrableDomain(of: "www.bbc.co.uk") == "bbc.co.uk")
        #expect(list.registrableDomain(of: "en.wikipedia.org") == "wikipedia.org")
        #expect(list.registrableDomain(of: "someone.github.io") == "someone.github.io")
        #expect(list.registrableDomain(of: "someone.blogspot.com") == "someone.blogspot.com")
        #expect(list.registrableDomain(of: "www.city.kawasaki.jp") == "city.kawasaki.jp")
    }

    @Test func lookAlikes() {
        for (host, owner) in [
            ("paypal.com.secure-login.example", "secure-login.example"),
            ("www.apple.com-support.example", "com-support.example"),
            ("login.microsoftonline.com.evil.co.uk", "evil.co.uk"),
            ("appleid.apple.com.github.io.evil.example", "evil.example"),
        ] { #expect(list.registrableDomain(of: host) == owner, "\(host)") }
    }
}

@Suite("Whose site it is, in the address (UI-01)")
struct OriginEmphasisTests {
    func display(_ s: String) -> OriginDisplay { OriginDisplay.make(for: URL(string: s)!)! }

    @Test func theOwnersPartIsSetApart() {
        let parts = display("https://paypal.com.secure-login.example/signin").emphasis
        #expect(parts.lead == "paypal.com.")
        #expect(parts.owner == "secure-login.example")
    }

    @Test func aPortStaysWithTheOwnersPart() {
        let parts = display("https://www.example.com:8443/").emphasis
        #expect(parts == ("www.", "example.com:8443"))
    }

    @Test func whenThereIsNoOwnerPartAllOfItIsPlain() {
        #expect(display("https://93.184.216.34/").emphasis == ("", "93.184.216.34"))
        #expect(display("about:blank").emphasis == ("", "about:blank"))
    }

    @Test func internationalLookAlikesStayInPunycode() {
        // Cyrillic "а" in place of Latin "a".
        let parts = display("https://login.аpple.com/").emphasis
        #expect(parts == ("login.", "xn--pple-43d.com"))
    }

    @Test func questionsNameTheOwnerFirst() {
        #expect(display("https://paypal.com.secure-login.example/").named == "secure-login.example (paypal.com.secure-login.example)")
        #expect(display("https://example.com/").named == "example.com")
        #expect(display("https://www.example.com/").named == "example.com (www.example.com)")
    }
}
