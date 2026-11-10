import SwiftUI
import AppKit

/// Presents an assistant suggestion as a floating glass card under the menu bar's right
/// edge, like a notification. It never takes focus from the app you're in, slides in
/// without a title bar, and settles by itself (the assistant's 20 s timeout) if ignored.
@MainActor
final class ListeningSuggestionPanel: NSObject, NSWindowDelegate {
    private var panel: NSPanel?
    private var dismissed: (() -> Void)?

    private enum Metrics {
        static let width: CGFloat = 384
        static let radius: CGFloat = 22
        static let margin: CGFloat = 14
    }

    func show(assistant: ListeningAssistant, decision: ListeningDecision) {
        hide()
        dismissed = { [weak assistant] in assistant?.dismiss(sourceID: decision.sourceID) }
        let card = ListeningSuggestionCard(assistant: assistant, decision: decision, shownAt: Date()) { [weak self] in
            self?.dismissed?()
        }
        .tint(Brand.accent)

        let hosting = NSHostingView(rootView: card)
        hosting.sizingOptions = [.intrinsicContentSize]
        let size = NSSize(width: Metrics.width, height: max(120, hosting.fittingSize.height))

        let p = ListeningPanel(contentRect: NSRect(origin: .zero, size: size),
                               styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isReleasedWhenClosed = false
        p.level = .floating
        p.hidesOnDeactivate = false
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.isMovableByWindowBackground = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.onCancel = { [weak self] in self?.dismissed?() }

        let chrome = makeChrome(size: size)
        hosting.frame = chrome.bounds
        hosting.autoresizingMask = [.width, .height]
        embed(hosting, in: chrome)
        p.contentView = chrome
        p.delegate = self

        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) }?.visibleFrame
            ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1200, height: 800)
        let final = NSPoint(x: screen.maxX - size.width - Metrics.margin, y: screen.maxY - Metrics.margin)
        p.setFrameTopLeftPoint(NSPoint(x: final.x, y: final.y + 10))
        p.alphaValue = 0
        panel = p
        p.orderFrontRegardless()
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        NSAnimationContext.runAnimationGroup { context in
            context.duration = reduceMotion ? 0.01 : 0.32
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.3, 1)
            p.animator().alphaValue = 1
            p.animator().setFrameTopLeftPoint(final)
        }
    }

    func hide() {
        panel?.orderOut(nil)
        panel?.contentView = nil
        panel = nil
        dismissed = nil
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool { dismissed?(); return false }

    /// Glass on macOS 26; a popover material before. SwiftUI's `glassEffect` draws nothing in
    /// a clear borderless panel (the island HUD learned this), so the chrome is AppKit.
    private func makeChrome(size: NSSize) -> NSView {
        let frame = NSRect(origin: .zero, size: size)
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: frame)
            glass.style = .regular
            glass.cornerRadius = Metrics.radius
            return glass
        }
        let effect = NSVisualEffectView(frame: frame)
        effect.material = .popover
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = Metrics.radius
        effect.layer?.masksToBounds = true
        return effect
    }

    private func embed(_ host: NSView, in chrome: NSView) {
        if #available(macOS 26.0, *), let glass = chrome as? NSGlassEffectView {
            glass.contentView = host
            return
        }
        chrome.addSubview(host)
    }
}

private final class ListeningPanel: NSPanel {
    var onCancel: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) { onCancel?() }
}

/// The suggestion as a card: which app, where it would go, why, and the choice.
struct ListeningSuggestionCard: View {
    let assistant: ListeningAssistant
    let decision: ListeningDecision
    let shownAt: Date
    let onClose: () -> Void

    private var isCall: Bool { decision.action == .callCandidate }
    private var targetName: String? {
        decision.targetUID.flatMap { uid in assistant.outputs.first { $0.id == uid }?.name }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                ZStack(alignment: .bottomTrailing) {
                    AppIcon(bundleID: decision.sourceID, name: decision.sourceName, size: 42)
                    IconTile(symbol: isCall ? "phone.fill" : "sparkles",
                             tint: isCall ? Brand.call : Brand.accent, size: 19, filled: true)
                        .offset(x: 4, y: 4)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(decision.isPreview ? "PREVIEW · NOTHING MOVES" : isCall ? "CALL CHECK" : "SUGGESTION")
                        .font(.system(size: 10, weight: .bold))
                        .tracking(0.8)
                        .foregroundStyle(isCall ? Brand.call : Brand.accent)
                    Text(isCall ? "Is \(decision.sourceName) on a call?"
                         : targetName.map { "Move \(decision.sourceName) to \($0)?" }
                            ?? "A better output for \(decision.sourceName)?")
                        .font(.system(size: 15, weight: .semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    Text(decision.reason)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(Color.primary.opacity(0.08)))
                }
                .buttonStyle(.plain)
                .help("Keep the current output for this playback")
                .accessibilityLabel("Dismiss suggestion")
            }

            ListeningSuggestionControls(assistant: assistant, decision: decision)

            if !decision.isPreview {
                SettleCountdown(start: shownAt, duration: 20)
            }
        }
        .padding(18)
        .frame(width: 384)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// A thin bar that drains over the assistant's settle window, so "ignore it" is a visible,
/// safe choice rather than a mystery.
private struct SettleCountdown: View {
    let start: Date
    let duration: TimeInterval

