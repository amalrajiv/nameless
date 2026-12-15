import AppKit
import SwiftUI

/// Says where the pointer is in the window, from the top left, or `nil` once it has left. Clicks go through.
struct PointerWatch: NSViewRepresentable {
    let moved: (CGPoint?) -> Void

    func makeNSView(context: Context) -> WatchView { WatchView() }
    func updateNSView(_ view: WatchView, context: Context) { view.moved = moved }
    static func dismantleNSView(_ view: WatchView, coordinator: ()) { view.stop() }

    final class WatchView: NSView {
        var moved: (CGPoint?) -> Void = { _ in }
        private var monitor: Any?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        /// Makes macOS report every movement over the window, whatever is under the pointer.
        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            trackingAreas.forEach(removeTrackingArea)
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self))
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .mouseEntered, .mouseExited]) { [weak self] event in
                MainActor.assumeIsolated {
                    guard let self, let window = self.window else { return }
                    self.moved(Self.place(of: event, in: window))
                }
                return event
            }
        }

        /// Where the pointer is in this window, from its top left; `nil` when it is outside the window or
        /// over another window in front of it. Worked out from the screen, so it does not matter which window
        /// macOS sent the movement to.
        static func place(of event: NSEvent, in window: NSWindow) -> CGPoint? {
            let onScreen = event.window.map { $0.convertPoint(toScreen: event.locationInWindow) } ?? event.locationInWindow
            guard window.frame.contains(onScreen),
                  NSWindow.windowNumber(at: onScreen, belowWindowWithWindowNumber: 0) == window.windowNumber else { return nil }
            return CGPoint(x: onScreen.x - window.frame.minX, y: window.frame.maxY - onScreen.y)
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }
}

/// The page fills the window, and the close, minimise and zoom buttons sit on Nameless's own panels.
struct WindowSetup: NSViewRepresentable {
    /// A tall title bar puts the buttons in line with the sidebar's first row; the strip needs the low one.
    let isTall: Bool
    /// The window became the one the user is in, and when it closes.
    var becameFront: () -> Void = {}
    var closed: () -> Void = {}
    /// How tall the title bar is, from the window's top.
    var titleBar: (CGFloat) -> Void = { _ in }

    func makeNSView(context: Context) -> SetupView { SetupView() }
    func updateNSView(_ view: SetupView, context: Context) {
        view.isTall = isTall
        view.becameFront = becameFront
        view.closed = closed
        view.titleBar = titleBar
    }

    final class SetupView: NSView {
        var isTall = true { didSet { if isTall != oldValue { apply() } } }
        var becameFront: () -> Void = {}
        var closed: () -> Void = {}
        var titleBar: (CGFloat) -> Void = { _ in }
        private var observers: [NSObjectProtocol] = []

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            guard let window else { return }
            for name in [NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification] {
                observers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.apply() }
                })
            }
            observers.append(NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.becameFront() }
            })
            observers.append(NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.closed() }
            })
            if window.isKeyWindow { becameFront() }
            apply()
        }

        private func apply() {
            guard let window else { return }
            window.styleMask.insert(.fullSizeContentView)
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.titlebarSeparatorStyle = .none
            window.isMovableByWindowBackground = false
            // An empty toolbar is AppKit's way to a taller title bar. In full screen it would be a bare strip.
            let wantsToolbar = isTall && !window.styleMask.contains(.fullScreen)
            if wantsToolbar, window.toolbar == nil {
                let toolbar = NSToolbar()
                toolbar.allowsUserCustomization = false
                window.toolbar = toolbar
                window.toolbarStyle = .unified
            } else if !wantsToolbar {
                window.toolbar = nil
            }
            let height = window.frame.height - window.contentLayoutRect.maxY
            DispatchQueue.main.async { [titleBar] in titleBar(height) }
        }
    }
}
