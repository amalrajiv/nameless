import Foundation
import Testing
@testable import BrowserCore

@Suite("Link clean-up (CS-07)")
struct LinkCleanerTests {
    func clean(_ s: String) -> String? { LinkCleaner.clean(URL(string: s)!)?.absoluteString }

    @Test func removesClickIDsAndCampaignTags() {
        #expect(clean("https://example.com/a?utm_source=news&utm_medium=email&id=7") == "https://example.com/a?id=7")
        #expect(clean("https://example.com/?fbclid=IwAR0abc") == "https://example.com/")
        #expect(clean("https://shop.example/p?gclid=X&GCLID=Y&color=red&msclkid=Z") == "https://shop.example/p?color=red")
    }

    @Test func keepsEverythingElseExactlyAsItWas() {
        #expect(clean("https://example.com/search?q=utm_source&page=2") == nil, "a tag's name as a value is not a tag")
        #expect(clean("https://example.com/a?b=1&c=%20x#frag") == nil)
        #expect(clean("https://example.com/") == nil)
        #expect(clean("https://example.com/a?id=1&fbclid=x#top") == "https://example.com/a?id=1#top")
    }

    @Test func keepsTheOrderAndEncodingOfWhatStays() {
        #expect(clean("https://example.com/?z=%2F&utm_campaign=x&a=%E2%9C%93") == "https://example.com/?z=%2F&a=%E2%9C%93")
    }

    @Test func onlyAddressesWithAHost() {
        #expect(clean("mailto:someone@example.com?utm_source=x") == nil)
    }
}
