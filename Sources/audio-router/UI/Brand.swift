import SwiftUI
import AppKit

/// The visual identity for Audio Router: a single accent, a signature gradient,
/// shared shape tokens, the routing brand mark, and the full app-icon artwork.
///
/// Everything else in the UI pulls from here so the whole app reads as one
/// designed object rather than a pile of default controls.
enum Brand {
    // MARK: Color

    /// The single brand accent — an electric indigo-violet that holds up in both
    /// light and dark menus. Used for tints, the active route, and emphasis.
    static let accent = Color(red: 0.435, green: 0.353, blue: 0.945)   // #6F5AF1

    /// A second, cooler signal color used sparingly (live audio, "playing now").
    static let signal = Color(red: 0.231, green: 0.831, blue: 0.706)   // #3BD4B4

    /// The signature gradient: indigo → violet → teal. Ends on the same `signal`
    /// teal the meters and "playing" accents use, so the whole app is locked to one
    /// palette (and steers clear of the ubiquitous indigo→pink app-icon look).
    static let gradient = LinearGradient(
        stops: [
            .init(color: Color(red: 0.353, green: 0.341, blue: 0.953), location: 0.0),  // #5A57F3 indigo
            .init(color: Color(red: 0.541, green: 0.310, blue: 0.949), location: 0.58), // #8A4FF2 violet
            .init(color: signal, location: 1.0),                                        // #3BD4B4 teal
        ],
        startPoint: .topLeading, endPoint: .bottomTrailing
    )

    /// A soft tinted fill for chips/wells that should feel related to the accent
    /// without shouting.
    static func wash(_ color: Color = accent, _ opacity: Double = 0.12) -> Color {
        color.opacity(opacity)
    }

    // MARK: Shape tokens

    static let radiusCard: CGFloat = 13
    static let radiusControl: CGFloat = 9
    static let radiusChip: CGFloat = 7
}

// MARK: - Card surface

/// The standard raised surface for every list card (routes, hotkeys, permissions):
/// gentle fill, hairline border, soft shadow, plus a faint top sheen that gives
/// real depth in dark mode (where a flat fill reads as merely inverted).
private struct BrandCard: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    var padding: CGFloat
    var radius: CGFloat
    var hovering: Bool

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .padding(padding)
            .background(.background.secondary, in: shape)
            .overlay(   // top-edge highlight for crafted depth, mainly in dark mode
                shape.fill(LinearGradient(colors: [.white.opacity(scheme == .dark ? 0.07 : 0.0), .clear],
                                          startPoint: .top, endPoint: .center))
                    .allowsHitTesting(false)
            )
            .overlay(
                shape.strokeBorder(hovering ? AnyShapeStyle(Brand.accent.opacity(0.45))
                                            : AnyShapeStyle(Color(nsColor: .separatorColor).opacity(0.6)),
                                   lineWidth: 1)
            )
            .shadow(color: .black.opacity(hovering ? 0.12 : (scheme == .dark ? 0.20 : 0.05)),
                    radius: hovering ? 8 : 4, y: 2)
            .animation(.easeOut(duration: 0.15), value: hovering)
    }
}

extension View {
    func brandCard(padding: CGFloat = 16, radius: CGFloat = Brand.radiusCard, hovering: Bool = false) -> some View {
        modifier(BrandCard(padding: padding, radius: radius, hovering: hovering))
    }
}

// MARK: - The routing mark

/// Audio Router's brand glyph: one input node fanning through smooth curves to a
/// set of output nodes, with the chosen output filled. It scales cleanly from a
/// 16-pt menu-bar template up to a 1024-pt icon, drawn purely from vectors.
struct RouterMark: View {
    /// Color of the lines, input node, and inactive (hollow) outputs.
    var tint: Color = .white
    /// Color of the chosen output node and its path. Defaults to `tint`.
    var accent: Color? = nil
    /// Which output (0 = top) is the active route.
    var activeIndex: Int = 0
    /// Stroke weight as a fraction of the mark's size.
    var weight: CGFloat = 0.075

    private let inputC = CGPoint(x: 23, y: 50)
    private let inputR: CGFloat = 8.5
    private var outputs: [CGPoint] { [CGPoint(x: 77, y: 24), CGPoint(x: 77, y: 50), CGPoint(x: 77, y: 76)] }
    private let outputR: CGFloat = 6.5

