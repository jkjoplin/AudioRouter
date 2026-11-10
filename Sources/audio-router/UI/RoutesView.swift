import SwiftUI
import AppKit

/// The Mixer: a live signal-flow map, then one bus card per output device holding a
/// channel strip for every app routed to it. Outcomes (errors, undo, saved recordings)
/// float as toasts at the bottom instead of pushing the content around.
struct RoutesView: View {
    @Environment(AppStore.self) private var store
    @State private var showingAddSheet = false
    @State private var searchText = ""
    /// The strip most recently picked from the signal-flow map; it flashes briefly.
    @State private var highlighted: String?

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

    /// Live routes grouped by their target output. A follow-default route groups under
    /// the device it resolves to now (its strip still says "System Default"). The header
    /// device comes from the refreshed `store.devices` snapshot, which carries volume.
    private var groupedRoutes: [(device: AudioDeviceInfo, routes: [AudioRouter.ActiveRoute])] {
        Dictionary(grouping: routes) { $0.targetDevice.uid }
            .map { uid, group -> (device: AudioDeviceInfo, routes: [AudioRouter.ActiveRoute]) in
                let device = store.devices.first { $0.uid == uid } ?? group[0].targetDevice
                return (device, group.sorted { $0.displayName.lowercased() < $1.displayName.lowercased() })
            }
            .sorted { $0.device.name.lowercased() < $1.device.name.lowercased() }
    }

