import SwiftUI

/// One active route in the menu-bar dropdown: app, target device chip, and a live
/// volume slider with a meter underneath.
struct RouteRowCompact: View {
    @Environment(AppStore.self) private var store
    let route: AudioRouter.ActiveRoute

    @State private var volume: Float = 1.0
    /// See `RouteRow.syncing` — skips the live-write echo of external value sync.
    @State private var syncing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 9) {
                AppIcon(bundleID: route.bundleID, name: route.displayName, size: 22)
                Text(route.displayName)
                    .font(.system(size: 13, weight: .semibold)).lineLimit(1)
                if route.isDucked { duckedBadge }
                Spacer(minLength: 6)
                if deviceSoftwareVolume < 1.0 { deviceVolumeChip }
                deviceChip
            }

            HStack(spacing: 8) {
                if MediaControl.canControlPlayback(bundleID: route.bundleID) {
                    Button { store.togglePlayback(for: route) } label: {
                        Image(systemName: "playpause.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .frame(width: 12)
                    }
                    .buttonStyle(.borderless)
                    .help("Play or pause \(MediaControl.playerName(bundleID: route.bundleID) ?? route.displayName)")
                    .accessibilityLabel("Play or pause \(route.displayName)")
                }
                Button { store.router.setMuted(for: route.appIdentifier, to: !route.isMuted) } label: {
                    Image(systemName: route.isMuted ? "speaker.slash.fill" : "speaker.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(route.isMuted ? AnyShapeStyle(.orange) : AnyShapeStyle(.tertiary))
                        .frame(width: 12)
                }
                .buttonStyle(.borderless)
                .help(route.isMuted ? "Unmute" : "Mute")
                .accessibilityLabel(route.isMuted ? "Unmute \(route.displayName)" : "Mute \(route.displayName)")
                VStack(spacing: 5) {
                    // Matches the route's ceiling — 100%, or 200% when boost is enabled
                    // (toggled in the main window's Routes pane).
                    Slider(value: $volume, in: 0...(route.allowBoost ? Float(2) : Float(1))) { editing in
                        if !editing { store.router.setVolume(for: route.appIdentifier, to: volume, persist: true) }
                    }
                    .controlSize(.small)
                    .accessibilityLabel("\(route.displayName) volume")
                    .accessibilityValue("\(Int((volume * 100).rounded()))%")
                    MeterBar(engine: route.engine, height: 3)
                }
                .opacity(route.isMuted ? 0.45 : (route.isDucked ? 0.7 : 1))
                Text("\(Int((volume * 100).rounded()))%")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 34, alignment: .trailing)
            }
        }
        .padding(11)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: Brand.radiusControl, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Brand.radiusControl, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.5), lineWidth: 1)
        )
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

    /// Compact "Ducked" badge — the route is transiently lowered (still audible) by the
    /// focus flow, so a dimmed slider doesn't read as broken.
    private var duckedBadge: some View {
        Text("Ducked")
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(Brand.accent)
            .padding(.horizontal, 5).padding(.vertical, 1)
            .background(Brand.wash(Brand.accent, 0.14), in: Capsule())
            .help("Temporarily lowered to make room for a call. Restores automatically.")
    }

    /// The per-device software-volume multiplier (hotkey fallback). Read through the
    /// router so SwiftUI tracks changes.
    private var deviceSoftwareVolume: Float {
        store.router.deviceSoftwareVolume(forUID: route.targetDevice.uid)
    }

    /// Surfaces a per-device software volume below 100% so its invisible scaling of this
    /// route's output isn't mistaken for a broken slider.
    private var deviceVolumeChip: some View {
        Text("Device \(Int((deviceSoftwareVolume * 100).rounded()))%")
            .font(.system(size: 10, weight: .medium).monospacedDigit())
            .foregroundStyle(.secondary)
            .padding(.horizontal, 5).padding(.vertical, 1)
            .background(Brand.wash(.secondary, 0.14), in: Capsule())
            .help("This device's volume is lowered by the volume-key hotkeys, scaling every route sent to it on top of the slider.")
    }

    /// The chip's full label text, used both on-screen and as the tooltip so a truncated
    /// name and its `.help` never disagree.
    private var deviceChipLabel: String {
        route.followsSystemDefault
            ? "System Default · \(route.targetDevice.name)"
            : route.targetDevice.name
    }

    /// Tappable device chip: clicking it drops down the output devices and retargets
    /// the route to the chosen one. Reuses `AudioRouter.addRoute`'s retarget path
    /// (same call the main window's Routes pane uses), so volume and boost carry over.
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
            .pickerStyle(.inline) // checkmark on the current device
        } label: {
            HStack(spacing: 4) {
                Image(systemName: route.followsSystemDefault
                      ? "circle.dotted" : deviceSymbol(for: route.targetDevice.transportType))
                    .font(.system(size: 9))
                // Issue #58c: a long device name used to force the chip (and the fixed-
                // width menu-bar dropdown) wider than the row. `.fixedSize()` is gone so
                // this shrinks with the row instead, truncating in the middle (keeps both
                // ends of the name legible) with the full name in the tooltip below.
                Text(deviceChipLabel)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 7, weight: .semibold)).opacity(0.6)
            }
            .foregroundStyle(Brand.accent)
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(Brand.wash(), in: Capsule())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .layoutPriority(-1)
        .frame(maxWidth: 150, alignment: .trailing)
        .help(deviceChipLabel)
    }

    /// Drives the device picker straight off the route (no `@State` mirror, so there's
    /// no stale-sync echo): selecting a different device retargets immediately.
    private var deviceBinding: Binding<String> {
        Binding(
            get: { route.followsSystemDefault ? RouteConfig.systemDefaultUID : route.targetDevice.uid },
            set: { newUID in
                let current = route.followsSystemDefault ? RouteConfig.systemDefaultUID : route.targetDevice.uid
                guard newUID != current, !newUID.isEmpty else { return }
                do {
                    // Carry the secondary INTENT (not the resolved device) so retargeting the
                    // primary while the secondary is disconnected keeps the multi-output intent.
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
