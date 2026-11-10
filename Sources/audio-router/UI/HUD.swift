import SwiftUI
import AppKit

/// Which face the menu-bar capsule is showing. The capsule stays on screen and
/// springs between these; it does not appear and vanish like a HUD.
enum IslandKind: Equatable {
    case compact
    case volume
    case call
}

/// Live state for the capsule. A class so the panel's SwiftUI view can observe
/// changes without being reconstructed, which is what lets the shape spring.
@MainActor
@Observable
final class IslandFeed {
    var kind: IslandKind = .compact
    var deviceName = ""
    var level: Float = 0
    var muted = false
    var callDetail: String?
    /// Whether the compact pill stays on screen between events (Settings → General).
    var restingVisible = true
    /// Loudest routed app right now. Read from the compact face; not observation-tracked.
    var loudest: @MainActor () -> Float = { 0 }
}

/// The capsule under the menu bar.
///
/// It rests as a small dark pill for as long as the app is running. A volume-key
/// press or a call duck springs the pill open, then it springs shut again. With the
/// resting pill turned off, the panel is ordered out at rest: it springs open from
/// the pill for a volume or call face, then shrinks and fades away.
///
/// The glass has to be an `NSGlassEffectView` (or a HUD material before macOS 26).
/// SwiftUI `glassEffect` inside this clear, click-through panel draws no pixels —
/// the window is on screen and its buffer is empty — so the volume keys looked
/// like they did nothing. The panel itself stays a fixed clear canvas; the glass
/// view's frame is what springs, which is the morph.
@MainActor
final class HUDController {
    let feed = IslandFeed()
    private var panel: NSPanel?
    private var chrome: NSView?
    private var screenObserver: NSObjectProtocol?
    /// Bumped on every present, so a fade-out that finishes late can't hide a face
    /// that opened after it started.
    private var hideGeneration = 0

    private enum Metrics {
        static let canvas = NSSize(width: 460, height: 96)
        static let topGap: CGFloat = 6

        static func size(for kind: IslandKind) -> NSSize {
            switch kind {
            case .compact: return NSSize(width: 136, height: 36)
            case .volume: return NSSize(width: 392, height: 56)
            case .call: return NSSize(width: 420, height: 66)
            }
        }
    }

    func start(restingVisible: Bool, loudest: @escaping @MainActor () -> Float) {
        feed.restingVisible = restingVisible
        feed.loudest = loudest
        ensurePanel()
    }

    /// Shows or hides the resting pill. An open volume or call face is left alone;
    /// the new choice applies when it settles back to compact.
    func setRestingVisible(_ visible: Bool) {
        feed.restingVisible = visible
        guard feed.kind == .compact else { return }
        if visible {
            showPanel()
        } else {
            hidePanel(animated: !reduceMotion)
        }
    }

    func present(kind: IslandKind, state: HUDState?) {
        ensurePanel()
        if let state {
            feed.deviceName = state.deviceName
            feed.level = state.level
            feed.muted = state.muted
            feed.callDetail = state.callDetail
        }
        let morph = feed.kind != kind
        feed.kind = kind
        placePanel()
        if morph {
            morphChrome(to: kind, animated: !reduceMotion)
        }
        if shouldShow {
            showPanel()
        } else {
            hidePanel(animated: !reduceMotion)
        }
    }

    private var reduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    private var shouldShow: Bool {
        feed.kind != .compact || feed.restingVisible
    }