    var body: some View {
        let hot = accent ?? tint
        GeometryReader { geo in
            let s = min(geo.size.width, geo.size.height)
            let lw = s * weight
            let pt = { (p: CGPoint) in CGPoint(x: p.x / 100 * s, y: p.y / 100 * s) }
            let r = { (v: CGFloat) in v / 100 * s }

            let detailed = s > 56   // beads only on the large icon, not the menu glyph
            ZStack {
                // Fan of connector curves; the active path is drawn a touch heavier.
                ForEach(Array(outputs.enumerated()), id: \.offset) { idx, out in
                    let active = idx == activeIndex
                    connector(from: pt(inputC), to: pt(out))
                        .stroke(active ? hot : tint.opacity(0.9),
                                style: StrokeStyle(lineWidth: active ? lw * 1.12 : lw, lineCap: .round))
                }

                // Signal "beads" travelling down the active path (large sizes only).
                if detailed {
                    ForEach([0.36, 0.56, 0.76], id: \.self) { t in
                        Circle().fill(tint)
                            .frame(width: r(2.6) * 2, height: r(2.6) * 2)
                            .position(bezierPoint(from: pt(inputC), to: pt(outputs[activeIndex]), t: t))
                    }
                }

                // Output nodes: hollow rings, except the chosen one (filled).
                ForEach(Array(outputs.enumerated()), id: \.offset) { idx, out in
                    let c = pt(out)
                    if idx == activeIndex {
                        Circle().fill(hot)
                            .frame(width: r(outputR) * 2.3, height: r(outputR) * 2.3)
                            .position(c)
                    } else {
                        Circle().stroke(tint.opacity(0.9), lineWidth: lw * 0.9)
                            .frame(width: r(outputR) * 2, height: r(outputR) * 2)
                            .position(c)
                    }
                }

                // Input node.
                Circle().fill(tint)
                    .frame(width: r(inputR) * 2, height: r(inputR) * 2)
                    .position(pt(inputC))
            }
        }
        .aspectRatio(1, contentMode: .fit)
    }

    /// A smooth horizontal-tangent S-curve from the input node to an output.
    private func connector(from a: CGPoint, to b: CGPoint) -> Path {
        var p = Path()
        p.move(to: a)
        let midX = (a.x + b.x) / 2
        p.addCurve(to: b, control1: CGPoint(x: midX, y: a.y), control2: CGPoint(x: midX, y: b.y))
        return p
    }

    /// Point at parameter `t` along the same cubic curve `connector` draws — used
    /// to place the signal beads exactly on the active path.
    private func bezierPoint(from a: CGPoint, to b: CGPoint, t: Double) -> CGPoint {
        let midX = (a.x + b.x) / 2
        let c1 = CGPoint(x: midX, y: a.y), c2 = CGPoint(x: midX, y: b.y)
        let u = 1 - t
        let w0 = u * u * u, w1 = 3 * u * u * t, w2 = 3 * u * t * t, w3 = t * t * t
        return CGPoint(x: w0 * a.x + w1 * c1.x + w2 * c2.x + w3 * b.x,
                       y: w0 * a.y + w1 * c1.y + w2 * c2.y + w3 * b.y)
    }
}

// MARK: - App icon artwork

/// The full macOS app icon: the signature gradient on a continuous-rounded
/// squircle (with the transparent margin macOS expects), the white routing mark
/// centered on top, plus a soft top gloss and depth shadow.
struct AppIconView: View {
    var body: some View {
        GeometryReader { geo in
            let s = min(geo.size.width, geo.size.height)
            let inset = s * 0.095
            let inner = s - inset * 2
            let radius = inner * 0.2237                       // macOS "squircle" ratio
            let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)

            ZStack {
                shape
                    .fill(Brand.gradient)
                    .overlay(
                        shape.fill(
                            LinearGradient(colors: [.white.opacity(0.22), .white.opacity(0.0)],
                                           startPoint: .top, endPoint: .center)
                        )
                    )
                    .overlay(
                        // faint diagonal sheen
                        shape.fill(
                            LinearGradient(colors: [.white.opacity(0.10), .clear, .black.opacity(0.08)],
                                           startPoint: .topLeading, endPoint: .bottomTrailing)
                        )
                    )
                    .overlay(
                        shape.strokeBorder(.white.opacity(0.16), lineWidth: max(1, s * 0.004))
                    )
                    .frame(width: inner, height: inner)
                    .shadow(color: .black.opacity(0.25), radius: s * 0.02, y: s * 0.012)

                RouterMark(tint: .white, accent: Color(red: 0.56, green: 0.98, blue: 0.90), activeIndex: 0)
                    .frame(width: inner * 0.54, height: inner * 0.54)
                    .shadow(color: .black.opacity(0.20), radius: s * 0.010, y: s * 0.005)
            }
            .frame(width: s, height: s)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// A small rounded-gradient badge wrapping the mark — used as an inline "logo"
/// in headers, the menu bar dropdown, and the About screen.
struct BrandBadge: View {
    var size: CGFloat = 28
    var body: some View {
        let radius = size * 0.28
        RoundedRectangle(cornerRadius: radius, style: .continuous)
            .fill(Brand.gradient)
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(LinearGradient(colors: [.white.opacity(0.22), .clear],
                                         startPoint: .top, endPoint: .center))
            )
            .overlay(RouterMark(tint: .white, accent: Color(red: 0.56, green: 0.98, blue: 0.90))
                .padding(size * 0.24))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous)
                .strokeBorder(.white.opacity(0.15), lineWidth: 0.5))
            .frame(width: size, height: size)
            .shadow(color: Brand.accent.opacity(0.30), radius: size * 0.12, y: size * 0.05)
    }
}
