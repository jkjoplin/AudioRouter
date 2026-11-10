import SwiftUI
import AppKit

// The shared component kit for the 1.2 redesign. Every screen builds from these
// pieces so the menu, the mixer, the assistant, and the suggestion panel read as
// one product: glass surfaces, capsule controls, one violet for things you touch,
// teal only for live signal, green only for calls.

extension Brand {
    /// The bright end of a control fill. Paired with `accent` in `controlFill`.
    static let accentBright = Color(red: 0.62, green: 0.53, blue: 1.0)      // #9E87FF
    /// Calls are the one state that gets its own hue — the universal "on a call" green.
    static let call = Color(red: 0.19, green: 0.78, blue: 0.47)             // #30C778
    /// Deep ink for hero surfaces. Reads as premium in both appearances.
    static let ink = Color(red: 0.075, green: 0.067, blue: 0.16)            // #131129

    /// Fill for value controls: sliders, on-state tiles, selected pills.
    static let controlFill = LinearGradient(colors: [accent, accentBright],
                                            startPoint: .leading, endPoint: .trailing)

    static let radiusHero: CGFloat = 20

    // A fixed role palette, so device jobs and audio kinds keep their hue regardless of the
    // user's system accent color.
    static let speech = Color(red: 0.27, green: 0.55, blue: 1.0)            // #458CFF
    static let display = Color(red: 0.47, green: 0.45, blue: 0.98)          // #7873FA
    static let interface = Color(red: 0.98, green: 0.36, blue: 0.55)        // #FA5C8C
    static let builtIn = Color(red: 0.25, green: 0.66, blue: 0.95)          // #40A8F2
    static let warn = Color(red: 1.0, green: 0.62, blue: 0.04)              // #FF9F0A
    static let neutral = Color(red: 0.56, green: 0.56, blue: 0.6)           // #8E8E99
}

// MARK: - Tags

/// The one badge style. Replaces the dozen hand-rolled capsules the panes used to carry.
struct Tag: View {
    let text: String
    var symbol: String? = nil
    var tint: Color = .secondary
    var filled = false

    var body: some View {
        HStack(spacing: 3) {
            if let symbol { Image(systemName: symbol).font(.system(size: 9, weight: .bold)) }
            Text(text).lineLimit(1)
        }
        .font(.system(size: 10.5, weight: .semibold))
        .foregroundStyle(filled ? Color.white : tint)
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)
        .background(filled ? AnyShapeStyle(tint) : AnyShapeStyle(tint.opacity(0.15)), in: Capsule())
    }
}

// MARK: - Icon tiles

/// A rounded tile carrying an SF Symbol. `filled` is the gradient "app icon" look used for
/// on-states and hero spots; the soft variant is for lists.
struct IconTile: View {
    let symbol: String
    var tint: Color = Brand.accent
    var size: CGFloat = 30
    var filled = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.3, style: .continuous)
        Image(systemName: symbol)
            .font(.system(size: size * 0.46, weight: .semibold))
            .foregroundStyle(filled ? Color.white : tint)
            .frame(width: size, height: size)
            .background {
                if filled {
                    shape.fill(LinearGradient(colors: [tint, tint.opacity(0.72)],
                                              startPoint: .top, endPoint: .bottom))
                        .overlay(shape.strokeBorder(.white.opacity(0.18), lineWidth: 0.5))
                } else {
                    shape.fill(tint.opacity(0.14))
                }
            }
    }
}

// MARK: - Section label

/// Small uppercase label that heads a group, with an optional trailing accessory.
struct SectionLabel<Trailing: View>: View {
    let title: String
    @ViewBuilder var trailing: Trailing

    init(_ title: String, @ViewBuilder trailing: () -> Trailing = { EmptyView() }) {
        self.title = title
        self.trailing = trailing()
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title.uppercased())
                .font(.system(size: 10.5, weight: .bold))
                .tracking(0.7)
                .foregroundStyle(.secondary)
            Spacer(minLength: 6)
            trailing
        }
    }
}

