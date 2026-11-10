import SwiftUI

/// One live route in the menu-bar popover: the app (with a teal level halo), its output as
/// a tappable chip, play/pause when the app supports it, and a capsule volume slider whose
/// speaker glyph is the mute button.
struct RouteRowCompact: View {
    @Environment(AppStore.self) private var store
    let route: AudioRouter.ActiveRoute

    @State private var volume: Float = 1.0
    /// Skips the live-write echo when an external change is mirrored into `volume`.
    @State private var syncing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 9) {
                AppIconHalo(bundleID: route.bundleID, name: route.displayName, engine: route.engine, size: 22)
                Text(route.displayName)
                    .font(.system(size: 12.5, weight: .semibold))
                    .lineLimit(1)
                if route.isDucked {
                    Tag(text: "Ducked", tint: Brand.accent)
                        .help("Lowered to make room for a call. Restores by itself.")
                }
                if deviceSoftwareVolume < 1.0 {
                    Tag(text: "Device \(Int((deviceSoftwareVolume * 100).rounded()))%")
                        .help("The volume-key hotkeys lowered this device, which scales every route sent to it.")
                }
                Spacer(minLength: 4)
                deviceChip
                if MediaControl.canControlPlayback(bundleID: route.bundleID) {
                    Button { store.togglePlayback(for: route) } label: {
                        Image(systemName: "playpause.fill")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.secondary)
                            .frame(width: 22, height: 22)
                            .background(Circle().fill(Color.primary.opacity(0.07)))
                    }
                    .buttonStyle(.plain)
                    .help("Play or pause \(MediaControl.playerName(bundleID: route.bundleID) ?? route.displayName)")
                    .accessibilityLabel("Play or pause \(route.displayName)")
                }
            }
            CapsuleSlider(value: $volume,
                          range: 0...(route.allowBoost ? 2 : 1),
                          height: 24,
                          muted: route.isMuted,
                          dimmed: route.isDucked,
                          onToggleMute: { store.router.setMuted(for: route.appIdentifier, to: !route.isMuted) },
                          accessibilityLabel: "\(route.displayName) volume") { editing in
                if !editing { store.router.setVolume(for: route.appIdentifier, to: volume, persist: true) }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.primary.opacity(0.045)))
        .onAppear {
            if route.volume != volume { syncing = true }
            volume = route.volume
        }
        .onChange(of: route.volume) { _, newValue in
            if abs(newValue - volume) > 0.0001 { syncing = true; volume = newValue }
        }
        .onChange(of: volume) { _, newValue in
            if syncing { syncing = false; return }
            // Live audio while dragging; release commits via onEditingChanged.
            store.router.setVolume(for: route.appIdentifier, to: newValue, persist: false)
        }
    }

    /// The per-device software-volume multiplier (hotkey fallback), read through the router
    /// so SwiftUI tracks it.
    private var deviceSoftwareVolume: Float {
        store.router.deviceSoftwareVolume(forUID: route.targetDevice.uid)
    }

    private var deviceChipLabel: String {
        route.followsSystemDefault ? "Default · \(route.targetDevice.name)" : route.targetDevice.name
    }

    /// Clicking the chip lists the outputs and retargets through `addRoute`, carrying the
    /// volume, boost, mute, and secondary intent across.
    private var deviceChip: some View {
        Menu {
            Picker("Output device", selection: deviceBinding) {
                Label("System Default", systemImage: "circle.dotted")
                    .tag(RouteConfig.systemDefaultUID)
                Divider()
                ForEach(store.devices, id: \.uid) { device in
                    Label(device.name, systemImage: deviceSymbol(for: device.transportType))
                        .tag(device.uid)
                }
            }
            .pickerStyle(.inline)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: route.followsSystemDefault
                      ? "circle.dotted" : deviceSymbol(for: route.targetDevice.transportType))
                    .font(.system(size: 9, weight: .semibold))
                Text(deviceChipLabel)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 7, weight: .bold))
                    .opacity(0.55)
            }
            .foregroundStyle(.primary.opacity(0.8))
            .padding(.horizontal, 8).padding(.vertical, 3.5)
            .background(Capsule().fill(Color.primary.opacity(0.08)))
        }
        .chromelessMenu()
        .menuIndicator(.hidden)
        .layoutPriority(-1)
        .frame(maxWidth: 140, alignment: .trailing)
        .help(route.secondaryDevice.map { "\(deviceChipLabel) + \($0.name)" } ?? deviceChipLabel)
    }

    /// Drives the picker straight off the route: a different device retargets immediately.
    private var deviceBinding: Binding<String> {
        Binding(
            get: { route.followsSystemDefault ? RouteConfig.systemDefaultUID : route.targetDevice.uid },
            set: { newUID in
                let current = route.followsSystemDefault ? RouteConfig.systemDefaultUID : route.targetDevice.uid
                guard newUID != current, !newUID.isEmpty else { return }
                do {
                    _ = try store.router.addRoute(appIdentifier: route.appIdentifier,
                                                  deviceUIDOrName: newUID,
                                                  secondaryDeviceUIDOrName: route.secondaryIntentUID,
                                                  volume: route.volume,
                                                  allowBoost: route.allowBoost,
                                                  muted: route.isMuted)
                } catch {
                    store.reportRouteError(AppStore.routeErrorMessage(error))
                }
            }
        )
    }
}