    private func matchesSearch(_ name: String, _ bundleID: String?) -> Bool {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return true }
        return name.lowercased().contains(q) || (bundleID?.lowercased().contains(q) ?? false)
    }

    private var summary: String {
        let all = store.router.routes
        guard !all.isEmpty else { return "Send any app's audio to the output you choose." }
        let outputs = Set(all.map(\.targetDevice.uid)).count
        let playing = all.filter { store.isAppProducingAudio($0) }.count
        var text = "\(all.count) app\(all.count == 1 ? "" : "s") → \(outputs) output\(outputs == 1 ? "" : "s")"
        if playing > 0 { text += " · \(playing) playing" }
        if !store.router.suspendedRoutes.isEmpty { text += " · \(store.router.suspendedRoutes.count) waiting" }
        return text
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PaneHeader(title: "Mixer", subtitle: summary) {
                // Issue #58: the field only earns its chrome once there's a list to search,
                // and stays while a search is active so it can't strand an invisible filter.
                if store.router.routes.count + store.router.suspendedRoutes.count > 5 || !searchText.isEmpty {
                    searchField
                }
                Button {
                    store.refreshDevices()
                    showingAddSheet = true
                } label: {
                    Label("Add App", systemImage: "plus")
                        .fontWeight(.semibold)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut("n", modifiers: .command)
            }

            if !store.permissions.audioCapture {
                SetupChecklist()
            }

            if store.router.routes.isEmpty && store.router.suspendedRoutes.isEmpty {
                emptyState
            } else if routes.isEmpty && suspendedRoutes.isEmpty {
                noSearchResultsState
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            if !routes.isEmpty && searchText.isEmpty {
                                SignalFlowView(routes: routes) { id in
                                    withAnimation(.snappy) { proxy.scrollTo(id, anchor: .center) }
                                    flash(id)
                                }
                            }
                            ForEach(groupedRoutes, id: \.device.uid) { group in
                                BusCard(device: group.device, routes: group.routes, highlighted: highlighted)
                            }
                            if !suspendedRoutes.isEmpty {
                                DisconnectedCard(routes: suspendedRoutes)
                            }
                        }
                        .padding(.horizontal, 24)
                        .padding(.top, 4)
                        .padding(.bottom, 96)
                    }
                }
            }
        }
        .overlay(alignment: .bottom) { toasts }
        .animation(.snappy, value: store.lastRouteError)
        .animation(.snappy, value: store.lastRemovedRoute?.displayName)
        .animation(.snappy, value: store.lastSavedRecording?.url)
        .sheet(isPresented: $showingAddSheet) {
            AddAppSheet()
                .environment(store)
                .tint(Brand.accent)
        }
    }

    private func flash(_ id: String) {
        highlighted = id
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
            if highlighted == id { withAnimation(.easeOut(duration: 0.4)) { highlighted = nil } }
        }
    }

    @ViewBuilder
    private var toasts: some View {
        VStack(spacing: 8) {
            if let message = store.lastRouteError {
                Toast(symbol: "exclamationmark.octagon.fill", text: message, tint: .red,
                      onDismiss: { store.clearRouteError() })
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if let removed = store.lastRemovedRoute {
                Toast(symbol: "trash", text: "Removed “\(removed.displayName)”", tint: .secondary,
                      onDismiss: { store.clearRemovedRoute() }) {
                    Button("Undo") { store.undoRouteRemoval() }
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if let saved = store.lastSavedRecording {
                Toast(symbol: "waveform.circle.fill", text: "Saved the “\(saved.appName)” recording to Music › Audio Router Recordings",
                      tint: Brand.signal, onDismiss: { store.clearSavedRecording() }) {
                    Button("Show in Finder") { store.revealRecording(saved.url) }
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .frame(maxWidth: 560)
        .padding(.horizontal, 24)
        .padding(.bottom, 18)
    }

    /// Without the audio-capture grant the empty state points up at `SetupChecklist`
    /// rather than inviting an Add that would only fail (issue #48).
    private var emptyState: some View {
        VStack(spacing: 18) {
            ZStack {
                Circle().fill(Brand.accent.opacity(0.08)).frame(width: 150, height: 150)
                Circle().fill(Brand.accent.opacity(0.08)).frame(width: 110, height: 110)
                BrandBadge(size: 72)
            }
            if store.permissions.audioCapture {
                VStack(spacing: 6) {
                    Text("Your mixer is empty")
                        .font(.system(size: 22, weight: .bold, design: .rounded))
                    Text("Send Spotify to the desk speakers while calls stay in your headphones.\nPick an app to start.")
                        .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                Button { showingAddSheet = true } label: {
                    Label("Add Your First App", systemImage: "plus")
                        .fontWeight(.semibold)
                        .padding(.horizontal, 6)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.extraLarge)
            } else {
                VStack(spacing: 6) {
                    Text("Grant access first")
                        .font(.system(size: 22, weight: .bold, design: .rounded))
                    Text("Finish the steps above, then add your first app here.")
                        .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(40)
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).font(.system(size: 12))
            TextField("Filter apps", text: $searchText)
                .textFieldStyle(.plain)
                .frame(width: 130)
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .help("Clear search")
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(Capsule().fill(Color.primary.opacity(0.07)))
        .accessibilityLabel("Search routes")
    }

    private var noSearchResultsState: some View {
        VStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(.tertiary)
            Text("Nothing matches “\(searchText)”").font(.headline)
            Button("Clear Search") { searchText = "" }
                .buttonStyle(.borderless)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(40)
    }
}

/// First-run path (issue #48): grant → relaunch → add an app, above the empty mixer.
/// Uses the same grant/relaunch actions as `PermissionsView`, so the two never disagree.
private struct SetupChecklist: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                IconTile(symbol: "lock.open.fill", tint: Brand.accent, size: 30, filled: true)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Three steps to your first route")
                        .font(.system(size: 14, weight: .semibold))
                    Text("macOS needs your permission before any app's audio can be moved.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Button("Permissions") { store.selectedMainPane = .permissions }
                    .buttonStyle(.borderless)
                    .font(.caption.weight(.semibold))
            }
            HStack(alignment: .top, spacing: 10) {
                step(1, "Grant access", "Screen & System Audio Recording lets Audio Router capture an app.") {
                    VStack(alignment: .leading, spacing: 4) {
                        Button(store.captureGrantOpensSettings ? "Open System Settings…" : "Grant…") {
                            store.requestAudioCapture()
                        }
                        .buttonStyle(.borderedProminent)
                        // macOS won't re-show its dialog once answered; keep a way to the toggle.
                        Button("Open System Settings") { store.openAudioCaptureSettings() }
                            .buttonStyle(.link).font(.caption)
                    }
                }
                step(2, "Quit & reopen", "macOS applies a new grant only to a fresh launch.") {
                    Button("Quit & Reopen") { store.relaunch() }
                        .buttonStyle(.bordered)
                }
                step(3, "Add an app", "Then use Add App to choose what gets routed.") { EmptyView() }
            }
        }
        .padding(16)
        .background {
            let shape = RoundedRectangle(cornerRadius: Brand.radiusCard, style: .continuous)
            shape.fill(Brand.accent.opacity(0.07))
                .overlay(shape.strokeBorder(Brand.accent.opacity(0.25), lineWidth: 1))
        }
        .padding(.horizontal, 24)
        .padding(.bottom, 12)
    }

    private func step<Action: View>(_ number: Int, _ title: String, _ detail: String,
                                    @ViewBuilder action: () -> Action) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                Text("\(number)")
                    .font(.system(size: 11, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                    .frame(width: 20, height: 20)
                    .background(Circle().fill(Brand.controlFill))
                Text(title).font(.subheadline.weight(.semibold))
            }
            Text(detail).font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            action()
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.primary.opacity(0.04)))
    }
}

/// One output device and every app routed to it. The header carries the device's own
/// volume (hardware when settable, else the software multiplier the hotkeys use), so the
/// difference between "this app" and "this speaker" is spatial, not a caption.
private struct BusCard: View {
    @Environment(AppStore.self) private var store
    let device: AudioDeviceInfo
    let routes: [AudioRouter.ActiveRoute]
    let highlighted: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            BusHeader(device: device, routeCount: routes.count)
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
            ForEach(routes) { route in
                Divider().opacity(0.5).padding(.leading, 16)
                ChannelStrip(route: route, highlighted: highlighted == route.id)
                    .id(route.id)
            }
        }
        .brandCard(padding: 0)
    }
}

private struct BusHeader: View {
    @Environment(AppStore.self) private var store
    let device: AudioDeviceInfo
    let routeCount: Int

    /// Mirrored from the live device/software value and written back on a user drag;
    /// `syncing` swallows the echo of an external update (same idiom as route volume).
    @State private var level: Float = 1
    @State private var syncing = false

    private var binding: HotkeyBinding? { store.hotkeyBindings.first { $0.deviceUID == device.uid } }
    private var usesHardware: Bool { device.isVolumeSettable }
    private var currentLevel: Float {
        usesHardware ? (device.hardwareVolume ?? 1) : store.router.deviceSoftwareVolume(forUID: device.uid)
    }

    private var detail: String {
        var parts = ["\(routeCount) app\(routeCount == 1 ? "" : "s")"]
        if device.nominalSampleRate > 0 {
            parts.append(String(format: "%g kHz", (device.nominalSampleRate / 100).rounded() / 10))
        }
        if device.uid == store.systemOutputUID { parts.append("System output") }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        HStack(spacing: 12) {
            IconTile(symbol: deviceSymbol(for: device.transportType), tint: Brand.accent, size: 36, filled: true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(device.name).font(.system(size: 14.5, weight: .semibold)).lineLimit(1)
                    if let binding {
                        Tag(text: binding.modifier.label, symbol: "keyboard", tint: Brand.accent)
                            .help("\(binding.modifier.label) + the volume keys control \(device.name).")
                    }
                }
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
            VStack(alignment: .trailing, spacing: 3) {
                CapsuleSlider(value: $level, height: 22, accessibilityLabel: "\(device.name) volume")
                    .frame(width: 168)
                Text(usesHardware ? "Device volume" : "Device volume · software")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .help(usesHardware
                  ? "Hardware volume for \(device.name) — what the bound volume keys turn. App sliders below mix each app on top."
                  : "\(device.name) has no adjustable hardware volume, so this scales every app sent to it in software.")
        }
        .onAppear {
            if abs(level - currentLevel) > 0.0001 { syncing = true; level = currentLevel }
        }
        .onChange(of: currentLevel) { _, newValue in
            if abs(newValue - level) > 0.0001 { syncing = true; level = newValue }
        }
        .onChange(of: level) { _, newValue in
            if syncing { syncing = false; return }
            store.setDeviceVolume(uid: device.uid, to: newValue)
        }
    }
}

/// Routes whose output is disconnected: parked, not deleted. They rebuild on reconnect.
private struct DisconnectedCard: View {
    @Environment(AppStore.self) private var store
    let routes: [AudioRouter.SuspendedRoute]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                IconTile(symbol: "cable.connector.slash", tint: .orange, size: 32)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Waiting for devices").font(.system(size: 14, weight: .semibold))
                    Text("These routes come back by themselves when their output reconnects.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            ForEach(routes) { route in
                HStack(spacing: 10) {
                    AppIcon(bundleID: route.bundleID, name: route.displayName, size: 24)
                        .saturation(0.2).opacity(0.65)
                    Text(route.displayName).font(.system(size: 13, weight: .medium))
                    Image(systemName: "arrow.right").font(.caption2).foregroundStyle(.tertiary)
                    Text(route.deviceName).font(.caption).foregroundStyle(.secondary).lineLimit(1)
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
                .padding(.horizontal, 10).padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.04)))
            }
        }
        .padding(16)
        .background {
            let shape = RoundedRectangle(cornerRadius: Brand.radiusCard, style: .continuous)
            shape.strokeBorder(Color.orange.opacity(0.35), style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
        }
    }
}

