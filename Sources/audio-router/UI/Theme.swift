import SwiftUI
import AppKit

/// Resolves an app icon for a bundle id (preferred) or a display name, with an
/// SF Symbol fallback when no app can be found.
struct AppIcon: View {
    let bundleID: String?
    let name: String
    var size: CGFloat = 22

    var body: some View {
        Group {
            if let image = Self.icon(bundleID: bundleID, name: name) {
                Image(nsImage: image).resizable().interpolation(.high)
            } else {
                Image(systemName: "app.dashed").resizable()
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
    }

    static func icon(bundleID: String?, name: String) -> NSImage? {
        let workspace = NSWorkspace.shared
        if let bundleID, let url = workspace.urlForApplication(withBundleIdentifier: bundleID) {
            return workspace.icon(forFile: url.path)
        }
        if let running = NSWorkspace.shared.runningApplications.first(where: {
            $0.localizedName == name || $0.bundleIdentifier == bundleID
        }), let icon = running.icon {
            return icon
        }
        return nil
    }
}

/// A small SF Symbol for a device based on its transport type.
func deviceSymbol(for transport: String) -> String {
    switch transport {
    case "BuiltIn":            return "laptopcomputer"
    case "USB":                return "hifispeaker.fill"
    case "Bluetooth", "BluetoothLE": return "airpodspro"
    case "HDMI", "DisplayPort": return "tv"
    default:                   return "speaker.wave.2.fill"
    }
}

/// The teal "signal" ramp used by every live meter. Deliberately NOT the violet
/// accent, so a meter never reads as the (violet) volume slider above it.
let signalRamp = LinearGradient(
    colors: [Brand.signal, Color(red: 0.40, green: 0.92, blue: 0.99)],
    startPoint: .leading, endPoint: .trailing
)

/// Live VU meter fed by a `RouteEngine`'s RMS level, polled off the audio thread.
/// A thin teal "signal" bar that glows softly when audio flows — distinct from the
/// volume slider so the two never read as duplicate controls.
struct MeterBar: View {
    let engine: RouteEngine
    var height: CGFloat = 3

    /// Whether the meter is currently idling (audio has been silent for a beat). Drives
    /// the timeline down to a slow poll so an all-day menu-bar app isn't animating a stack
    /// of flat meters at 30 fps. `engine.currentLevel` is a raw pointer read, NOT
    /// observation-tracked, so the timeline can't fully stop — it must keep ticking (slowly)
    /// to notice audio resume. Corrected each tick against the live level, so it self-heals
    /// regardless of the app's audio state when the row first appears.
    @State private var idle = true

    /// Below this scaled RMS the meter reads as flat; used as the silence threshold.
    private static let silenceThreshold: Float = 0.0015

    var body: some View {
        let interval: Double = idle ? 0.5 : 1.0 / 30.0
        TimelineView(.animation(minimumInterval: interval, paused: false)) { _ in
            bar(for: engine.currentLevel)
        }
        .frame(height: height)
        // Decorative live level; the volume value is already exposed on the slider.
        .accessibilityHidden(true)
    }

    /// Draws the bar for the current level and, as a side effect, corrects `idle` against
    /// reality so the timeline re-arms at the matching cadence. Not a `@ViewBuilder`, so
    /// the state-sync statement is allowed alongside the returned view.
    private func bar(for raw: Float) -> some View {
        let audible = raw > Self.silenceThreshold
        if audible == idle {
            // State disagrees with reality — flip it (deferred so we don't mutate @State
            // mid-view-update), which re-evaluates `body` and re-arms the timeline.
            DispatchQueue.main.async { idle = !audible }
        }
        return GeometryReader { geo in
            // RMS is small; scale and soft-clip for a lively but bounded meter.
            let level = min(1.0, CGFloat(raw) * 3.0)
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                Capsule()
                    .fill(signalRamp)
                    .frame(width: max(0, geo.size.width * level))
                    .shadow(color: Brand.signal.opacity(Double(level) * 0.7),
                            radius: 3, x: 0, y: 0)
            }
        }
    }
}

extension AudioDeviceInfo {
    var isBuiltIn: Bool { transportType == "BuiltIn" }
}