    var body: some View {
        TimelineView(.periodic(from: start, by: 0.25)) { context in
            let left = max(0, 1 - context.date.timeIntervalSince(start) / duration)
            VStack(alignment: .leading, spacing: 5) {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.primary.opacity(0.08))
                        Capsule().fill(Brand.controlFill).frame(width: geo.size.width * left)
                    }
                }
                .frame(height: 3)
                Text("Ignore it and the current output stays. This settles in \(Int((left * duration).rounded(.up))) s.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .accessibilityHidden(true)
    }
}

/// The choice itself: correct the label, pick the output, optionally remember, then act.
/// Shared by the floating card and the Now tab's source cards.
struct ListeningSuggestionControls: View {
    let assistant: ListeningAssistant
    let decision: ListeningDecision
    @State private var deviceUID: String
    @State private var kind: ListeningKind
    @State private var remember = false

    init(assistant: ListeningAssistant, decision: ListeningDecision) {
        self.assistant = assistant; self.decision = decision
        _deviceUID = State(initialValue: decision.targetUID ?? DeviceManager.defaultOutputDeviceUID() ?? "")
        _kind = State(initialValue: decision.kind == .music ? .music : .speech)
    }

    private var isCall: Bool { decision.action == .callCandidate }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !isCall {
                row("Sounds like") {
                    Picker("Sounds like", selection: $kind) {
                        Label("Music", systemImage: "music.note").tag(ListeningKind.music)
                        Label("Spoken", systemImage: "person.wave.2.fill").tag(ListeningKind.speech)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 190)
                }
            }
            row(isCall ? "Call output" : "Send to") {
                Picker("Output", selection: $deviceUID) {
                    Text("Choose an output").tag("")
                    ForEach(assistant.availableOutputs) { output in
                        Label(output.name, systemImage: output.role.symbol).tag(output.id)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 220)
            }
            Toggle(isOn: $remember) {
                Text(isCall ? "Treat this app's microphone use as a call from now on"
                     : "Remember for \(decision.sourceName) · \(kind.title.lowercased()) · \(assistant.configuration.profile.name)")
                    .font(.caption)
            }
            .toggleStyle(.checkbox)
            .disabled(!isCall && assistant.outputs.first { $0.id == deviceUID }?.role == .unassigned)
            if isCall {
                Text("Dictation and voice memos also use the microphone. Only trust this app if that fits how you use it.")
                    .font(.caption2).foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                Spacer()
                Button("Keep Current") { assistant.dismiss(sourceID: decision.sourceID) }
                    .controlSize(.large)
                Button {
                    if decision.isPreview { assistant.dismiss(sourceID: decision.sourceID); return }
                    if isCall {
                        assistant.confirmCall(sourceID: decision.sourceID, remember: remember, deviceUID: deviceUID)
                    } else {
                        assistant.move(decision, deviceUID: deviceUID, kind: kind, remember: remember)
                    }
                } label: {
                    Text(decision.isPreview ? "Close Preview" : isCall ? "Start Call Mode" : "Move Audio")
                        .fontWeight(.semibold)
                        .padding(.horizontal, 4)
                }
                .buttonStyle(.borderedProminent)
                .tint(isCall ? Brand.call : Brand.accent)
                .controlSize(.large)
                .disabled(!decision.isPreview && (deviceUID.isEmpty || !assistant.configuration.enabled))
            }
        }
    }

    private func row<Control: View>(_ title: String, @ViewBuilder control: () -> Control) -> some View {
        HStack(spacing: 10) {
            Text(title)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .frame(width: 76, alignment: .leading)
            control()
            Spacer(minLength: 0)
        }
    }
}
