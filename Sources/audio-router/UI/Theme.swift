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

/// A short track with a bead that travels while `active`. Shared by the menu-bar
/// island and the dropdown header so both read as the same live signal.
struct SignalTrack: View {
    var active: Bool
    var width: CGFloat = 52

    var body: some View {
        TimelineView(.animation(minimumInterval: active ? 1.0 / 30.0 : 0.5, paused: false)) { context in
            let period = 1.15
            let phase = active
                ? CGFloat(context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: period) / period)
                : 0
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                Capsule()
                    .fill(LinearGradient(colors: [Brand.accent, Brand.signal],
                                         startPoint: .leading, endPoint: .trailing))
                    .frame(width: active ? 14 : 6)
                    .offset(x: active ? (width - 14) * phase : 2)
                    .opacity(active ? 1 : 0.45)
            }
        }
        .frame(width: width, height: 4)
        .clipShape(Capsule())
        .accessibilityHidden(true)
    }
}

extension AudioDeviceInfo {
    var isBuiltIn: Bool { transportType == "BuiltIn" }
}