    private func showPanel() {
        guard let panel else { return }
        hideGeneration += 1
        // A zero-length group replaces a fade-out that may still be running.
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            panel.animator().alphaValue = 1
        }
        panel.orderFrontRegardless()
    }

    /// Fades the panel out alongside the shrink to the pill, then orders it out.
    private func hidePanel(animated: Bool) {
        guard let panel, panel.isVisible else { return }
        hideGeneration += 1
        let generation = hideGeneration
        guard animated else {
            panel.orderOut(nil)
            return
        }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.4
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.hideGeneration == generation, !self.shouldShow else { return }
                self.panel?.orderOut(nil)
                self.panel?.alphaValue = 1
            }
        })
    }

    private func ensurePanel() {
        guard panel == nil else { return }
        guard let screen = targetScreen() else { return }
        let frame = panelFrame(on: screen)
        let panel = NSPanel(contentRect: frame,
                            styleMask: [.nonactivatingPanel, .borderless],
                            backing: .buffered, defer: false)
        panel.level = .screenSaver
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]

        let container = NSView(frame: NSRect(origin: .zero, size: Metrics.canvas))
        container.autoresizingMask = [.width, .height]
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.clear.cgColor

        let chromeFrame = chromeFrame(for: .compact)
        let chrome = makeChrome(frame: chromeFrame)
        let host = NSHostingView(rootView: IslandView(feed: feed))
        host.sizingOptions = [.standardBounds]
        host.safeAreaRegions = []
        host.appearance = NSAppearance(named: .darkAqua)
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.clear.cgColor
        embed(host, in: chrome)
        container.addSubview(chrome)
        panel.contentView = container
        self.panel = panel
        self.chrome = chrome
        if shouldShow {
            panel.orderFrontRegardless()
        }

        if screenObserver == nil {
            screenObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.placePanel()
                    if self.shouldShow {
                        self.panel?.orderFrontRegardless()
                    }
                }
            }
        }
    }

    private func placePanel() {
        guard let panel, let screen = targetScreen() else { return }
        let frame = panelFrame(on: screen)
        if panel.frame != frame {
            panel.setFrame(frame, display: true, animate: false)
        }
    }

    private func morphChrome(to kind: IslandKind, animated: Bool) {
        guard let chrome else { return }
        let frame = chromeFrame(for: kind)
        let radius = frame.height / 2
        guard animated else {
            chrome.frame = frame
            applyCornerRadius(radius, to: chrome)
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.48
            context.allowsImplicitAnimation = true
            // A little overshoot, then settle — the island stretch.
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.18, 1.15, 0.32, 1)
            chrome.animator().frame = frame
            if #available(macOS 26.0, *), let glass = chrome as? NSGlassEffectView {
                glass.animator().cornerRadius = radius
            }
        }
        if #unavailable(macOS 26.0) {
            chrome.layer?.cornerRadius = radius
        }
    }

    private func chromeFrame(for kind: IslandKind) -> NSRect {
        let size = Metrics.size(for: kind)
        return NSRect(x: (Metrics.canvas.width - size.width) / 2,
                      y: Metrics.canvas.height - size.height - Metrics.topGap,
                      width: size.width,
                      height: size.height)
    }

    private func panelFrame(on screen: NSScreen) -> NSRect {
        let visible = screen.visibleFrame
        let size = Metrics.canvas
        return NSRect(x: visible.midX - size.width / 2,
                      y: visible.maxY - size.height - 2,
                      width: size.width,
                      height: size.height)
    }

    private func targetScreen() -> NSScreen? {
        NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
    }

    private func makeChrome(frame: NSRect) -> NSView {
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: frame)
            glass.style = .clear
            glass.cornerRadius = frame.height / 2
            return glass
        }
        let effect = NSVisualEffectView(frame: frame)
        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = frame.height / 2
        effect.layer?.masksToBounds = true
        return effect
    }

    private func embed(_ host: NSView, in chrome: NSView) {
        if #available(macOS 26.0, *), let glass = chrome as? NSGlassEffectView {
            glass.contentView = host
            return
        }
        host.frame = chrome.bounds
        host.autoresizingMask = [.width, .height]
        chrome.addSubview(host)
    }

    private func applyCornerRadius(_ radius: CGFloat, to chrome: NSView) {
        if #available(macOS 26.0, *), let glass = chrome as? NSGlassEffectView {
            glass.cornerRadius = radius
        } else {
            chrome.layer?.cornerRadius = radius
        }
    }
}

private struct IslandView: View {
    @Bindable var feed: IslandFeed
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            compactFace
                .opacity(feed.kind == .compact ? 1 : 0)
            volumeFace
                .opacity(feed.kind == .volume ? 1 : 0)
            callFace
                .opacity(feed.kind == .call ? 1 : 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .animation(reduceMotion ? .linear(duration: 0.01) : .easeOut(duration: 0.16), value: feed.kind)
    }

    private var compactFace: some View {
        TimelineView(.animation(minimumInterval: 0.5, paused: feed.kind != .compact || !feed.restingVisible)) { _ in
            let hot = feed.loudest() > 0.0015
            HStack(spacing: 8) {
                RouterMark(tint: .white, accent: Brand.signal, weight: 0.09)
                    .frame(width: 18, height: 18)
                SignalTrack(active: hot && !reduceMotion && feed.kind == .compact, width: 56)
            }
        }
    }

    private var volumeFace: some View {
        let pct = Int((feed.level * 100).rounded())
        return HStack(spacing: 10) {
            Image(systemName: speakerSymbol)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(feed.muted ? AnyShapeStyle(.white.opacity(0.55)) : AnyShapeStyle(.white))
                .frame(width: 20)
            Text(feed.muted ? "Muted" : "\(pct)")
                .font(.system(size: 26, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.white)
                .contentTransition(.numericText(value: Double(pct)))
                .frame(minWidth: feed.muted ? 72 : 42, alignment: .leading)
            Capsule()
                .fill(.white.opacity(0.22))
                .overlay(alignment: .leading) {
                    Capsule()
                        .fill(LinearGradient(colors: [Brand.accent, Brand.signal],
                                             startPoint: .leading, endPoint: .trailing))
                        .scaleEffect(x: feed.muted ? 0.03 : CGFloat(min(1, max(0.04, feed.level))),
                                     y: 1, anchor: .leading)
                }
                .frame(maxWidth: .infinity)
                .frame(height: 6)
                .animation(.spring(response: 0.35, dampingFraction: 0.8), value: feed.level)
            Text(feed.deviceName)
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1)
                .foregroundStyle(.white.opacity(0.72))
                .frame(maxWidth: 120, alignment: .trailing)
        }
        .padding(.horizontal, 16)
    }

    private var callFace: some View {
        HStack(spacing: 10) {
            Image(systemName: feed.deviceName == "Resumed" ? "play.fill" : (feed.muted ? "pause.fill" : "speaker.wave.2.fill"))
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(feed.deviceName)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                if let detail = feed.callDetail {
                    Text(detail)
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.72))
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            SignalTrack(active: feed.kind == .call && !reduceMotion, width: 44)
        }
        .padding(.horizontal, 16)
    }

    private var speakerSymbol: String {
        if feed.muted || feed.level <= 0.001 { return "speaker.slash.fill" }
        if feed.level < 0.33 { return "speaker.wave.1.fill" }
        if feed.level < 0.66 { return "speaker.wave.2.fill" }
        return "speaker.wave.3.fill"
    }
}
