import SwiftUI
import AppKit

/// Shows the volume HUD in a borderless, non-activating, click-through `NSPanel`.
///
/// A real `NSPanel` (not a SwiftUI `Window`) is used deliberately: it can be made
/// click-through and shown with `orderFrontRegardless()` without stealing key focus
/// from the app the user is actually working in.
@MainActor
final class HUDController {
    private var panel: NSPanel?

    func update(_ state: HUDState?) {
        guard let state else { panel?.orderOut(nil); return }
        let panel = panel ?? makePanel()
        self.panel = panel
        panel.contentView = NSHostingView(rootView: HUDView(state: state))
        if let screen = NSScreen.main {
            let size = NSSize(width: 280, height: 84)
            let visible = screen.visibleFrame
            panel.setFrame(NSRect(x: visible.midX - size.width / 2,
                                  y: visible.minY + 140,
                                  width: size.width, height: size.height),
                           display: true)
        }
        panel.orderFrontRegardless()
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero,
                            styleMask: [.nonactivatingPanel, .borderless],
                            backing: .buffered, defer: true)
        panel.level = .screenSaver
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        return panel
    }
}

private struct HUDView: View {
    let state: HUDState

    private var symbol: String {
        if state.muted || state.level <= 0.001 { return "speaker.slash.fill" }
        if state.level < 0.33 { return "speaker.wave.1.fill" }
        if state.level < 0.66 { return "speaker.wave.2.fill" }
        return "speaker.wave.3.fill"
    }

    var body: some View {
        VStack(spacing: 9) {
            HStack(spacing: 10) {
                Image(systemName: symbol)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(state.muted ? AnyShapeStyle(.secondary) : AnyShapeStyle(Brand.accent))
                    .frame(width: 24)
                Text(state.deviceName)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                Spacer(minLength: 0)
                Text(state.muted ? "Muted" : "\(Int((state.level * 100).rounded()))%")
                    .font(.system(size: 12, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(.quaternary)
                    Capsule()
                        .fill(state.muted
                              ? AnyShapeStyle(Color.secondary)
                              : AnyShapeStyle(LinearGradient(colors: [Brand.accent, Brand.signal],
                                                             startPoint: .leading, endPoint: .trailing)))
                        .frame(width: max(6, geo.size.width * CGFloat(state.muted ? 0 : min(1, state.level))))
                }
            }
            .frame(height: 8)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(.white.opacity(0.10), lineWidth: 1)
        )
    }
}
