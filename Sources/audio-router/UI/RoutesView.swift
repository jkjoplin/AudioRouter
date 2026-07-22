import SwiftUI
import AppKit

/// The full route editor: every active route with an app, an output-device picker,
/// a volume slider + meter, mute, and remove — plus an "Add app" flow.
struct RoutesView: View {
    @Environment(AppStore.self) private var store
    @State private var showingAddSheet = false

    private var routes: [AudioRouter.ActiveRoute] {
        store.router.routes
            .filter { matchesSearch($0.displayName, $0.bundleID) }
            .sorted { $0.displayName.lowercased() < $1.displayName.lowercased() }
    }

    private var suspendedRoutes: [AudioRouter.SuspendedRoute] {
        store.router.suspendedRoutes
            .filter { matchesSearch($0.displayName, $0.bundleID) }
            .sorted { $0.displayName.lowercased() < $1.displayName.lowercased() }
    }

    /// Live routes grouped by their target output device — the "what's going to each
    /// output" view. Each group is sorted by app name and the groups by device name. A
    /// follow-default route groups under the concrete device it currently resolves to (its
    /// row still shows the "System Default" label). The header device comes from the
    /// refreshed `store.devices` snapshot (so it carries current hardware volume) when
    /// present, falling back to the route's own `targetDevice`.
    private var groupedRoutes: [(device: AudioDeviceInfo, routes: [AudioRouter.ActiveRoute])] {
        Dictionary(grouping: routes) { $0.targetDevice.uid }
            .map { uid, group -> (device: AudioDeviceInfo, routes: [AudioRouter.ActiveRoute]) in
                let device = store.devices.first { $0.uid == uid } ?? group[0].targetDevice
                return (device, group.sorted { $0.displayName.lowercased() < $1.displayName.lowercased() })
            }
            .sorted { $0.device.name.lowercased() < $1.device.name.lowercased() }
    }

    @State private var searchText = ""

    /// Case-insensitive match against display name or bundle ID, used to filter both the
    /// live and disconnected lists once the search field is shown.
    private func matchesSearch(_ name: String, _ bundleID: String?) -> Bool {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return true }
        return name.lowercased().contains(q) || (bundleID?.lowercased().contains(q) ?? false)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PaneHeader(
                title: "Routes",
                subtitle: "Send each app's audio to the output device you choose."
            ) {
                Button {
                    store.refreshDevices()
                    showingAddSheet = true
                } label: {
                    Label("Add App", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            }

            Divider()

            // Issue #58: only worth the chrome once there's enough to search through —
            // counted off the unfiltered lists so the field doesn't disappear once it
            // narrows the results down to 5 or fewer. Also keep it while a search is active,
            // or hiding the field would strand a persisted `searchText` as an invisible
            // filter that silently truncates the list.
            if store.router.routes.count + store.router.suspendedRoutes.count > 5 || !searchText.isEmpty {
                searchField
            }

            if !store.permissions.audioCapture {
                SetupChecklist()
            }

            if let message = store.lastRouteError {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.octagon.fill").foregroundStyle(.red)
                    Text(message).font(.callout).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    Button {
                        store.clearRouteError()
                    } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.borderless)
                    .help("Dismiss")
                    .accessibilityLabel("Dismiss error")
                }
                .padding(.horizontal, 12).padding(.vertical, 10)
                .background(Brand.wash(.red, 0.12))
            }