// MARK: - Pane header

/// The header every main-window pane shares: a large rounded title, a live subtitle,
/// and trailing actions. Sits on the window background with no divider.
struct PaneHeader<Accessory: View>: View {
    let title: String
    let subtitle: String
    @ViewBuilder var accessory: Accessory

    init(title: String, subtitle: String, @ViewBuilder accessory: () -> Accessory = { EmptyView() }) {
        self.title = title
        self.subtitle = subtitle
        self.accessory = accessory()
    }

    var body: some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 26, weight: .bold, design: .rounded))
                Text(subtitle)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            accessory
        }
        .padding(.horizontal, 24)
        .padding(.top, 22)
        .padding(.bottom, 14)
    }
}

// MARK: - Capsule slider

/// A Control Center–style capsule slider: a thick track, a gradient fill, the glyph and the
/// value drawn inside in two tones so they stay legible over both the fill and the track.
///
/// - The leading glyph is a mute button when `onToggleMute` is set.
/// - With a range above 1 (boost), a tick marks 100%, the fill past it turns orange, and a
///   drag snaps to 100% as it crosses.
/// - Absolute positioning: a click jumps to that value; a drag follows the pointer.
/// - `onEditingChanged(false)` fires once on release (the commit), like `Slider`.
struct CapsuleSlider: View {
    @Binding var value: Float
    var range: ClosedRange<Float> = 0...1
    var height: CGFloat = 26
    var muted = false
    var dimmed = false
    var symbol: String? = nil
    var onToggleMute: (() -> Void)? = nil
    var muteHelp: String? = nil
    var accessibilityLabel: String
    var onEditingChanged: (Bool) -> Void = { _ in }

    @State private var dragging = false
    @State private var hovering = false

    private var span: Float { max(0.0001, range.upperBound - range.lowerBound) }
    private var fraction: CGFloat { CGFloat(min(1, max(0, (value - range.lowerBound) / span))) }
    private var unityFraction: CGFloat? {
        range.upperBound > 1.0001 ? CGFloat((1 - range.lowerBound) / span) : nil
    }
    private var percentText: String { muted ? "Muted" : "\(Int((value * 100).rounded()))%" }

