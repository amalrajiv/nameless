import AppKit
import SwiftUI
import BrowserCore

/// Shown over a page as it takes the whole screen (D-043): which site it really is, and how to leave.
/// A separate window above the page's, so the page cannot draw over it or hide it.
@MainActor
enum FullScreenBanner {
    private static var panel: NSPanel?
    private static var hiding: Task<Void, Never>?

    static func show(for display: OriginDisplay?, on screen: NSScreen?) {
        guard let screen = screen ?? NSScreen.main else { return }
        hiding?.cancel()
        panel?.orderOut(nil)
        let size = CGSize(width: 560, height: 64)
        let panel = NSPanel(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.contentView = NSHostingView(rootView: Banner(display: display).frame(width: size.width, height: size.height))
        panel.setFrameOrigin(CGPoint(x: screen.frame.midX - size.width / 2, y: screen.frame.maxY - size.height - 40))
        panel.alphaValue = 1
        panel.orderFrontRegardless()
        self.panel = panel
        hiding = Task {
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            await NSAnimationContext.runAnimationGroup { $0.duration = 0.4; panel.animator().alphaValue = 0 }
            panel.orderOut(nil)
        }
    }

    static func hide() {
        hiding?.cancel()
        panel?.orderOut(nil)
    }

    private struct Banner: View {
        let display: OriginDisplay?

        var body: some View {
            HStack(spacing: 10) {
                if let display {
                    SecurityIcon(display: display).font(.system(size: 13, weight: .semibold))
                    OriginText(display: display).font(.system(size: 16, weight: .semibold))
                }
                Text("is full screen.").font(.system(size: 15))
                Spacer(minLength: 8)
                Text("Press Esc to exit").font(.system(size: 13, weight: .semibold)).foregroundStyle(Look.onYellow)
                    .padding(.horizontal, 10).frame(height: 26).background(Look.yellow, in: .capsule)
            }
            .padding(.horizontal, 20)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .glassPanel(.capsule)
            .accessibilityElement(children: .combine)
        }
    }
}