            if let removed = store.lastRemovedRoute {
                HStack(spacing: 8) {
                    Image(systemName: "trash").foregroundStyle(.secondary)
                    Text("Removed “\(removed.displayName)”").font(.callout).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    Button("Undo") { store.undoRouteRemoval() }
                        .buttonStyle(.borderless)
                        .fontWeight(.semibold)
                    Button {
                        store.clearRemovedRoute()
                    } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.borderless)
                    .help("Dismiss")
                    .accessibilityLabel("Dismiss")
                }
                .padding(.horizontal, 12).padding(.vertical, 10)
                .background(Brand.wash())
            }

            if let saved = store.lastSavedRecording {
                HStack(spacing: 8) {
                    Image(systemName: "waveform.circle.fill").foregroundStyle(Brand.signal)
                    Text("Saved “\(saved.appName)” recording to Music/Audio Router Recordings")
                        .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                    Spacer(minLength: 0)
                    Button("Show in Finder") { store.revealRecording(saved.url) }
                        .buttonStyle(.borderless)
                        .fontWeight(.semibold)
                    Button {
                        store.clearSavedRecording()
                    } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.borderless)
                    .help("Dismiss")
                    .accessibilityLabel("Dismiss")
                }
                .padding(.horizontal, 12).padding(.vertical, 10)
                .background(Brand.wash(Brand.signal, 0.12))
            }

            if store.router.routes.isEmpty && store.router.suspendedRoutes.isEmpty {
                emptyState
            } else if routes.isEmpty && suspendedRoutes.isEmpty {
                noSearchResultsState
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 22) {
                        ForEach(Array(groupedRoutes.enumerated()), id: \.element.device.uid) { index, group in
                            DeviceSection(device: group.device, routes: group.routes, showsVolumeExplainer: index == 0)
                        }
                        if !suspendedRoutes.isEmpty {
                            DisconnectedSection(routes: suspendedRoutes)
                        }
                    }
                    .padding(20)
                }
            }
        }
        .sheet(isPresented: $showingAddSheet) {
            AddAppSheet()
                .environment(store)
                .tint(Brand.accent)
        }
    }

    /// When Screen & System Audio Recording isn't granted yet, the value-prop empty state
    /// (issue #48) is sequenced to point up at `SetupChecklist` instead of inviting a
    /// same-page "Add Your First App" that would just fail with a red banner.
    private var emptyState: some View {
        VStack(spacing: 16) {
            BrandBadge(size: 76)
            if store.permissions.audioCapture {
                VStack(spacing: 6) {
                    Text("No routes yet").font(.title2.weight(.semibold))
                    Text("Send one app to your USB speakers while everything else\nstays on the built-in output. Pick an app to begin.")
                        .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                Button { showingAddSheet = true } label: {
                    Label("Add Your First App", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            } else {
                VStack(spacing: 6) {
                    Text("Set up permissions first").font(.title2.weight(.semibold))
                    Text("Complete the checklist above, then come back here to add your first app.")
                        .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(40)
    }

    /// Filters `routes`/`suspendedRoutes` by app name or bundle ID (issue #58). Only shown
    /// once there are enough routes that finding one by eye stops being trivial.
    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Search routes", text: $searchText)
                .textFieldStyle(.plain)
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                }
                .buttonStyle(.borderless)
                .help("Clear search")
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(Brand.wash(), in: RoundedRectangle(cornerRadius: Brand.radiusControl, style: .continuous))
        .padding(.horizontal, 20).padding(.top, 14)
        .accessibilityLabel("Search routes")
    }

    /// Shown when a search narrows the (non-empty) route list down to nothing, so an
    /// active filter doesn't read as "no routes configured" (that's `emptyState`).
    private var noSearchResultsState: some View {
        VStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.largeTitle)
                .foregroundStyle(.tertiary)
            Text("No routes match \u{201C}\(searchText)\u{201D}").font(.headline)
            Button("Clear Search") { searchText = "" }
                .buttonStyle(.borderless)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(40)
    }
}

/// First-run setup path (issue #48): with `!store.permissions.audioCapture`, "Add App"
/// alone dead-ends in a failed-route banner with no context — the sidebar's
/// `PermissionsBadge` was the only ambient cue. Sequences the actual steps (grant →
/// relaunch → add an app) above the route list. Read-only against `store.permissions`;
/// the grant/relaunch actions are the same ones `PermissionsView` exposes, so the two
/// surfaces can't disagree about what "granted" means.
private struct SetupChecklist: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "checklist")
                    .foregroundStyle(Brand.accent)
                Text("Set up Audio Router").font(.subheadline.weight(.semibold))
                Spacer(minLength: 0)
                Button("View Permissions") { store.selectedMainPane = .permissions }
                    .buttonStyle(.borderless)
                    .font(.caption)
            }

            stepRow(number: 1,
                    title: "Grant Screen & System Audio Recording",
                    detail: "Audio Router needs this to capture an app's audio before it can re-route it.",
                    subLink: {
                        // macOS won't re-show its permission dialog once it's been answered, so
                        // "Grant…" silently no-ops in that state — mirror PermissionsView's
                        // fallback so the user can always reach the toggle in System Settings.
                        Button("Open System Settings") { store.openAudioCaptureSettings() }
                            .buttonStyle(.link).font(.caption).padding(.top, 2)
                    }) {
                Button(store.captureGrantOpensSettings ? "Open System Settings…" : "Grant…") {
                    store.requestAudioCapture()
                }
                .buttonStyle(.borderedProminent)
            }
            stepRow(number: 2,
                    title: "Quit & Reopen",
                    detail: "macOS only applies a fresh grant to a freshly launched app.") {
                Button("Quit & Reopen") { store.relaunch() }
                    .buttonStyle(.bordered)
            }
            stepRow(number: 3,
                    title: "Add your first app",
                    detail: "Once granted, use \u{201C}Add App\u{201D} above to pick what gets routed.") {
                EmptyView()
            }
        }
        .padding(14)
        .background(Brand.wash(), in: RoundedRectangle(cornerRadius: Brand.radiusCard, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Brand.radiusCard, style: .continuous)
                .strokeBorder(Brand.accent.opacity(0.22), lineWidth: 1)
        )
        .padding(.horizontal, 20).padding(.top, 14)
    }

    @ViewBuilder
    private func stepRow<Action: View, Sub: View>(number: Int, title: String, detail: String,
                                                   @ViewBuilder subLink: () -> Sub = { EmptyView() },
                                                   @ViewBuilder action: () -> Action) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text("\(number)")
                .font(.caption.weight(.bold))
                .foregroundStyle(.white)
                .frame(width: 20, height: 20)
                .background(Brand.accent, in: Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.medium))
                Text(detail).font(.caption).foregroundStyle(.secondary)
                subLink()
            }
            Spacer(minLength: 8)
            action()
        }
    }
}

/// One output device and every route currently sent to it: a device header (name, the
/// device's volume knob, and any bound hotkey modifier) above the route cards. Grouping is
/// presentation only — each route keeps its own device Picker for retargeting.
private struct DeviceSection: View {
    let device: AudioDeviceInfo
    let routes: [AudioRouter.ActiveRoute]
    /// Issue #47: the one-line explainer distinguishing device volume from the per-app
    /// route sliders only needs to appear once, under the first section.
    var showsVolumeExplainer: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            DeviceSectionHeader(device: device)
            if showsVolumeExplainer {
                Text("Route sliders control each app; this controls the speaker itself.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)
            }
            ForEach(routes) { route in
                RouteRow(route: route)
            }
        }
    }
}

/// A device section's header: the device name + transport glyph, an inline keyboard tag
/// when a volume-key hotkey targets this device, and a compact volume control. The control
/// drives the device's hardware volume when it exposes one, otherwise the per-device
/// software multiplier (the same hardware-first/software-fallback the hotkeys use).
private struct DeviceSectionHeader: View {
    @Environment(AppStore.self) private var store
    let device: AudioDeviceInfo

    /// Slider position, mirrored from the live device/software value and written back on a
    /// user drag. `syncing` guards the write `onChange` from firing on an external update
    /// (the same echo-suppression idiom the per-route volume slider uses).
    @State private var level: Float = 1
    @State private var syncing = false

    /// The hotkey binding (if any) whose volume keys drive this device.
    private var binding: HotkeyBinding? {
        store.hotkeyBindings.first { $0.deviceUID == device.uid }
    }