    private var glyph: String {
        if let symbol { return symbol }
        if muted || value <= 0.001 { return "speaker.slash.fill" }
        if value < 0.34 { return "speaker.wave.1.fill" }
        if value < 0.67 { return "speaker.wave.2.fill" }
        return "speaker.wave.3.fill"
    }

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let fillWidth = max(height, width * fraction)
            ZStack(alignment: .leading) {
                track(width: width, fillWidth: fillWidth)
                    .contentShape(Capsule())
                    .gesture(drag(width: width))
                labels(fillWidth: fillWidth)
            }
            .clipShape(Capsule())
            .scaleEffect(dragging ? 1.015 : 1, anchor: .center)
            .animation(.spring(response: 0.25, dampingFraction: 0.8), value: dragging)
        }
        .frame(height: height)
        .onHover { hovering = $0 }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(percentText)
        .modifier(MuteAccessibilityAction(muted: muted, action: onToggleMute))
        .accessibilityAdjustableAction { direction in
            let step: Float = 0.05
            switch direction {
            case .increment: value = min(range.upperBound, value + step)
            case .decrement: value = max(range.lowerBound, value - step)
            @unknown default: break
            }
            onEditingChanged(false)
        }
    }

    private func track(width: CGFloat, fillWidth: CGFloat) -> some View {
        ZStack(alignment: .leading) {
            Capsule().fill(Color.primary.opacity(hovering || dragging ? 0.12 : 0.085))
            Capsule()
                .fill(fillStyle(width: width, fillWidth: fillWidth))
                .frame(width: fillWidth)
                .opacity(dimmed ? 0.55 : 1)
            if let unity = unityFraction {
                Capsule()
                    .fill(Color.primary.opacity(0.28))
                    .frame(width: 2, height: height * 0.42)
                    .offset(x: width * unity - 1)
            }
        }
    }

    /// Violet up to 100%; past it (boost) the same capsule turns orange, so the end stays round.
    private func fillStyle(width: CGFloat, fillWidth: CGFloat) -> AnyShapeStyle {
        if muted { return AnyShapeStyle(Color.gray.opacity(0.45)) }
        guard let unity = unityFraction, fraction > unity, fillWidth > 0 else { return AnyShapeStyle(Brand.controlFill) }
        let split = min(1, max(0, width * unity / fillWidth))
        return AnyShapeStyle(LinearGradient(stops: [
            .init(color: Brand.accent, location: 0),
            .init(color: Brand.accentBright, location: max(0, split - 0.001)),
            .init(color: .orange.opacity(0.9), location: split),
            .init(color: .orange, location: 1),
        ], startPoint: .leading, endPoint: .trailing))
    }

    /// Glyph and value, each drawn twice: primary over the track, white over the fill,
    /// masked to the fill's edge so the color flips exactly where the fill ends.
    private func labels(fillWidth: CGFloat) -> some View {
        let content = { (style: Color) in
            HStack(spacing: 0) {
                Image(systemName: glyph)
                    .font(.system(size: height * 0.42, weight: .semibold))
                    .frame(width: height * 0.9, alignment: .center)
                    .foregroundStyle(style)
                Spacer(minLength: 4)
                Text(percentText)
                    .font(.system(size: height * 0.42, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(style.opacity(0.92))
                    .contentTransition(.numericText(value: Double(value)))
            }
            .padding(.leading, height * 0.12)
            .padding(.trailing, height * 0.42)
        }
        return ZStack {
            content(.primary.opacity(0.75))
            content(.white)
                .mask(alignment: .leading) { Rectangle().frame(width: fillWidth) }
        }
        .allowsHitTesting(false)
        .overlay(alignment: .leading) {
            if let onToggleMute {
                Button(action: onToggleMute) {
                    Color.clear.frame(width: height * 1.02, height: height).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(muteHelp ?? (muted ? "Unmute" : "Mute"))
                .accessibilityLabel(muted ? "Unmute" : "Mute")
            }
        }
    }

    private func drag(width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { g in
                if !dragging { dragging = true; onEditingChanged(true) }
                var next = range.lowerBound + Float(min(1, max(0, g.location.x / max(1, width)))) * span
                if unityFraction != nil, abs(next - 1) < 0.035 { next = 1 }   // detent at 100%
                value = next
            }
            .onEnded { _ in
                dragging = false
                onEditingChanged(false)
            }
    }
}

/// Exposes the slider's in-glyph mute button to VoiceOver, which only sees the slider as one
/// adjustable element.
private struct MuteAccessibilityAction: ViewModifier {
    let muted: Bool
    let action: (() -> Void)?

    func body(content: Content) -> some View {
        if let action {
            content.accessibilityAction(named: muted ? "Unmute" : "Mute", action)
        } else {
            content
        }
    }
}

// MARK: - Vertical fader

/// A bipolar vertical fader (EQ bands): the fill grows from the center line toward the
/// value. Drawn in SwiftUI because a rotated `Slider` keeps AppKit's unrotated hit area.
struct VerticalFader: View {
    @Binding var value: Float
    var range: ClosedRange<Float>
    var onEditingChanged: (Bool) -> Void = { _ in }
    @Environment(\.isEnabled) private var isEnabled
    @State private var dragging = false

    var body: some View {
        GeometryReader { geo in
            let h = geo.size.height, w = geo.size.width
            let span = range.upperBound - range.lowerBound
            let zeroY = h * CGFloat(range.upperBound / span)
            let y = h * CGFloat((range.upperBound - value) / span)
            ZStack(alignment: .top) {
                Capsule().fill(Color.primary.opacity(0.09)).frame(width: 6)
                Rectangle().fill(Color.primary.opacity(0.25)).frame(width: 14, height: 1.5).offset(y: zeroY - 0.75)
                Capsule()
                    .fill(Brand.controlFill)
                    .frame(width: 6, height: max(2, abs(y - zeroY)))
                    .offset(y: min(y, zeroY))
                Circle()
                    .fill(Color.white)
                    .overlay(Circle().strokeBorder(Brand.accent.opacity(0.6), lineWidth: 1))
                    .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
                    .frame(width: dragging ? 18 : 16, height: dragging ? 18 : 16)
                    .offset(y: y - (dragging ? 9 : 8))
            }
            .frame(width: w, height: h)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { g in
                    if !dragging { dragging = true; onEditingChanged(true) }
                    let t = Float(min(1, max(0, g.location.y / max(1, h))))
                    value = range.upperBound - t * span
                }
                .onEnded { _ in dragging = false; onEditingChanged(false) })
        }
        .opacity(isEnabled ? 1 : 0.5)
        .animation(.spring(response: 0.2, dampingFraction: 0.8), value: dragging)
        .accessibilityElement(children: .ignore)
        .accessibilityValue("\(Int(value.rounded())) decibels")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: value = min(range.upperBound, value + 0.5)
            case .decrement: value = max(range.lowerBound, value - 0.5)
            @unknown default: break
            }
            onEditingChanged(false)
        }
    }
}

