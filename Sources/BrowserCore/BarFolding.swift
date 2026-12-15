import AppKit
import WebKit

/// When the floating address bar gets out of the way of the page (D-035).
///
/// Only the user's own scrolling moves it. Wherever it goes, the address stays on screen (UI-01): the
/// shell shows it in the sidebar, or in the strip at the top, whenever the bar is folded.
struct BarFolding: Equatable {
    /// How far the page is scrolled, as the page's process says. Wrong answers from a hostile page
    /// can only fold or unfold the bar while the user scrolls.
    struct Position: Equatable {
        var page = 0.0
        /// A scrolling area that fills most of the window, as in mail and chat sites.
        var inner = 0.0
    }

    private(set) var isFolded = false
    /// How far the user has scrolled in the direction they are going. Down the page is positive.
    private var travel = 0.0
    /// Less than this in one direction is a wobble, not a decision.
    private static let decided = 40.0

    /// Scrolling up by this much brings the bar back, whatever the page says. A busy page can take most
    /// of a second to answer (GitHub, 15 Dec 2026).
    mutating func comesBack() -> Bool {
        guard isFolded, travel <= -Self.decided else { return false }
        set(folded: false)
        return true
    }

    /// Whether the answer to "how far is the page scrolled?" could change anything now.
    mutating func shouldLook(afterScrolling delta: Double) -> Bool {
        guard delta != 0 else { return false }
        travel = travel * delta > 0 ? travel + delta : delta
        return isFolded ? delta < 0 : travel >= Self.decided
    }

    /// Returns whether the bar moved.
    mutating func look(at position: Position, barHeight: Double) -> Bool {
        let before = isFolded
        if isFolded {
            if travel < 0, position.page <= 0, position.inner <= 0 { isFolded = false }
        } else if travel >= Self.decided, position.page >= barHeight || position.inner >= barHeight {
            // Not sooner: there must be enough above to keep the text where it is.
            isFolded = true
        }
        if before != isFolded { travel = 0 }
        return before != isFolded
    }

    mutating func set(folded: Bool) { isFolded = folded; travel = 0 }
}

/// A web view that tells Nameless when the user scrolls it. The page cannot cause that.
final class PageWebView: WKWebView {
    /// Distance down the page, or `nil` when only the page knows: keys, or dragging the scroll bar.
    var onUserScroll: ((_ distance: Double?, _ event: NSEvent) -> Void)?
    private var colorObservation: NSKeyValueObservation?

    /// Behind the bar and the sidebar WebKit paints plain grey. The page's own colour belongs there.
    override func updateLayer() {
        super.updateLayer()
        layer?.backgroundColor = underPageBackgroundColor.cgColor
        if colorObservation == nil {
            colorObservation = observe(\.underPageBackgroundColor) { view, _ in MainActor.assumeIsolated { view.needsDisplay = true } }
        }
    }

    override func scrollWheel(with event: NSEvent) {
        super.scrollWheel(with: event)
        let distance = -event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 1 : 10)
        if distance != 0 { onUserScroll?(distance, event) }
    }

    /// Space, Page Up, Page Down, Home, End, down and up.
    private static let scrollingKeys: Set<UInt16> = [49, 116, 121, 115, 119, 125, 126]

    override func keyDown(with event: NSEvent) {
        super.keyDown(with: event)
        if Self.scrollingKeys.contains(event.keyCode) { onUserScroll?(nil, event) }
    }

    private var isOnScrollBar = false

    override func mouseDown(with event: NSEvent) {
        isOnScrollBar = convert(event.locationInWindow, from: nil).x > bounds.maxX - 18
        super.mouseDown(with: event)
    }

    /// Only the end of a drag on the scroll bar. A click in the page can make a site swap its content and
    /// scroll by itself (GitHub, 15 Dec 2026), which is not the user scrolling.
    override func mouseUp(with event: NSEvent) {
        super.mouseUp(with: event)
        if isOnScrollBar { onUserScroll?(nil, event) }
        isOnScrollBar = false
    }

    // MARK: Menus, middle clicks and links under the pointer (D-045)

    /// Before WebKit builds its menu: find out what is under the pointer.
    var onRightClick: ((NSEvent) -> Void)?
    /// Changes WebKit's menu before it shows.
    var editMenu: ((NSMenu) -> Void)?
    /// The pointer moved over the page, or left it (`nil`).
    var onPointer: ((NSEvent?) -> Void)?
    /// When the middle button was last pressed: the link that follows opens in a background tab.
    private(set) var middleClickedAt: Date?

    override func rightMouseDown(with event: NSEvent) {
        onRightClick?(event)
        super.rightMouseDown(with: event)
    }

    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        editMenu?(menu)
        super.willOpenMenu(menu, with: event)
    }

    override func otherMouseDown(with event: NSEvent) {
        if event.buttonNumber == 2 { middleClickedAt = .now }
        super.otherMouseDown(with: event)
    }

    /// True once, shortly after a middle click.
    func takeMiddleClick() -> Bool {
        defer { middleClickedAt = nil }
        return middleClickedAt.map { Date.now.timeIntervalSince($0) < 1 } ?? false
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        onPointer?(event)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        onPointer?(nil)
    }
}