    /// Whether the header controls the device's hardware volume (settable device) or the
    /// per-device software multiplier (the hotkey fallback for devices with none).
    private var usesHardware: Bool { device.isVolumeSettable }

    /// The value the slider should currently show: hardware volume for a settable device,
    /// else the per-device software multiplier (read through the router so SwiftUI tracks it).
    private var currentLevel: Float {
        usesHardware ? (device.hardwareVolume ?? 1)
                     : store.router.deviceSoftwareVolume(forUID: device.uid)
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: deviceSymbol(for: device.transportType))
                .font(.callout)
                .foregroundStyle(Brand.accent)
                .frame(width: 18)
            Text(device.name)
                .font(.subheadline.weight(.semibold))
            if let binding { hotkeyTag(binding) }
            Spacer(minLength: 12)
            volumeControl
        }
        .padding(.horizontal, 4)
        .onAppear {
            // Arm the echo flag only when the assignment will actually fire onChange —
            // if the values already match, no echo arrives to clear it, and the armed
            // flag would swallow the user's first real adjustment.
            if abs(level - currentLevel) > 0.0001 { syncing = true; level = currentLevel }
        }
        .onChange(of: currentLevel) { _, newValue in
            if abs(newValue - level) > 0.0001 { syncing = true; level = newValue }
        }
        .onChange(of: level) { _, newValue in
            if syncing { syncing = false; return }   // echo of an external/optimistic update
            store.setDeviceVolume(uid: device.uid, to: newValue)
        }
    }

    /// A "Device volume" label + speaker glyph + slider + percent readout (issue #47 —
    /// previously the label existed only for VoiceOver, so this slider read as unlabeled
    /// next to the per-app route sliders). The help text explains hardware vs software
    /// behavior.
    private var volumeControl: some View {
        HStack(spacing: 8) {
            Text("Device volume")
                .font(.caption)
                .foregroundStyle(.secondary)
            Image(systemName: level == 0 ? "speaker.slash.fill"
                  : (level < 0.5 ? "speaker.wave.1.fill" : "speaker.wave.2.fill"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 16)
            Slider(value: $level, in: 0...1)
                .frame(width: 120)
                .accessibilityLabel("\(device.name) volume")
                .accessibilityValue("\(Int((level * 100).rounded()))%")
            Text("\(Int((level * 100).rounded()))%")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 40, alignment: .trailing)
        }
        .help(usesHardware
              ? "Hardware volume for \(device.name) — the device the bound volume keys turn."
              : "\(device.name) exposes no adjustable hardware volume, so this scales every route sent to it in software.")
    }

    /// Inline tag naming the modifier whose volume keys control this device, so the header
    /// ties the hotkey story to a visible knob.
    private func hotkeyTag(_ binding: HotkeyBinding) -> some View {
        HStack(spacing: 3) {
            Image(systemName: "keyboard")
            Text(binding.modifier.label)
        }
        .font(.caption2.weight(.medium))
        .foregroundStyle(Brand.accent)
        .padding(.horizontal, 7).padding(.vertical, 2)
        .background(Brand.wash(Brand.accent, 0.14), in: Capsule())
        .help("\(binding.modifier.label) + the volume keys control \(device.name)'s volume.")
        .accessibilityLabel("\(binding.modifier.label) volume keys control \(device.name)")
    }
}

/// The bottom group: routes whose output device is currently disconnected, kept visible
/// (dimmed, control-free) under a "Disconnected" header so they read as parked, not deleted.
private struct DisconnectedSection: View {
    let routes: [AudioRouter.SuspendedRoute]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(width: 18)
                Text("Disconnected")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 4)
            ForEach(routes) { route in
                SuspendedRouteRow(route: route)
            }
        }
    }
}

/// Shared header for the detail panes: title, subtitle, and an optional trailing
/// accessory (e.g. the "Add App" button).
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
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 22, weight: .bold))
                Text(subtitle).font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            accessory
        }
        .padding(20)
    }
}

/// One editable route card.
///
/// Issue #51 — progressive disclosure. The row packed ~14 equal-weight controls inline,
/// which read as overwhelming for a first-time user. The card now has two tiers:
/// - **Collapsed (always visible)**: app identity, the primary device picker, mute,
///   play/pause (when the app supports it), the volume slider + meter, and the status
///   badges (activity, duck, and — new here — compact indicators for any *active*
///   advanced state, so boost/tuning/secondary-output/recording are never silently
///   hidden just because the disclosure is closed).
/// - **Expanded (behind the chevron, `expanded` @State)**: the "Allow 200%" boost
///   checkbox, the Balance & EQ button, the secondary-output picker, and the record
///   control — the controls a power user reaches for occasionally, not every row read.
/// `expanded` is plain per-row `@State`; SwiftUI keys row identity off the `ForEach`'s
/// `id` (the route's `Identifiable` conformance), so list reuse doesn't bleed the
/// expanded/collapsed flag between different routes.
private struct RouteRow: View {
    @Environment(AppStore.self) private var store
    let route: AudioRouter.ActiveRoute

    @State private var volume: Float = 1.0
    @State private var deviceUID: String = ""
    @State private var hovering = false
    @State private var showingTuning = false
    /// Whether the advanced-controls disclosure (boost / tuning / secondary output /
    /// record) is open for this row. Starts collapsed for every route.
    @State private var expanded = false
    /// True while we mirror an external value into `volume`, so the live-write
    /// onChange skips the echo and only user gestures reach the engine.
    @State private var syncing = false

    /// Whether this route applies any hidden processing (off-center balance or an engaged
    /// EQ), surfaced as a row badge so the effect isn't invisible — the same idiom as the
    /// duck/mute badges.
    private var hasTuning: Bool { abs(route.balance) > 0.001 || route.eqEnabled }

    /// Mute is a first-class route flag (see `AudioRouter.setMuted`), distinct from a
    /// 0% slider — so muting keeps the slider value and unmuting restores it exactly.
    private var isMuted: Bool { route.isMuted }