// MARK: - Pill tabs

struct PillTab<Value: Hashable>: Identifiable {
    let value: Value
    let title: String
    let symbol: String
    var id: Value { value }
}

/// A segmented control drawn as a capsule with a sliding selection pill.
struct PillTabs<Value: Hashable>: View {
    @Binding var selection: Value
    let tabs: [PillTab<Value>]
    @Namespace private var namespace

    var body: some View {
        HStack(spacing: 2) {
            ForEach(tabs) { tab in
                let selected = tab.value == selection
                Button {
                    withAnimation(.snappy(duration: 0.28)) { selection = tab.value }
                } label: {
                    Label(tab.title, systemImage: tab.symbol)
                        .font(.system(size: 12, weight: .semibold))
                        .labelStyle(.titleAndIcon)
                        .foregroundStyle(selected ? Color.primary : Color.secondary)
                        .padding(.horizontal, 13)
                        .padding(.vertical, 6)
                        .background {
                            if selected {
                                Capsule()
                                    .fill(Color(nsColor: .controlBackgroundColor))
                                    .shadow(color: .black.opacity(0.16), radius: 3, y: 1)
                                    .matchedGeometryEffect(id: "pill", in: namespace)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(3)
        .background(Color.primary.opacity(0.07), in: Capsule())
    }
}

// MARK: - Quick tiles (menu bar)

/// The visual body of a Control Center–style tile: an icon disc that fills with the tint
/// when on, a title, and a one-line status. Wrapped by `QuickTile` (button) and by a
/// `Menu` label for the device/preset tiles.
struct QuickTileLabel: View {
    let title: String
    let subtitle: String
    let symbol: String
    var isOn = false
    var tint: Color = Brand.accent
    var showsChevron = false
    var hovering = false

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(isOn ? Color.white : Color.primary.opacity(0.8))
                .frame(width: 30, height: 30)
                .background(Circle().fill(isOn ? AnyShapeStyle(tint.gradient) : AnyShapeStyle(Color.primary.opacity(0.1))))
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 3) {
                    Text(title).font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
                    if showsChevron {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 7.5, weight: .bold))
                            .foregroundStyle(.secondary)
                    }
                }
                Text(subtitle)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
        .background {
            let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
            shape.fill(isOn ? AnyShapeStyle(tint.opacity(0.13)) : AnyShapeStyle(Color.primary.opacity(hovering ? 0.085 : 0.055)))
                .overlay(shape.strokeBorder(isOn ? tint.opacity(0.35) : Color.primary.opacity(0.06), lineWidth: 1))
        }
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .animation(.easeOut(duration: 0.15), value: isOn)
        .animation(.easeOut(duration: 0.12), value: hovering)
    }
}

/// A toggle tile. The whole tile is the hit target.
struct QuickTile: View {
    let title: String
    let subtitle: String
    let symbol: String
    var isOn: Bool
    var tint: Color = Brand.accent
    var help: String? = nil
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            QuickTileLabel(title: title, subtitle: subtitle, symbol: symbol,
                           isOn: isOn, tint: tint, hovering: hovering)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help ?? title)
        .accessibilityLabel(title)
        .accessibilityValue(isOn ? "On, \(subtitle)" : "Off, \(subtitle)")
    }
}

