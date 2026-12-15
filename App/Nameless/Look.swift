import SwiftUI
import BrowserCore

/// Nameless's colours and the glass its panels are made of (D-035).
enum Look {
    static let ink = Color(red: 0x1E / 255, green: 0x1A / 255, blue: 0x28 / 255)
    static let deepInk = Color(red: 0x15 / 255, green: 0x12 / 255, blue: 0x1D / 255)
    static let text = Color(red: 0xF6 / 255, green: 0xF3 / 255, blue: 0xFB / 255)
    static let dim = Color(red: 0xCB / 255, green: 0xC4 / 255, blue: 0xDA / 255)
    static let fill = Color.white.opacity(0.13)
    static let yellow = Color(red: 1, green: 0xC6 / 255, blue: 0x3D / 255)
    static let onYellow = Color(red: 0x22 / 255, green: 0x1B / 255, blue: 0x10 / 255)
    static let coral = Color(red: 0xFF / 255, green: 0x8A / 255, blue: 0x6E / 255)
    /// Panels while the VPN is down.
    static let stopped = Color(red: 0x2C / 255, green: 0x11 / 255, blue: 0x14 / 255)

    /// How much of a panel is its own colour. A page shows through the rest, so this is also what
    /// keeps the address readable over any page: at least 6:1 over pure white. Do not lower it.
    static let cover = 0.84

    /// macOS puts the middle of the window's own buttons 26 points down. The sidebar's first row and the
    /// bar are centred on that line: `margin + firstRow / 2` and `margin + barHeight / 2`.
    static let margin: CGFloat = 6
    static let firstRow: CGFloat = 40
    static let sidebarWidth: CGFloat = 264
    /// Height of the strip that replaces the sidebar, and of the space the floating bar needs.
    static let stripHeight: CGFloat = 32
    static let barHeight: CGFloat = 40
    static let barRoom: CGFloat = barHeight + 2 * margin
}

/// Dark glass. The page shows through a little; never enough to change how text on it reads.
struct GlassPanel<S: InsettableShape>: ViewModifier {
    let shape: S
    let color: Color
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let isSolid = reduceTransparency || contrast == .increased
        content
            .background {
                ZStack {
                    if !isSolid { Color.clear.glassEffect(.regular, in: shape) }
                    shape.fill(color.opacity(isSolid ? 1 : Look.cover))
                }
                // Moves the window, as a title bar does.
                .contentShape(shape)
                .gesture(WindowDragGesture())
            }
            .clipShape(shape)
            .overlay {
                shape.strokeBorder(LinearGradient(colors: [.white.opacity(contrast == .increased ? 0.8 : 0.38), .white.opacity(contrast == .increased ? 0.8 : 0.08)],
                                                  startPoint: .top, endPoint: .bottom), lineWidth: 1)
                    .allowsHitTesting(false)
            }
            .shadow(color: .black.opacity(0.3), radius: 14, y: 6)
            .foregroundStyle(Look.text)
            .tint(Look.yellow)
            .environment(\.colorScheme, .dark)
    }
}

extension View {
    func glassPanel(_ shape: some InsettableShape, color: Color = Look.ink) -> some View { modifier(GlassPanel(shape: shape, color: color)) }
}

/// The three blanks of the icon. A hidden name looks like this, whatever its length.
struct Blanks: View {
    var width: CGFloat = 17
    var height: CGFloat = 4
    var gap: CGFloat = 5
    var color = Look.dim.opacity(0.75)

    var body: some View {
        HStack(spacing: gap) { ForEach(0..<3, id: \.self) { _ in Capsule().fill(color).frame(width: width, height: height) } }
            .accessibilityHidden(true)
    }
}

/// A site's letter on a colour. Nameless fetches no icons: that would tell a site about its bookmark.
struct SiteTile: View {
    let url: URL?
    var size: CGFloat = 18
    var isDimmed = false

    private static let colors: [Color] = [0x3E8C72, 0x4668B8, 0xB5603A, 0x7A56B0, 0x2F7F9E, 0x8E6A22, 0xA8464A, 0x5C7A34].map {
        Color(red: Double($0 >> 16 & 255) / 255, green: Double($0 >> 8 & 255) / 255, blue: Double($0 & 255) / 255)
    }

    var body: some View {
        let host = (OriginDisplay.make(for: url)?.host ?? "").replacing(/^www\./, with: "")
        // The same site has the same colour every time (FNV-1a).
        let hash = host.utf8.reduce(UInt64(0xcbf29ce484222325)) { ($0 ^ UInt64($1)) &* 0x100000001b3 }
        let color = Self.colors[Int((hash ^ hash >> 29) % UInt64(Self.colors.count))]
        Group {
            if let letter = host.first(where: { $0.isLetter || $0.isNumber }) {
                Text(String(letter).uppercased()).font(.system(size: size * 0.58, weight: .bold, design: .rounded))
            } else {
                Image(systemName: "globe").font(.system(size: size * 0.55, weight: .semibold))
            }
        }
        .foregroundStyle(.white)
        .frame(width: size, height: size)
        .background(isDimmed ? Color.white.opacity(0.2) : color, in: .rect(cornerRadius: size * 0.28))
        .accessibilityHidden(true)
    }
}

/// What stands in for the tile of a hidden name.
struct HiddenTile: View {
    var number: Int?
    var size: CGFloat = 18

    var body: some View {
        Group {
            if let number { Text(number, format: .number).font(.system(size: size * 0.6, weight: .bold, design: .rounded)) }
            else { Image(systemName: "star.fill").font(.system(size: size * 0.45)) }
        }
        .foregroundStyle(Look.dim)
        .frame(width: size, height: size)
        .background(Look.fill, in: .rect(cornerRadius: size * 0.28))
        .accessibilityHidden(true)
    }
}

/// A small icon on a panel, with a target that is easy to hit.
struct PanelButtonStyle: ButtonStyle {
    @State private var isHovered = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(isEnabled ? Look.text : Look.dim.opacity(0.45))
            .frame(width: 28, height: 28)
            .background(configuration.isPressed ? Color.white.opacity(0.22) : isHovered && isEnabled ? Look.fill : .clear, in: .rect(cornerRadius: 8))
            .contentShape(.rect)
            .onHover { isHovered = $0 }
    }
}

extension ButtonStyle where Self == PanelButtonStyle {
    static var panel: PanelButtonStyle { PanelButtonStyle() }
}