    /// The mute button's tooltip (issue #55). For the same apps that get a Play/Pause
    /// button (`MediaControl.canControlPlayback`), mute is just mute. For everything
    /// else — the vast majority, since macOS has no general per-app transport API —
    /// mute is explained as the *only* available control, so it doesn't read as a
    /// missing Play/Pause. Keyed off the same `MediaControl` gate the button above uses
    /// so the two surfaces can't disagree.
    private var muteHelp: String {
        if isMuted { return "Unmute" }
        return MediaControl.canControlPlayback(bundleID: route.bundleID)
            ? "Mute"
            : "This app can't be paused from outside; mute silences the route."
    }

    /// The picker token representing this route's *current* target: the "System Default"
    /// sentinel when it follows the default, else the concrete device UID. Used to seed
    /// the picker and to detect a real (user-driven) change, so re-resolving the default
    /// under a follow route doesn't read as a retarget.
    private var currentSelectionToken: String {
        route.followsSystemDefault ? RouteConfig.systemDefaultUID : route.targetDevice.uid
    }

    /// Whether this route is currently recording (issue #28).
    private var isRecording: Bool { store.isRecording(route) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            essentialControls
            if expanded {
                advancedControls
            }
        }
        .brandCard(hovering: hovering)
        .onHover { hovering = $0 }
        .onAppear {
            if route.volume != volume { syncing = true }
            volume = route.volume
            deviceUID = currentSelectionToken
        }
        .onChange(of: route.volume) { _, newValue in
            if abs(newValue - volume) > 0.0001 { syncing = true; volume = newValue }
        }
        .onChange(of: volume) { _, newValue in
            if syncing { syncing = false; return }   // echo of an external/programmatic set
            store.router.setVolume(for: route.appIdentifier, to: newValue, persist: false)
        }
    }

    /// Identity + status badges + the primary device picker + the disclosure toggle.
    /// Always visible. Badges include the compact "active but collapsed" indicators
    /// (boost/secondary/recording) so an engaged advanced control is never invisible
    /// just because the disclosure is closed.
    private var header: some View {
        HStack(spacing: 12) {
            iconTile
            VStack(alignment: .leading, spacing: 2) {
                Text(route.displayName).font(.headline)
                // Bundle ID as a subtitle, but only when it adds info — skip it when
                // the title is itself the bundle ID (unresolvable app) to avoid a dupe.
                if let bundle = route.bundleID, bundle != route.displayName {
                    Text(bundle).font(.caption).foregroundStyle(.tertiary).lineLimit(1)
                }
            }
            if route.isDucked { duckedBadge }
            if hasTuning { tuningBadge }
            if route.allowBoost { boostBadge }
            secondaryBadge
            activityBadge
            recordingBadge
            Spacer(minLength: 8)
            if deviceSoftwareVolume < 1.0 { deviceVolumeChip }
            outputPicker
            disclosureButton
            removeButton
        }
    }

    /// Mute, play/pause, the volume slider + meter, and the percent readout — the
    /// controls every route needs on every glance, kept out of the disclosure.
    private var essentialControls: some View {
        HStack(spacing: 12) {
            if MediaControl.canControlPlayback(bundleID: route.bundleID) {
                Button { store.togglePlayback(for: route) } label: {
                    Image(systemName: "playpause.fill")
                        .foregroundStyle(.secondary)
                        .frame(width: 18)
                }
                .buttonStyle(.borderless)
                .help("Play or pause \(MediaControl.playerName(bundleID: route.bundleID) ?? route.displayName)")
                .accessibilityLabel("Play or pause \(route.displayName)")
            }

            Button { store.router.setMuted(for: route.appIdentifier, to: !isMuted) } label: {
                Image(systemName: isMuted ? "speaker.slash.fill" : "speaker.fill")
                    .foregroundStyle(isMuted ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                    .frame(width: 18)
            }
            .buttonStyle(.borderless)
            .help(muteHelp)
            .accessibilityLabel(isMuted ? "Unmute \(route.displayName)" : "Mute \(route.displayName)")

            // Slider and live meter share a column so both align to the same
            // left/right edges, framed by the speaker button and % readout.
            // The slider tops out at 100% unless this app has boost enabled.
            VStack(spacing: 8) {
                Slider(value: $volume, in: 0...(route.allowBoost ? Float(2) : Float(1))) { editing in
                    if !editing { store.router.setVolume(for: route.appIdentifier, to: volume, persist: true) }
                }
                .help("Lowering volume is lossless-clean; boosting above 100% can clip loud tracks.")
                .accessibilityLabel("\(route.displayName) volume")
                .accessibilityValue("\(Int((volume * 100).rounded()))%")
                MeterBar(engine: route.engine, height: 3)
            }
            .opacity(isMuted ? 0.45 : (route.isDucked ? 0.7 : 1))

            Text("\(Int((volume * 100).rounded()))%")
                .font(.callout.monospacedDigit().weight(.medium))
                .foregroundStyle(volume > 1.0 ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                .frame(width: 48, alignment: .trailing)
        }
    }

    /// Behind the disclosure chevron (issue #51): Balance & EQ, the secondary-output
    /// picker, the full record control, and the "Allow 200%" boost checkbox. All four
    /// still function exactly as before — only their default visibility moved.
    private var advancedControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            Divider()
            HStack(spacing: 16) {
                tuningButton
                secondaryPicker
                Spacer(minLength: 8)
                recordControl
            }
            Toggle(isOn: Binding(
                get: { route.allowBoost },
                set: { store.router.setBoostAllowed(for: route.appIdentifier, $0) }
            )) {
                Text("Allow 200%")
            }
            .toggleStyle(.checkbox)
            .help("Let this app exceed 100%, up to 200%. Boosting above 100% can clip loud audio.")
            .fixedSize()
        }
    }

    /// Toggles the advanced-controls disclosure. Chevron rotates to point down when open;
    /// tinted accent while open so the row visibly reflects its own state.
    private var disclosureButton: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.15)) { expanded.toggle() }
        } label: {
            Image(systemName: "chevron.right")
                .rotationEffect(.degrees(expanded ? 90 : 0))
                .foregroundStyle(expanded ? AnyShapeStyle(Brand.accent) : AnyShapeStyle(.secondary))
                .frame(width: 14)
        }
        .buttonStyle(.borderless)
        .help(expanded ? "Hide advanced controls" : "Show advanced controls: boost, balance & EQ, second output, recording")
        .accessibilityLabel(expanded ? "Hide advanced controls for \(route.displayName)" : "Show advanced controls for \(route.displayName)")
    }

    /// The record / stop toggle. Red while recording, with a live elapsed-time readout beside
    /// it. Capture is post-EQ / pre-gain, so EQ and balance are baked into the file but the
    /// volume slider, mute, and duck are not — spelled out in the help text so a
    /// muted-but-recording route isn't a surprise, and the destination folder is named.
    @ViewBuilder
    private var recordControl: some View {
        HStack(spacing: 6) {
            Button { store.toggleRecording(route) } label: {
                HStack(spacing: 4) {
                    Image(systemName: isRecording ? "stop.circle.fill" : "record.circle")
                        .foregroundStyle(isRecording ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                    // A visible "Record" label while idle so the control isn't an
                    // easy-to-miss bare glyph (issue #49). While recording, the label is
                    // dropped in favour of the live elapsed readout beside it.
                    if !isRecording {
                        Text("Record").font(.caption)
                    }
                }
            }
            .buttonStyle(.borderless)
            .help(isRecording
                  ? "Stop recording and save the file to Music/Audio Router Recordings."
                  : "Record this app's audio to a 32-bit float CAF in Music/Audio Router Recordings. EQ and balance are captured; the volume slider, mute, and ducking are not.")
            .accessibilityLabel(isRecording ? "Stop recording \(route.displayName)" : "Record \(route.displayName)")

            if let info = store.router.activeRecordings[route.appIdentifier] {
                // Tick the elapsed readout once a second off the recording's start time.
                TimelineView(.periodic(from: info.startedAt, by: 1)) { context in
                    Text(Self.elapsed(from: info.startedAt, to: context.date))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.red)
                }
                .accessibilityLabel("Recording time")

                // The writer fell behind the RT producer and had to drop frames (disk too slow),
                // so the file has gaps. Flag it rather than let the capture look clean.
                if info.droppedFrames > 0 {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .help("\(info.droppedFrames) frames dropped — disk too slow")
                        .accessibilityLabel("Warning: \(info.droppedFrames) frames dropped, disk too slow")
                }
            }
        }
    }

    /// `M:SS` (or `H:MM:SS` past an hour) elapsed between two dates.
    private static func elapsed(from start: Date, to now: Date) -> String {
        let total = max(0, Int(now.timeIntervalSince(start)))
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    /// Splits the old single "Waiting to play" badge (issue #45) into the two states it was
    /// conflating: the app isn't open yet vs. the app is open but not currently producing
    /// audio (e.g. paused). Neither trigger reads `engine.currentLevel` — see
    /// `AppStore.isAppProducingAudio`.
    @ViewBuilder
    private var activityBadge: some View {
        if store.isRouteCaptureDead(route) {
            // The app is playing but the tap is capturing nothing (issue #62) — supersedes the
            // reassuring "Silent" badge, which would otherwise mislead about a dead route.
            noSignalBadge
        } else if !store.isAppRunning(route) {
            notOpenBadge
        } else if !store.isAppProducingAudio(route) {
            silentBadge
        }
    }

    /// Shown when the route is producing audio yet the engine captures only silence — the known
    /// Bluetooth-format-renegotiation dead-route case (issue #62). Warning-coloured because,
    /// unlike "Silent", it is not self-healing on its own: the router attempts one automatic
    /// rebuild, and if that doesn't clear it the badge stays and remove/re-add is the fix.
    private var noSignalBadge: some View {
        HStack(spacing: 4) {
            Image(systemName: "waveform.slash")
            Text("No signal")
        }
        .font(.caption2.weight(.medium))
        .foregroundStyle(.orange)
        .padding(.horizontal, 7).padding(.vertical, 2)
        .background(Brand.wash(.orange, 0.14), in: Capsule())
        .help("This app is playing but the route is capturing nothing — usually a Bluetooth audio-format change. An automatic rebuild was attempted; if the badge stays, remove and re-add the route.")
    }

    private var notOpenBadge: some View {
        HStack(spacing: 4) {
            Image(systemName: "moon.zzz")
            Text("App not open")
        }
        .font(.caption2.weight(.medium))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 7).padding(.vertical, 2)
        .background(Brand.wash(.secondary, 0.12), in: Capsule())
        .help("The app isn't running yet. The route activates when it launches and plays audio.")
    }

    private var silentBadge: some View {
        HStack(spacing: 4) {
            Image(systemName: "pause.circle")
            Text("Silent")
        }
        .font(.caption2.weight(.medium))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 7).padding(.vertical, 2)
        .background(Brand.wash(.secondary, 0.12), in: Capsule())
        .help("The app is running but isn't producing audio right now. This route resumes automatically once it plays.")
    }

    /// Badge shown while the focus flow has transiently lowered this route to make
    /// room for a call. Distinct from mute (still audible), so the row doesn't read
    /// as broken.
    private var duckedBadge: some View {
        HStack(spacing: 4) {
            Image(systemName: "speaker.wave.1.fill")
            Text("Ducked")
        }
        .font(.caption2.weight(.medium))
        .foregroundStyle(Brand.accent)
        .padding(.horizontal, 7).padding(.vertical, 2)
        .background(Brand.wash(Brand.accent, 0.14), in: Capsule())
        .help("Temporarily lowered to make room for a call. Restores automatically when the call ends.")
    }

    /// Badge shown when "Allow 200%" is on — the boost checkbox itself lives behind the
    /// disclosure (issue #51), so this is the collapsed-card proof that the ceiling is
    /// raised, independent of whether the slider is currently above 100%.
    private var boostBadge: some View {
        HStack(spacing: 4) {
            Image(systemName: "arrow.up.circle")
            Text("Boost")
        }
        .font(.caption2.weight(.medium))
        .foregroundStyle(Brand.accent)
        .padding(.horizontal, 7).padding(.vertical, 2)
        .background(Brand.wash(Brand.accent, 0.14), in: Capsule())
        .help("This route can exceed 100%, up to 200%. Adjust in the advanced controls.")
    }

    /// Badge naming the second output device when one is set, so a multi-output route stays
    /// visible on the collapsed card even though the picker that manages it lives behind the
    /// disclosure (issue #51). Orange (matching the picker's own disconnected styling) when
    /// the secondary is currently unreachable.
    @ViewBuilder
    private var secondaryBadge: some View {
        if let intentUID = route.secondaryIntentUID {
            let isConnected = route.secondaryDevice != nil
            let name = route.secondaryDevice?.name ?? route.secondaryIntentName ?? intentUID
            HStack(spacing: 4) {
                Image(systemName: "rectangle.on.rectangle")
                Text(name).lineLimit(1)
            }
            .font(.caption2.weight(.medium))
            .foregroundStyle(isConnected ? AnyShapeStyle(Brand.accent) : AnyShapeStyle(.orange))
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(Brand.wash(isConnected ? Brand.accent : .orange, 0.14), in: Capsule())
            .help(isConnected
                  ? "Also playing on \(name). Manage in the advanced controls."
                  : "Second output \(name) is disconnected; it re-attaches when reconnected.")
        }
    }

    /// Compact recording control shown on the collapsed card while recording (icon + live
    /// elapsed), so an active capture is both visible AND stoppable without expanding the
    /// disclosure — where the full Record/Stop button lives — which pane-switching resets
    /// (issue #51). It's a Stop button (`stop.fill`) reusing the same `toggleRecording`
    /// stop/finalize path (incl. its saved-file banner) as `recordControl`.
    @ViewBuilder
    private var recordingBadge: some View {
        if let info = store.router.activeRecordings[route.appIdentifier] {
            Button { store.toggleRecording(route) } label: {
                HStack(spacing: 4) {
                    Image(systemName: "stop.fill")
                    TimelineView(.periodic(from: info.startedAt, by: 1)) { context in
                        Text(Self.elapsed(from: info.startedAt, to: context.date))
                    }
                    if info.droppedFrames > 0 {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .help("\(info.droppedFrames) frames dropped — disk too slow")
                    }
                }
                .font(.caption2.weight(.medium).monospacedDigit())
                .foregroundStyle(.red)
                .padding(.horizontal, 7).padding(.vertical, 2)
                .background(Brand.wash(.red, 0.12), in: Capsule())
            }
            .buttonStyle(.borderless)
            .help("Stop recording and save the file to Music/Audio Router Recordings.")
            .accessibilityLabel("Stop recording \(route.displayName)")
        }
    }

    /// The per-device software-volume multiplier (the hotkey fallback for devices with
    /// no settable hardware volume). Read through the router so SwiftUI tracks changes.
    private var deviceSoftwareVolume: Float {
        store.router.deviceSoftwareVolume(forUID: route.targetDevice.uid)
    }

    /// Surfaces a per-device software volume below 100% — otherwise it silently scales
    /// this route's output under a slider that still reads its own value.
    private var deviceVolumeChip: some View {
        Text("Device \(Int((deviceSoftwareVolume * 100).rounded()))%")
            .font(.caption2.monospacedDigit().weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(Brand.wash(.secondary, 0.12), in: Capsule())
            .help("This output device's volume is lowered by the volume-key hotkeys, so it scales every route sent to it on top of the slider above.")
    }

    private var iconTile: some View {
        AppIcon(bundleID: route.bundleID, name: route.displayName, size: 30)
            .padding(7)
            .background(Brand.wash(.primary, 0.05),
                        in: RoundedRectangle(cornerRadius: Brand.radiusControl, style: .continuous))
    }

    private var removeButton: some View {
        Button(role: .destructive) {
            store.removeRoute(route)
        } label: {
            Image(systemName: "trash")
        }
        .buttonStyle(.borderless)
        .help("Remove route")
        .accessibilityLabel("Remove route for \(route.displayName)")
    }

    /// Opens the balance + EQ editor. Tinted when any tuning is active so the entry point
    /// itself reflects that the route is being shaped. Lives in the advanced-controls
    /// disclosure (issue #51), which has room for a text label alongside the glyph — the
    /// collapsed card instead shows `tuningBadge` when tuning is active.
    private var tuningButton: some View {
        Button { showingTuning = true } label: {
            HStack(spacing: 6) {
                // "tuningfork" — distinct from the "slider.horizontal.3" glyph the menu bar's
                // "Open Audio Router" row uses (issue #58a, duplicate-symbol cleanup).
                Image(systemName: "tuningfork")
                Text("Balance & EQ").font(.caption)
            }
            .foregroundStyle(hasTuning ? AnyShapeStyle(Brand.accent) : AnyShapeStyle(.secondary))
        }
        .buttonStyle(.borderless)
        .help("Balance & EQ")
        .accessibilityLabel("Balance and equalizer for \(route.displayName)")
        .popover(isPresented: $showingTuning, arrowEdge: .bottom) {
            RouteTuningPopover(route: route)
                .environment(store)
                .tint(Brand.accent)
        }
    }

    /// Badge shown when balance is off-center or the EQ is engaged, so hidden processing is
    /// visible on the row (consistent with the duck/mute badges).
    private var tuningBadge: some View {
        HStack(spacing: 4) {
            Image(systemName: "tuningfork")
            Text(route.eqEnabled && abs(route.balance) > 0.001 ? "EQ · Pan"
                 : (route.eqEnabled ? "EQ" : "Pan"))
        }
        .font(.caption2.weight(.medium))
        .foregroundStyle(Brand.accent)
        .padding(.horizontal, 7).padding(.vertical, 2)
        .background(Brand.wash(Brand.accent, 0.14), in: Capsule())
        .help("This route has custom balance and/or EQ. Open the sliders control to adjust.")
    }

    private var outputPicker: some View {
        HStack(spacing: 6) {
            Image(systemName: route.followsSystemDefault
                  ? "circle.dotted" : deviceSymbol(for: route.targetDevice.transportType))
                .font(.caption).foregroundStyle(Brand.accent)
            Picker("", selection: $deviceUID) {
                // "Follow the system default": the route rides wherever the OS sends
                // sound. When active, the collapsed picker names the resolved device too.
                Text(route.followsSystemDefault
                     ? "System Default · \(route.targetDevice.name)" : "System Default")
                    .tag(RouteConfig.systemDefaultUID)
                Divider()
                ForEach(store.devices, id: \.uid) { device in
                    Text(device.name).tag(device.uid)
                }
            }
            .labelsHidden()
            .frame(width: 168)
        }
        .onChange(of: deviceUID) { _, newUID in
            guard newUID != currentSelectionToken, !newUID.isEmpty else { return }
            do {
                // Carry the secondary INTENT (not the resolved device) so retargeting the primary
                // while the secondary is disconnected doesn't silently drop the multi-output intent.
                _ = try store.router.addRoute(appIdentifier: route.appIdentifier, deviceUIDOrName: newUID,
                                              secondaryDeviceUIDOrName: route.secondaryIntentUID,
                                              volume: volume, allowBoost: route.allowBoost, muted: route.isMuted)
            } catch {
                store.reportRouteError(AppStore.routeErrorMessage(error))
                deviceUID = currentSelectionToken // revert the picker; the retarget didn't take
            }
        }
    }

    /// The optional SECOND output device (multi-output route, issue #27): a compact menu of the
    /// other output devices plus "None". Selecting one keeps the primary and adds/removes the
    /// fan-out via `addRoute`'s retarget path (so volume/boost/mute/tuning carry over). Its
    /// label names the secondary when set, so the row reads as the "Speakers + AirPods" pair.
    /// Issue #51: the affordance used to be a bare `plus.circle` glyph when unset, discoverable
    /// only via hover `.help` — now it carries a visible "Also play on…" text label, matching
    /// `tuningButton`'s move into the (now roomier) advanced-controls disclosure.
    private var secondaryPicker: some View {
        // Drive the menu off the persisted INTENT, not the resolved device, so a disconnected
        // secondary still shows (checkmarked, labelled "(disconnected)") instead of reading as
        // "None" — otherwise reopening the menu would look like the second output was dropped.
        let intentUID = route.secondaryIntentUID
        let isConnected = route.secondaryDevice != nil
        let intentName = route.secondaryDevice?.name ?? route.secondaryIntentName ?? intentUID
        return Menu {
            Picker("Second output", selection: Binding(
                get: { intentUID ?? "" },
                set: { newUID in setSecondary(newUID.isEmpty ? nil : newUID) }
            )) {
                Text("None").tag("")
                Divider()
                // A device can't be both the primary and the secondary, so exclude the primary.
                ForEach(store.devices.filter { $0.uid != route.targetDevice.uid }, id: \.uid) { device in
                    Text(device.name).tag(device.uid)
                }
                // A disconnected secondary isn't in `store.devices`, so surface a tagged row for
                // it — keeping it selected/removable rather than silently falling back to "None".
                if let intentUID, !isConnected {
                    Text("\(intentName ?? intentUID) (disconnected)").tag(intentUID)
                }
            }
            .pickerStyle(.inline) // checkmark on the current secondary (or None)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: intentUID == nil ? "plus.circle" : "plus.circle.fill")
                    .font(.caption)
                Text(intentUID == nil ? "Also play on…"
                     : (isConnected ? "Also on \(intentName ?? "")" : "Also on \(intentName ?? "") (disconnected)"))
                    .font(.caption).lineLimit(1)
            }
            .foregroundStyle(intentUID == nil ? AnyShapeStyle(.secondary)
                             : (isConnected ? AnyShapeStyle(Brand.accent) : AnyShapeStyle(.orange)))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(intentUID == nil
              ? "Also play this app on a second output device (e.g. speakers + AirPods)."
              : (isConnected
                 ? "Also playing on \(intentName ?? "the second device"). Choose None to stop."
                 : "Second output \(intentName ?? "device") is disconnected; it re-attaches when reconnected. Choose None to remove."))
        .accessibilityLabel("Second output device for \(route.displayName)")
    }

    /// Adds, changes, or clears the route's second output device, preserving the primary
    /// target and every per-app setting through `addRoute`'s retarget path.
    private func setSecondary(_ uid: String?) {
        do {
            _ = try store.router.addRoute(appIdentifier: route.appIdentifier,
                                          deviceUIDOrName: currentSelectionToken,
                                          secondaryDeviceUIDOrName: uid,
                                          volume: volume, allowBoost: route.allowBoost, muted: route.isMuted)
        } catch {
            store.reportRouteError(AppStore.routeErrorMessage(error))
        }
    }
}

