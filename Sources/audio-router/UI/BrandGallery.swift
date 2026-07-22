import SwiftUI

/// A developer-only design board that reconstructs each UI surface from static
/// sample data (no audio engine), so the visual design can be rendered to PNG and
/// reviewed without launching the GUI. Not referenced by the shipping app.
struct BrandGallery: View {
    var body: some View {
        HStack(alignment: .top, spacing: 22) {
            // Left: the menu-bar dropdown.
            VStack(spacing: 14) {
                sectionLabel("Menu Bar")
                menuBarMock
                sectionLabel("Volume HUD")
                hudMock
            }
            .frame(width: 340)

            // Right: main-window panes.
            VStack(alignment: .leading, spacing: 14) {
                sectionLabel("Routes")
                routeCard(app: "com.apple.Music", name: "Music", bundle: "com.apple.Music",
                          device: "Studio Display", transport: "USB", percent: 82, level: 0.62)
                routeCard(app: "com.apple.Safari", name: "Safari", bundle: "com.apple.Safari",
                          device: "MacBook Pro Speakers", transport: "BuiltIn", percent: 100, level: 0.18)
                sectionLabel("Volume Hotkeys")
                hotkeyCard
                sectionLabel("Permissions")
                permissionRow(granted: true)
                permissionRow(granted: false)
            }
            .frame(width: 460)
        }
        .padding(28)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func sectionLabel(_ text: String) -> some View {
        Text(text.uppercased())
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(.tertiary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Menu bar

    private var menuBarMock: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                BrandBadge(size: 26)
                VStack(alignment: .leading, spacing: 0) {
                    Text("Audio Router").font(.system(size: 14, weight: .semibold))
                    Text("2 active routes").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
            }
            compactRow(app: "com.apple.Music", name: "Music", device: "Studio Display",
                       transport: "USB", percent: 82, level: 0.62)
            compactRow(app: "com.spotify.client", name: "Spotify", device: "AirPods Pro",
                       transport: "Bluetooth", percent: 55, level: 0.30)
            Divider().opacity(0.6)
            VStack(spacing: 1) {
                menuAction("Open Audio Router", "slider.horizontal.3")
                menuAction("Settings", "gearshape")
                menuAction("Quit", "power")
            }
        }
        .padding(14)
        .frame(width: 332)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(Color(nsColor: .separatorColor).opacity(0.5), lineWidth: 1))
    }

    private func menuAction(_ title: String, _ symbol: String) -> some View {
        HStack(spacing: 9) {
            Image(systemName: symbol).font(.system(size: 13)).foregroundStyle(.secondary).frame(width: 18)
            Text(title).font(.system(size: 13))
            Spacer()
        }
        .padding(.vertical, 6).padding(.horizontal, 8)
    }