// MARK: - Toasts

/// A floating capsule message for transient outcomes (errors, undo, saved files).
struct Toast<Actions: View>: View {
    let symbol: String
    let text: String
    var tint: Color = Brand.accent
    var onDismiss: (() -> Void)? = nil
    @ViewBuilder var actions: Actions

    init(symbol: String, text: String, tint: Color = Brand.accent, onDismiss: (() -> Void)? = nil,
         @ViewBuilder actions: () -> Actions = { EmptyView() }) {
        self.symbol = symbol
        self.text = text
        self.tint = tint
        self.onDismiss = onDismiss
        self.actions = actions()
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(tint)
            Text(text)
                .font(.callout)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            actions
                .buttonStyle(.borderless)
                .fontWeight(.semibold)
            if let onDismiss {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 20)
                        .background(Color.primary.opacity(0.07), in: Circle())
                }
                .buttonStyle(.plain)
                .help("Dismiss")
                .accessibilityLabel("Dismiss")
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .padding(.vertical, 8)
        .background {
            let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
            shape.fill(.regularMaterial)
                .overlay(shape.fill(tint.opacity(0.08)))
                .overlay(shape.strokeBorder(tint.opacity(0.28), lineWidth: 1))
                .shadow(color: .black.opacity(0.14), radius: 12, y: 4)
        }
    }
}

// MARK: - Live level

/// Polls a route engine's RMS level for a child view. `currentLevel` is a raw pointer read,
/// not observation-tracked, so this ticks: fast while audio flows, slowly while silent, and
/// corrects its own cadence each tick, so an idle menu-bar app is not animating at 30 fps.
struct LiveLevel<Content: View>: View {
    let engines: [RouteEngine]
    @ViewBuilder var content: (Float) -> Content
    @State private var idle = true

    init(engine: RouteEngine, @ViewBuilder content: @escaping (Float) -> Content) {
        self.engines = [engine]
        self.content = content
    }

    init(engines: [RouteEngine], @ViewBuilder content: @escaping (Float) -> Content) {
        self.engines = engines
        self.content = content
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: idle ? 0.5 : 1.0 / 30.0, paused: false)) { _ in
            sample(engines.map(\.currentLevel).max() ?? 0)
        }
    }

    private func sample(_ raw: Float) -> Content {
        let audible = raw > 0.0015
        if audible == idle { DispatchQueue.main.async { idle = !audible } }
        return content(raw)
    }
}

/// An app icon with a teal halo that breathes with the route's live level. Teal stays
/// reserved for signal, so the halo never reads as a control.
struct AppIconHalo: View {
    let bundleID: String?
    let name: String
    let engine: RouteEngine?
    var size: CGFloat = 28
    var dimmed = false

    var body: some View {
        AppIcon(bundleID: bundleID, name: name, size: size)
            .opacity(dimmed ? 0.5 : 1)
            .saturation(dimmed ? 0.2 : 1)
            .background {
                if let engine {
                    LiveLevel(engine: engine) { raw in
                        let level = min(1, CGFloat(raw) * 3)
                        Circle()
                            .fill(RadialGradient(colors: [Brand.signal.opacity(0.55 * Double(level)), .clear],
                                                 center: .center, startRadius: size * 0.2, endRadius: size * 0.85))
                            .frame(width: size * 1.7, height: size * 1.7)
                            .overlay(
                                Circle()
                                    .strokeBorder(Brand.signal.opacity(level > 0.02 ? 0.35 + 0.5 * Double(level) : 0),
                                                  lineWidth: 1.5)
                                    .frame(width: size * 1.18 + size * 0.14 * level,
                                           height: size * 1.18 + size * 0.14 * level)
                            )
                    }
                    .allowsHitTesting(false)
                }
            }
            .accessibilityHidden(true)
    }
}