/// A configured route whose output device is currently disconnected. Dimmed and
/// control-free (there is no live engine); it rebuilds automatically when the device
/// returns, and can be removed outright. See `AudioRouter.suspendedRoutes`.
private struct SuspendedRouteRow: View {
    @Environment(AppStore.self) private var store
    let route: AudioRouter.SuspendedRoute
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 12) {
            AppIcon(bundleID: route.bundleID, name: route.displayName, size: 30)
                .padding(7)
                .background(Brand.wash(.primary, 0.05),
                            in: RoundedRectangle(cornerRadius: Brand.radiusControl, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(route.displayName).font(.headline)
                Text(route.deviceName).font(.caption).foregroundStyle(.tertiary).lineLimit(1)
            }
            disconnectedBadge
            Spacer(minLength: 8)
            Button(role: .destructive) {
                store.router.removeSuspendedRoute(id: route.id)
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .help("Remove route")
            .accessibilityLabel("Remove route for \(route.displayName)")
        }
        .opacity(0.55)
        .brandCard(hovering: hovering)
        .onHover { hovering = $0 }
    }

    private var disconnectedBadge: some View {
        HStack(spacing: 4) {
            Image(systemName: "exclamationmark.triangle.fill")
            Text("Device disconnected")
        }
        .font(.caption2.weight(.medium))
        .foregroundStyle(.orange)
        .padding(.horizontal, 7).padding(.vertical, 2)
        .background(Brand.wash(.orange, 0.14), in: Capsule())
        .help("This route's output device isn't connected. It resumes automatically when the device is plugged back in.")
    }
}

