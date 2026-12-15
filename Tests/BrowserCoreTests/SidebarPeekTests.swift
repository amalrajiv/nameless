import CoreGraphics
import Testing
@testable import BrowserCore

@Suite("The hidden sidebar")
struct SidebarPeekTests {
    private let peek = SidebarPeek(reach: 276, button: CGRect(x: 76, y: 0, width: 32, height: 32))

    @Test func comesOutAtTheEdgeAndAtItsButton() {
        #expect(peek.wants(at: CGPoint(x: 2, y: 400), isOut: false))
        #expect(peek.wants(at: CGPoint(x: 90, y: 16), isOut: false))
    }

    /// A window away from the screen's edge: the pointer has to stop inside it, so the strip is not a sliver.
    @Test func theEdgeIsWideEnoughToFind() {
        #expect(peek.wants(at: CGPoint(x: 10, y: 400), isOut: false))
        #expect(!peek.wants(at: CGPoint(x: SidebarPeek.edge, y: 400), isOut: false))
    }

    @Test func staysWhileThePointerIsOnIt() {
        #expect(peek.wants(at: CGPoint(x: 200, y: 400), isOut: true))
        #expect(!peek.wants(at: CGPoint(x: 300, y: 400), isOut: true))
    }

    @Test func readingThePageDoesNotBringItOut() {
        #expect(!peek.wants(at: CGPoint(x: 20, y: 400), isOut: false))
        #expect(!peek.wants(at: CGPoint(x: 90, y: 60), isOut: false))
    }

    @Test func goesWhenThePointerLeavesTheWindow() {
        #expect(!peek.wants(at: nil, isOut: true))
    }

    @Test func closingIsMorePatientThanOpening() {
        #expect(SidebarPeek.patience(opening: false) > SidebarPeek.patience(opening: true))
    }
}