    private func compactRow(app: String, name: String, device: String, transport: String,
                            percent: Int, level: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 9) {
                AppIcon(bundleID: app, name: name, size: 22)
                Text(name).font(.system(size: 13, weight: .semibold))
                Spacer(minLength: 6)
                HStack(spacing: 4) {
                    Image(systemName: deviceSymbol(for: transport)).font(.system(size: 9))
                    Text(device).font(.system(size: 11, weight: .medium)).lineLimit(1)
                }
                .foregroundStyle(Brand.accent)
                .padding(.horizontal, 7).padding(.vertical, 3)
                .background(Brand.wash(), in: Capsule())
            }
            HStack(spacing: 8) {
                Image(systemName: "speaker.fill").font(.system(size: 10)).foregroundStyle(.tertiary).frame(width: 12)
                VStack(spacing: 5) {
                    sliderTrack(value: level)
                    meter(level)
                }
                Text("\(percent)%").font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                    .frame(width: 34, alignment: .trailing)
            }
        }
        .padding(11)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous)
            .strokeBorder(Color(nsColor: .separatorColor).opacity(0.5), lineWidth: 1))
    }

    // MARK: Routes

    private func routeCard(app: String, name: String, bundle: String, device: String,
                           transport: String, percent: Int, level: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                AppIcon(bundleID: app, name: name, size: 30)
                    .padding(7)
                    .background(Brand.wash(.primary, 0.05),
                                in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).font(.headline)
                    Text(bundle).font(.caption).foregroundStyle(.tertiary)
                }
                Spacer(minLength: 8)
                HStack(spacing: 6) {
                    Image(systemName: deviceSymbol(for: transport)).font(.caption).foregroundStyle(Brand.accent)
                    Text(device).font(.system(size: 12)).foregroundStyle(.primary)
                    Image(systemName: "chevron.up.chevron.down").font(.system(size: 9)).foregroundStyle(.tertiary)
                }
                Image(systemName: "trash").foregroundStyle(.secondary)
            }
            HStack(spacing: 12) {
                Image(systemName: "speaker.fill").foregroundStyle(.secondary).frame(width: 18)
                VStack(spacing: 8) {
                    sliderTrack(value: level)
                    meter(level)
                }
                Text("\(percent)%").font(.callout.monospacedDigit().weight(.medium))
                    .foregroundStyle(percent > 100 ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                    .frame(width: 48, alignment: .trailing)
            }
        }
        .brandCard()
    }

    // MARK: Hotkeys

    private var hotkeyCard: some View {
        HStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Brand.wash())
                Image(systemName: "keyboard").font(.system(size: 15)).foregroundStyle(Brand.accent)
            }
            .frame(width: 38, height: 38)
            HStack(spacing: 8) {
                Text("HOLD").font(.system(size: 9, weight: .bold)).foregroundStyle(.tertiary)
                pill("⌥ Right Option")
            }
            Image(systemName: "arrow.right")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Brand.accent.opacity(0.7))
            HStack(spacing: 6) {
                Image(systemName: "hifispeaker.fill").font(.caption).foregroundStyle(Brand.accent)
                pill("Studio Display")
            }
            Spacer(minLength: 0)
            Image(systemName: "trash").foregroundStyle(.secondary)
        }
        .brandCard(padding: 14)
    }

    // MARK: Permissions

    private func permissionRow(granted: Bool) -> some View {
        HStack(alignment: .top, spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(granted ? AnyShapeStyle(Brand.wash(.primary, 0.05)) : AnyShapeStyle(Brand.wash()))
                Image(systemName: granted ? "checkmark.circle.fill" : "keyboard")
                    .font(.title3).foregroundStyle(granted ? AnyShapeStyle(.green) : AnyShapeStyle(Brand.accent))
            }
            .frame(width: 42, height: 42)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(granted ? "Screen & System Audio" : "Accessibility").font(.headline)
                    HStack(spacing: 5) {
                        Circle().fill(granted ? .green : .orange).frame(width: 7, height: 7)
                        Text(granted ? "Granted" : "Not granted")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(granted ? AnyShapeStyle(.green) : AnyShapeStyle(.orange))
                    }
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background((granted ? Color.green : Color.orange).opacity(0.12), in: Capsule())
                }
                Text(granted ? "Required to capture an app's audio so it can be re-routed."
                             : "Required for the volume keys to steer a device's volume.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if !granted { Text("Grant…").font(.callout).padding(.horizontal, 12).padding(.vertical, 5)
                .background(Brand.accent, in: RoundedRectangle(cornerRadius: 6)).foregroundStyle(.white) }
        }
        .padding(16)
        .background(granted ? AnyShapeStyle(.background.secondary) : AnyShapeStyle(Brand.wash(Brand.accent, 0.07)),
                    in: RoundedRectangle(cornerRadius: 13, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous)
            .strokeBorder(granted ? AnyShapeStyle(Color(nsColor: .separatorColor).opacity(0.6))
                                  : AnyShapeStyle(Brand.accent.opacity(0.35)), lineWidth: 1))
    }

    // MARK: HUD

    private var hudMock: some View {
        VStack(spacing: 9) {
            HStack(spacing: 10) {
                Image(systemName: "speaker.wave.2.fill").font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(Brand.accent).frame(width: 24)
                Text("Studio Display").font(.system(size: 13, weight: .semibold))
                Spacer(minLength: 0)
                Text("68%").font(.system(size: 12, weight: .semibold)).monospacedDigit().foregroundStyle(.secondary)
            }
            meter(0.68, height: 8)
        }
        .padding(.horizontal, 16).padding(.vertical, 14)
        .frame(width: 280)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
            .strokeBorder(.white.opacity(0.10), lineWidth: 1))
    }

    // MARK: Shared bits

    private func pill(_ text: String) -> some View {
        Text(text).font(.system(size: 12, weight: .medium))
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(Brand.wash(.primary, 0.06), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.5), lineWidth: 1))
    }

    private func sliderTrack(value: CGFloat) -> some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary).frame(height: 4)
                Capsule().fill(Brand.accent).frame(width: geo.size.width * min(1, value / 2), height: 4)
                Circle().fill(.white).frame(width: 14, height: 14)
                    .shadow(color: .black.opacity(0.25), radius: 1, y: 0.5)
                    .offset(x: geo.size.width * min(1, value / 2) - 7)
            }
            .frame(maxHeight: .infinity, alignment: .center)
        }
        .frame(height: 16)
    }

    private func meter(_ level: CGFloat, height: CGFloat = 3) -> some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                Capsule().fill(signalRamp)
                    .frame(width: geo.size.width * level)
                    .shadow(color: Brand.signal.opacity(Double(level) * 0.7), radius: 3)
            }
        }
        .frame(height: height)
    }
}