// MARK: - Confidence bar

/// Score against the assistant's two thresholds: where "ask" begins and where "automatic"
/// begins. Shows a model score as evidence on a scale, not as a bare percentage.
struct ConfidenceBar: View {
    let score: Double
    let suggest: Double
    let automatic: Double
    var tint: Color = Brand.accent

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            GeometryReader { geo in
                let w = geo.size.width
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.08))
                    Capsule()
                        .fill(LinearGradient(colors: [tint.opacity(0.65), tint], startPoint: .leading, endPoint: .trailing))
                        .frame(width: max(6, w * min(1, max(0, score))))
                    tick(at: suggest, width: w)
                    tick(at: automatic, width: w)
                }
            }
            .frame(height: 6)
            GeometryReader { geo in
                let w = geo.size.width
                ZStack(alignment: .topLeading) {
                    caption("Ask", at: suggest, width: w)
                    caption("Auto", at: automatic, width: w)
                }
            }
            .frame(height: 11)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Model score \(Int(score * 100)) of 100. Ask at \(Int(suggest * 100)), automatic at \(Int(automatic * 100)).")
    }

    private func tick(at value: Double, width: CGFloat) -> some View {
        Rectangle()
            .fill(Color.primary.opacity(0.45))
            .frame(width: 1.5, height: 10)
            .offset(x: width * value - 0.75)
    }

    private func caption(_ text: String, at value: Double, width: CGFloat) -> some View {
        Text(text)
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(.tertiary)
            .fixedSize()
            .offset(x: width * value - 8)
    }
}

// MARK: - Status orb

/// The assistant's presence: concentric rings that breathe while listening, a steady green
/// core on a call, and a dim still core when off.
struct StatusOrb: View {
    enum Mode { case off, listening, call }
    let mode: Mode
    var size: CGFloat = 64
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var breathe = false

    private var tint: Color {
        switch mode {
        case .off: return .gray
        case .listening: return Brand.accentBright
        case .call: return Brand.call
        }
    }

    private var symbol: String {
        switch mode {
        case .off: return "moon.zzz.fill"
        case .listening: return "waveform"
        case .call: return "phone.fill"
        }
    }

    var body: some View {
        ZStack {
            ForEach(0..<3, id: \.self) { ring in
                Circle()
                    .stroke(tint.opacity(mode == .off ? 0.08 : 0.22 - Double(ring) * 0.06), lineWidth: 1.2)
                    .frame(width: size * (0.62 + CGFloat(ring) * 0.2), height: size * (0.62 + CGFloat(ring) * 0.2))
                    .scaleEffect(breathe && mode != .off ? 1.06 + CGFloat(ring) * 0.03 : 1)
            }
            Circle()
                .fill(RadialGradient(colors: [tint, tint.opacity(0.55)], center: .topLeading,
                                     startRadius: 0, endRadius: size * 0.5))
                .frame(width: size * 0.5, height: size * 0.5)
                .shadow(color: tint.opacity(mode == .off ? 0 : 0.6), radius: breathe ? 14 : 8)
            Image(systemName: symbol)
                .font(.system(size: size * 0.2, weight: .bold))
                .foregroundStyle(.white)
                .symbolEffect(.variableColor.iterative, options: .repeating, isActive: mode == .listening && !reduceMotion)
        }
        .frame(width: size * 1.1, height: size * 1.1)
        .onAppear { startBreathing() }
        .onChange(of: mode) { _, _ in startBreathing() }
        .accessibilityHidden(true)
    }