/// The balance + 3-band-EQ editor for one route, shown in a popover. Mirrors the route's
/// current values into local `@State`, writes live (`persist: false`) while a slider is
/// dragged, and commits (`persist: true`) on release — the same live-drag/commit split the
/// volume slider uses. Balance snaps to center within ±0.05; each EQ band snaps to flat
/// within ±0.5 dB.
private struct RouteTuningPopover: View {
    @Environment(AppStore.self) private var store
    let route: AudioRouter.ActiveRoute

    @State private var balance: Float = 0
    @State private var eqEnabled = false
    @State private var eqLow: Float = 0
    @State private var eqMid: Float = 0
    @State private var eqHigh: Float = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Balance & EQ").font(.headline)
                Spacer()
                Button("Reset") { reset() }
                    .buttonStyle(.borderless)
                    .help("Center the balance and flatten the EQ")
                    .accessibilityLabel("Reset balance and EQ for \(route.displayName)")
            }

            // Balance
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Balance").font(.subheadline.weight(.medium))
                    Spacer()
                    Text(balanceLabel).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                HStack(spacing: 8) {
                    Text("L").font(.caption).foregroundStyle(.secondary)
                    Slider(value: $balance, in: -1...1) { editing in
                        if !editing {
                            balance = snappedBalance(balance)
                            store.router.setBalance(for: route.appIdentifier, to: balance, persist: true)
                        }
                    }
                    .accessibilityLabel("Stereo balance for \(route.displayName)")
                    .accessibilityValue(balanceLabel)
                    Text("R").font(.caption).foregroundStyle(.secondary)
                }
                .onChange(of: balance) { _, v in
                    store.router.setBalance(for: route.appIdentifier, to: snappedBalance(v), persist: false)
                }
            }

            Divider()

            // EQ
            VStack(alignment: .leading, spacing: 10) {
                Toggle(isOn: $eqEnabled) {
                    Text("Equalizer").font(.subheadline.weight(.medium))
                }
                .toggleStyle(.switch)
                .onChange(of: eqEnabled) { _, _ in applyEQ(persist: true) }
                .accessibilityLabel("Enable equalizer for \(route.displayName)")

                // Hz match RouteEngine's fixed band frequencies (low shelf/mid peak/high
                // shelf @ 250/1000/4000 Hz, `RouteEngine.setEQ`) — issue #58b.
                bandRow("Low · 250 Hz", $eqLow)
                bandRow("Mid · 1 kHz", $eqMid)
                bandRow("High · 4 kHz", $eqHigh)
            }
            .opacity(eqEnabled ? 1 : 0.55)
        }
        .padding(16)
        .frame(width: 320)
        .onAppear {
            balance = route.balance
            eqEnabled = route.eqEnabled
            eqLow = route.eqLow; eqMid = route.eqMid; eqHigh = route.eqHigh
        }
    }

    /// One EQ band: a labeled −12…+12 dB slider with a live readout. Half-dB step so the
    /// track lands on clean values; commits on release, writes live while dragging.
    @ViewBuilder
    private func bandRow(_ label: String, _ value: Binding<Float>) -> some View {
        HStack(spacing: 8) {
            Text(label).font(.caption).frame(width: 68, alignment: .leading)
            Slider(value: value, in: -12...12, step: 0.5) { editing in
                if !editing { applyEQ(persist: true) }
            }
            .disabled(!eqEnabled)
            .accessibilityLabel("\(label) gain for \(route.displayName)")
            .accessibilityValue("\(Int(value.wrappedValue.rounded())) decibels")
            Text(String(format: "%+.1f dB", value.wrappedValue))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 52, alignment: .trailing)
        }
        .onChange(of: value.wrappedValue) { _, _ in applyEQ(persist: false) }
    }

    private var balanceLabel: String {
        let snapped = snappedBalance(balance)
        if snapped == 0 { return "Center" }
        let pct = Int((abs(snapped) * 100).rounded())
        return snapped < 0 ? "Left \(pct)%" : "Right \(pct)%"
    }

    private func snappedBalance(_ v: Float) -> Float { abs(v) < 0.05 ? 0 : v }
    private func snappedBand(_ v: Float) -> Float { abs(v) < 0.5 ? 0 : v }

    /// Pushes the current EQ state to the router (snapping each band to flat near 0).
    private func applyEQ(persist: Bool) {
        store.router.setEQ(for: route.appIdentifier, enabled: eqEnabled,
                           low: snappedBand(eqLow), mid: snappedBand(eqMid), high: snappedBand(eqHigh),
                           persist: persist)
    }

    private func reset() {
        balance = 0; eqEnabled = false; eqLow = 0; eqMid = 0; eqHigh = 0
        store.router.setBalance(for: route.appIdentifier, to: 0, persist: true)
        store.router.setEQ(for: route.appIdentifier, enabled: false, low: 0, mid: 0, high: 0, persist: true)
    }
}
