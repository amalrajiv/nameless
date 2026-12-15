public import CoreGraphics

/// When the hidden sidebar slides out over the page (D-036). Positions count from the window's top left.
public struct SidebarPeek: Sendable {
    /// How far the sidebar reaches into the window when it is out.
    let reach: CGFloat
    /// The sidebar's button in the strip at the top.
    let button: CGRect

    public init(reach: CGFloat, button: CGRect) {
        self.reach = reach
        self.button = button
    }

    /// Whether it should be out with the pointer at `place`, or gone from the window.
    public func wants(at place: CGPoint?, isOut: Bool) -> Bool {
        guard let place else { return false }
        return place.x < 6 || button.contains(place) || isOut && place.x < reach
    }

    /// How long the pointer has to mean it: passing by does not open it, and slipping off does not close it.
    public static func patience(opening: Bool) -> Duration { .milliseconds(opening ? 120 : 350) }
}