/// One app's channel strip. Line one: identity, live status, and the output chip. Line
/// two: the capsule fader (its speaker glyph mutes). Everything a power user reaches for
/// occasionally (balance & EQ, a second output, recording, 200% boost, removal) sits in the
/// "…" menu; any of those that is *active* shows as a tag so it is never hidden.
private struct ChannelStrip: View {
    @Environment(AppStore.self) private var store
    let route: AudioRouter.ActiveRoute
    let highlighted: Bool

    @State private var volume: Float = 1.0
    @State private var showingTuning = false
    @State private var hovering = false
    /// True while an external value is mirrored into `volume`, so only gestures reach the engine.
    @State private var syncing = false

    private var hasTuning: Bool { abs(route.balance) > 0.001 || route.eqEnabled }
    private var isRecording: Bool { store.isRecording(route) }
    private var currentSelectionToken: String {
        route.followsSystemDefault ? RouteConfig.systemDefaultUID : route.targetDevice.uid
    }

    /// Issue #55: for apps that can't be paused, say that mute is the only control.
    private var muteHelp: String {
        if route.isMuted { return "Unmute" }
        return MediaControl.canControlPlayback(bundleID: route.bundleID)
            ? "Mute" : "This app can't be paused from outside; mute silences the route."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 12) {
                AppIconHalo(bundleID: route.bundleID, name: route.displayName, engine: route.engine,
                            size: 30, dimmed: !store.isAppRunning(route))
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(route.displayName)
                            .font(.system(size: 13.5, weight: .semibold))
                            .lineLimit(1)
                        statusTags
                    }
                    activityLine
                }
                Spacer(minLength: 8)
                if let info = store.router.activeRecordings[route.appIdentifier] {
                    recordingPill(info)
                }
                outputChip
                if MediaControl.canControlPlayback(bundleID: route.bundleID) {
                    roundButton("playpause.fill", help: "Play or pause \(MediaControl.playerName(bundleID: route.bundleID) ?? route.displayName)") {
                        store.togglePlayback(for: route)
                    }
                }
                moreMenu
            }
            CapsuleSlider(value: $volume, range: 0...(route.allowBoost ? 2 : 1), height: 26,
                          muted: route.isMuted, dimmed: route.isDucked,
                          onToggleMute: { store.router.setMuted(for: route.appIdentifier, to: !route.isMuted) },
                          muteHelp: muteHelp,
                          accessibilityLabel: "\(route.displayName) volume") { editing in
                if !editing { store.router.setVolume(for: route.appIdentifier, to: volume, persist: true) }
            }
            .padding(.leading, 42)
            .help("Lowering volume is clean; boosting above 100% can clip loud tracks.")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(
            Rectangle().fill(highlighted ? Brand.accent.opacity(0.12) : hovering ? Color.primary.opacity(0.025) : .clear)
        )
        .onHover { hovering = $0 }
        .onAppear {
            if route.volume != volume { syncing = true }
            volume = route.volume
        }
        .onChange(of: route.volume) { _, newValue in
            if abs(newValue - volume) > 0.0001 { syncing = true; volume = newValue }
        }
        .onChange(of: volume) { _, newValue in
            if syncing { syncing = false; return }
            store.router.setVolume(for: route.appIdentifier, to: newValue, persist: false)
        }
    }

    // MARK: Status

    @ViewBuilder
    private var statusTags: some View {
        if route.isDucked {
            Tag(text: "Ducked", symbol: "speaker.wave.1.fill", tint: Brand.accent)
                .help("Lowered to make room for a call. Restores when the call ends.")
        }
        if hasTuning {
            Tag(text: route.eqEnabled && abs(route.balance) > 0.001 ? "EQ · Pan" : (route.eqEnabled ? "EQ" : "Pan"),
                symbol: "tuningfork", tint: Brand.accent)
                .help("Custom balance and/or EQ. Open … › Balance & EQ to adjust.")
        }
        if route.allowBoost {
            Tag(text: "200%", symbol: "arrow.up", tint: .orange)
                .help("This app can go up to 200%. Boosting can clip loud audio.")
        }
        if let intentUID = route.secondaryIntentUID {
            let connected = route.secondaryDevice != nil
            let name = route.secondaryDevice?.name ?? route.secondaryIntentName ?? intentUID
            Tag(text: "+ \(name)", tint: connected ? Brand.signal : .orange)
                .help(connected ? "Also playing on \(name)." : "\(name) is disconnected; it re-attaches when it returns.")
        }
    }

    /// The app's state in words, never by reading the meter (issue #45/#62).
    @ViewBuilder
    private var activityLine: some View {
        if store.isRouteCaptureDead(route) {
            Label("No signal — a Bluetooth format change may have broken the tap. Re-add if this stays.",
                  systemImage: "waveform.slash")
                .font(.caption).foregroundStyle(.orange).lineLimit(1)
                .help("The app is playing but the route captures nothing. An automatic rebuild was attempted; if this stays, remove and re-add the route.")
        } else if !store.isAppRunning(route) {
            Text("Not open · starts when the app plays")
                .font(.caption).foregroundStyle(.tertiary)
        } else if !store.isAppProducingAudio(route) {
            Text("Open · silent right now")
                .font(.caption).foregroundStyle(.secondary)
        } else {
            HStack(spacing: 5) {
                Circle().fill(Brand.signal).frame(width: 6, height: 6)
                Text(route.isMuted ? "Playing · muted" : "Playing")
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(route.isMuted ? Color.orange : Brand.signal)
        }
    }

    // MARK: Controls

    private func roundButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(.secondary)
                .frame(width: 28, height: 28)
                .background(Circle().fill(Color.primary.opacity(0.07)))
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }

    private func recordingPill(_ info: AudioRouter.RecordingInfo) -> some View {
        Button { store.toggleRecording(route) } label: {
            HStack(spacing: 5) {
                Circle().fill(.red).frame(width: 7, height: 7)
                TimelineView(.periodic(from: info.startedAt, by: 1)) { context in
                    Text(Self.elapsed(from: info.startedAt, to: context.date))
                }
                if info.droppedFrames > 0 {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        .help("\(info.droppedFrames) frames dropped — disk too slow")
                }
                Image(systemName: "stop.fill").font(.system(size: 8, weight: .bold))
            }
            .font(.system(size: 11, weight: .semibold, design: .rounded).monospacedDigit())
            .foregroundStyle(.red)
            .padding(.horizontal, 9).padding(.vertical, 4)
            .background(Capsule().fill(.red.opacity(0.12)))
        }
        .buttonStyle(.plain)
        .help("Stop recording and save the file to Music/Audio Router Recordings.")
        .accessibilityLabel("Stop recording \(route.displayName)")
    }

    private var outputChip: some View {
        Menu {
            Picker("Output", selection: Binding(
                get: { currentSelectionToken },
                set: { retarget(to: $0) })) {
                Label(route.followsSystemDefault ? "System Default · \(route.targetDevice.name)" : "System Default",
                      systemImage: "circle.dotted")
                    .tag(RouteConfig.systemDefaultUID)
                Divider()
                ForEach(store.devices, id: \.uid) { device in
                    Label(device.name, systemImage: deviceSymbol(for: device.transportType)).tag(device.uid)
                }
            }
            .pickerStyle(.inline)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: route.followsSystemDefault ? "circle.dotted" : deviceSymbol(for: route.targetDevice.transportType))
                    .font(.system(size: 10, weight: .semibold))
                Text(route.followsSystemDefault ? "System Default" : route.targetDevice.name)
                    .font(.system(size: 11.5, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 7.5, weight: .bold)).opacity(0.55)
            }
            .foregroundStyle(.primary.opacity(0.85))
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(Capsule().fill(Color.primary.opacity(0.07)))
        }
        .chromelessMenu()
        .menuIndicator(.hidden)
        .frame(maxWidth: 190)
        .fixedSize(horizontal: true, vertical: false)
        .help(route.deviceLabel)
        .accessibilityLabel("Output for \(route.displayName)")
    }

    private var moreMenu: some View {
        Menu {
            Button {
                showingTuning = true
            } label: {
                Label("Balance & EQ…", systemImage: "tuningfork")
            }
            Menu {
                Picker("Also Play On", selection: Binding(
                    get: { route.secondaryIntentUID ?? "" },
                    set: { setSecondary($0.isEmpty ? nil : $0) })) {
                    Text("None").tag("")
                    Divider()
                    ForEach(store.devices.filter { $0.uid != route.targetDevice.uid }, id: \.uid) { device in
                        Text(device.name).tag(device.uid)
                    }
                    // A disconnected secondary isn't in `store.devices`; keep it selectable.
                    if let intentUID = route.secondaryIntentUID, route.secondaryDevice == nil {
                        Text("\(route.secondaryIntentName ?? intentUID) (disconnected)").tag(intentUID)
                    }
                }
                .pickerStyle(.inline)
            } label: {
                Label("Also Play On", systemImage: "rectangle.on.rectangle")
            }
            Toggle(isOn: Binding(get: { route.allowBoost },
                                 set: { store.router.setBoostAllowed(for: route.appIdentifier, $0) })) {
                Label("Allow up to 200%", systemImage: "arrow.up.circle")
            }
            Divider()
            Button {
                store.toggleRecording(route)
            } label: {
                Label(isRecording ? "Stop Recording" : "Record to File…",
                      systemImage: isRecording ? "stop.circle" : "record.circle")
            }
            .help("32-bit float CAF in Music/Audio Router Recordings. EQ and balance are captured; volume, mute, and ducking are not.")
            Divider()
            Button(role: .destructive) {
                store.removeRoute(route)
            } label: {
                Label("Remove Route", systemImage: "trash")
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(.secondary)
                .frame(width: 28, height: 28)
                .background(Circle().fill(Color.primary.opacity(0.07)))
        }
        .chromelessMenu()
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Balance & EQ, a second output, recording, boost, remove")
        .accessibilityLabel("More for \(route.displayName)")
        .popover(isPresented: $showingTuning, arrowEdge: .bottom) {
            RouteTuningPopover(route: route)
                .environment(store)
                .tint(Brand.accent)
        }
    }

    private static func elapsed(from start: Date, to now: Date) -> String {
        let total = max(0, Int(now.timeIntervalSince(start)))
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    /// Retargets the primary output, carrying the secondary INTENT (not the resolved device)
    /// so a disconnected second output isn't silently dropped.
    private func retarget(to newUID: String) {
        guard newUID != currentSelectionToken, !newUID.isEmpty else { return }
        do {
            _ = try store.router.addRoute(appIdentifier: route.appIdentifier, deviceUIDOrName: newUID,
                                          secondaryDeviceUIDOrName: route.secondaryIntentUID,
                                          volume: volume, allowBoost: route.allowBoost, muted: route.isMuted)
        } catch {
            store.reportRouteError(AppStore.routeErrorMessage(error))
        }
    }

    /// Adds, changes, or clears the second output, keeping the primary and every setting.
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

/// Balance + 3-band EQ for one route. Writes live (`persist: false`) while dragging and
/// commits on release. Balance snaps to center within ±0.05; bands snap flat within ±0.5 dB.
struct RouteTuningPopover: View {
    @Environment(AppStore.self) private var store
    let route: AudioRouter.ActiveRoute

    @State private var balance: Float = 0
    @State private var eqEnabled = false
    @State private var eqLow: Float = 0
    @State private var eqMid: Float = 0
    @State private var eqHigh: Float = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                AppIcon(bundleID: route.bundleID, name: route.displayName, size: 26)
                VStack(alignment: .leading, spacing: 0) {
                    Text("Balance & EQ").font(.system(size: 14, weight: .semibold))
                    Text(route.displayName).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Reset") { reset() }
                    .buttonStyle(.borderless)
                    .help("Center the balance and flatten the EQ")
                    .accessibilityLabel("Reset balance and EQ for \(route.displayName)")
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    SectionLabel("Balance")
                    Text(balanceLabel).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                HStack(spacing: 8) {
                    Text("L").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    Slider(value: $balance, in: -1...1) { editing in
                        if !editing {
                            balance = snappedBalance(balance)
                            store.router.setBalance(for: route.appIdentifier, to: balance, persist: true)
                        }
                    }
                    .accessibilityLabel("Stereo balance for \(route.displayName)")
                    .accessibilityValue(balanceLabel)
                    Text("R").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                }
                .onChange(of: balance) { _, v in
                    store.router.setBalance(for: route.appIdentifier, to: snappedBalance(v), persist: false)
                }
            }

            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    SectionLabel("Equalizer")
                    Toggle("", isOn: $eqEnabled)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .labelsHidden()
                        .onChange(of: eqEnabled) { _, _ in applyEQ(persist: true) }
                        .accessibilityLabel("Enable equalizer for \(route.displayName)")
                }
                // Hz match RouteEngine's fixed bands (250/1000/4000 Hz) — issue #58b.
                HStack(alignment: .bottom, spacing: 18) {
                    bandColumn("Low", "250 Hz", $eqLow)
                    bandColumn("Mid", "1 kHz", $eqMid)
                    bandColumn("High", "4 kHz", $eqHigh)
                }
                .frame(maxWidth: .infinity)
                .opacity(eqEnabled ? 1 : 0.45)
            }
        }
        .padding(18)
        .frame(width: 340)
        .onAppear {
            balance = route.balance
            eqEnabled = route.eqEnabled
            eqLow = route.eqLow; eqMid = route.eqMid; eqHigh = route.eqHigh
        }
    }

    /// One band as a vertical fader: −12…+12 dB in half-dB steps.
    private func bandColumn(_ name: String, _ hz: String, _ value: Binding<Float>) -> some View {
        VStack(spacing: 6) {
            Text(value.wrappedValue == 0 ? "0.0" : String(format: "%+.1f", value.wrappedValue))
                .font(.system(size: 11, weight: .semibold, design: .rounded).monospacedDigit())
                .foregroundStyle(value.wrappedValue == 0 ? Color.secondary : Brand.accent)
            VerticalFader(value: value.quantized(0.5), range: -12...12) { editing in
                if !editing { applyEQ(persist: true) }
            }
            .frame(width: 30, height: 110)
            .disabled(!eqEnabled)
            .accessibilityLabel("\(name) \(hz) gain for \(route.displayName)")
            .accessibilityValue("\(Int(value.wrappedValue.rounded())) decibels")
            VStack(spacing: 0) {
                Text(name).font(.caption.weight(.semibold))
                Text(hz).font(.system(size: 9.5)).foregroundStyle(.tertiary)
            }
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
