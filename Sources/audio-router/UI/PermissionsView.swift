import SwiftUI

/// Shows the two TCC permissions the app needs, with live status and grant buttons.
struct PermissionsView: View {
    @Environment(AppStore.self) private var store
    @State private var showingTip = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PaneHeader(
                title: "Permissions",
                subtitle: "Audio Router needs these macOS permissions to work."
            ) {
                Button { store.refreshPermissions() } label: {
                    Label("Re-check", systemImage: "arrow.clockwise")
                }
                .controlSize(.large)
            }

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    PermissionRow(
                        symbol: "waveform.badge.mic",
                        title: "Screen & System Audio Recording",
                        detail: "Required to capture an app's audio so it can be re-routed to another device.",
                        granted: store.permissions.audioCapture,
                        grantLabel: store.captureGrantOpensSettings ? "Open System Settings…" : "Grant…",
                        grant: { store.requestAudioCapture() },
                        openSettings: { store.openAudioCaptureSettings() }
                    )

                    if !store.permissions.audioCapture {
                        relaunchHint
                    }

                    PermissionRow(
                        symbol: "keyboard",
                        title: "Accessibility",
                        detail: "Required for the volume-key hotkeys to intercept the keyboard volume keys and control a device's volume.",
                        granted: store.permissions.accessibility,
                        grant: { store.requestAccessibility() },
                        openSettings: { store.openAccessibilitySettings() }
                    )

                    automationNote

                    tipDisclosure
                }
                .padding(20)
            }
        }
    }

    /// Static informational note about the Automation (Apple Events) permission
    /// Play/Pause needs (issue #55). Deliberately NOT a `PermissionRow`/live probe: unlike
    /// Screen Recording and Accessibility, macOS has no reliable way to preflight Automation
    /// TCC per-target-app, so there's nothing honest to show as "granted"/"not granted"
    /// here. macOS prompts the first time Audio Router actually sends an Apple Event (e.g.
    /// the first Play/Pause tap on Spotify), which momentarily blocks the main thread — see
    /// `MediaControl`. Kept in sync with the mute-button tooltip by both surfaces citing the
    /// same capability (`MediaControl.canControlPlayback`).
    private var automationNote: some View {
        HStack(alignment: .top, spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Brand.wash(.secondary, 0.08))
                Image(systemName: "playpause.fill")
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }
            .frame(width: 42, height: 42)

            VStack(alignment: .leading, spacing: 4) {
                Text("Automation (Apple Events)").font(.headline)
                Text("Only needed for the Play/Pause button, and only for a few scriptable players (Spotify, Music, VLC, QuickTime Player). macOS asks the first time you tap Play/Pause on one of them — there's no way to check or grant this ahead of time. Every other app gets mute instead of pause.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
        }
        .padding(16)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: Brand.radiusCard, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Brand.radiusCard, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 1)
        )
    }

    /// Gates the developer/terminal tip (issue #48) behind a collapsed disclosure — it's
    /// correct but reads like engineer docs, and was rendering unconditionally even for
    /// users who already have a clean Finder-launched grant.
    private var tipDisclosure: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) { showingTip.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: showingTip ? "chevron.down" : "chevron.right")
                        .font(.caption2.weight(.semibold))
                    Text("Still not working?")
                        .font(.caption.weight(.medium))
                }
                .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)

            if showingTip { tipCard }
        }
    }

    private var relaunchHint: some View {
        HStack(spacing: 11) {
            Image(systemName: "arrow.clockwise.circle.fill").font(.title2).foregroundStyle(Brand.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text("Already enabled it in Settings?").font(.subheadline.weight(.medium))
                Text("macOS only applies this permission to a freshly launched app — quit and reopen to finish.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Quit & Reopen") { store.relaunch() }
                .buttonStyle(.borderedProminent)
        }
        .padding(13)
        .background(Brand.wash(), in: RoundedRectangle(cornerRadius: Brand.radiusControl, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Brand.radiusControl, style: .continuous)
                .strokeBorder(Brand.accent.opacity(0.22), lineWidth: 1)
        )
    }

    private var tipCard: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "lightbulb.fill").font(.title3).foregroundStyle(.yellow)
            VStack(alignment: .leading, spacing: 4) {
                Text("Tip: run from the app bundle").font(.subheadline.weight(.semibold))
                Text("If you launched from a terminal, macOS may grant these to the terminal instead of Audio Router. Build the bundle with `swift run audio-router bundle`, move it to /Applications, and launch from Finder for clean permissions.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: Brand.radiusCard, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Brand.radiusCard, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 1)
        )
    }
}

private struct PermissionRow: View {
    let symbol: String
    let title: String
    let detail: String
    let granted: Bool
    /// Primary CTA label — "Grant…" normally; the capture row swaps in "Open System
    /// Settings…" once the per-launch consent dialog is spent (#69), because a
    /// re-request would be a silent no-op.
    var grantLabel: String = "Grant…"
    let grant: () -> Void
    let openSettings: () -> Void

    var body: some View {
        // Granted reads calm; the item that still needs action gets the accent
        // tint and the clear CTA so attention lands where work remains.
        HStack(alignment: .top, spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(granted ? AnyShapeStyle(Brand.wash(.primary, 0.05)) : AnyShapeStyle(Brand.wash()))
                Image(systemName: granted ? "checkmark.circle.fill" : symbol)
                    .font(.title3)
                    .foregroundStyle(granted ? AnyShapeStyle(.green) : AnyShapeStyle(Brand.accent))
            }
            .frame(width: 42, height: 42)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(title).font(.headline)
                    statusPill
                }
                Text(detail).font(.callout).foregroundStyle(.secondary)
                if !granted {
                    Button("Open System Settings", action: openSettings)
                        .buttonStyle(.link).font(.caption).padding(.top, 2)
                }
            }
            Spacer(minLength: 8)
            if !granted {
                Button(grantLabel, action: grant).buttonStyle(.borderedProminent)
            }
        }
        .padding(16)
        .background(granted ? AnyShapeStyle(.background.secondary) : AnyShapeStyle(Brand.wash(Brand.accent, 0.07)),
                    in: RoundedRectangle(cornerRadius: Brand.radiusCard, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Brand.radiusCard, style: .continuous)
                .strokeBorder(granted ? AnyShapeStyle(Color(nsColor: .separatorColor).opacity(0.6))
                                      : AnyShapeStyle(Brand.accent.opacity(0.35)),
                              lineWidth: 1)
        )
    }

    private var statusPill: some View {
        HStack(spacing: 5) {
            Circle().fill(granted ? .green : .orange).frame(width: 7, height: 7)
            Text(granted ? "Granted" : "Not granted")
                .font(.caption.weight(.medium))
                .foregroundStyle(granted ? AnyShapeStyle(.green) : AnyShapeStyle(.orange))
        }
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background((granted ? Color.green : Color.orange).opacity(0.12), in: Capsule())
    }
}