    private func startBreathing() {
        guard !reduceMotion, mode != .off else { breathe = false; return }
        withAnimation(.easeInOut(duration: 1.8).repeatForever(autoreverses: true)) { breathe = true }
    }
}

// MARK: - Hero surface

/// The deep ink card the menu header and the assistant hero sit on. A mesh of the brand
/// hues under the ink on macOS 15+, a linear blend before.
struct HeroBackground: View {
    var tint: Color = Brand.accent
    var radius: CGFloat = Brand.radiusHero

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        ZStack {
            shape.fill(Brand.ink)
            if #available(macOS 15.0, *) {
                MeshGradient(width: 3, height: 2, points: [
                    [0, 0], [0.55, 0], [1, 0],
                    [0, 1], [0.45, 1], [1, 1],
                ], colors: [
                    tint.opacity(0.55), Brand.ink, Brand.signal.opacity(0.22),
                    Brand.ink, tint.opacity(0.3), Brand.ink,
                ])
                .clipShape(shape)
            } else {
                shape.fill(LinearGradient(colors: [tint.opacity(0.5), Brand.ink, Brand.signal.opacity(0.2)],
                                          startPoint: .topLeading, endPoint: .bottomTrailing))
            }
            shape.strokeBorder(.white.opacity(0.1), lineWidth: 1)
        }
    }
}

// MARK: - Semantic symbols

extension OutputRole {
    var symbol: String {
        switch self {
        case .unassigned: return "questionmark.circle"
        case .speakers: return "hifispeaker.2.fill"
        case .headphones: return "headphones"
        case .builtIn: return "laptopcomputer"
        case .display: return "display"
        case .interface: return "slider.vertical.3"
        case .excluded: return "nosign"
        }
    }

    var tint: Color {
        switch self {
        case .unassigned: return Brand.warn
        case .speakers: return Brand.accent
        case .headphones: return Brand.call
        case .builtIn: return Brand.builtIn
        case .display: return Brand.display
        case .interface: return Brand.interface
        case .excluded: return Brand.neutral
        }
    }

    /// Short label for chips, where `title` is too long.
    var shortTitle: String {
        switch self {
        case .unassigned: return "Unidentified"
        case .speakers: return "Speakers"
        case .headphones: return "Headphones"
        case .builtIn: return "Built-in"
        case .display: return "Display"
        case .interface: return "Interface"
        case .excluded: return "Excluded"
        }
    }
}

extension ListeningKind {
    var symbol: String {
        switch self {
        case .unknown: return "ear"
        case .music: return "music.note"
        case .speech: return "person.wave.2.fill"
        case .mixed: return "circle.lefthalf.filled"
        }
    }

    var tint: Color {
        switch self {
        case .unknown: return Brand.neutral
        case .music: return Brand.accent
        case .speech: return Brand.speech
        case .mixed: return Brand.warn
        }
    }
}

extension SourcePurpose {
    var symbol: String {
        switch self {
        case .music: return "music.note"
        case .calls: return "phone.fill"
        case .mixed: return "sparkles"
        case .ignore: return "minus.circle"
        }
    }
}

// MARK: - Menus with custom labels

extension View {
    /// A `Menu` that draws its label exactly as written. The borderless-button menu style
    /// flattens a custom label to its text and icon (AppKit draws it), which drops the
    /// chips' and tiles' shapes; the button style with a plain button keeps the view.
    func chromelessMenu() -> some View {
        self.menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
    }
}

// MARK: - Quantized bindings

extension Binding where Value: BinaryFloatingPoint & Sendable {
    /// Rounds writes to `step` — without the dense tick marks a stepped `Slider` draws — and
    /// drops writes that land on the current step, so a drag doesn't save on every pixel.
    func quantized(_ step: Value) -> Binding<Value> {
        Binding(get: { wrappedValue }, set: { newValue in
            let snapped = (newValue / step).rounded() * step
            if snapped != wrappedValue { wrappedValue = snapped }
        })
    }
}
