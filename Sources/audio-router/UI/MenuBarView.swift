import SwiftUI
import AppKit

/// The menu-bar popover, laid out like Control Center: a status header, a 2×2 grid of
/// quick tiles (Assistant, Call mode, System output, Preset), then one capsule-slider strip
/// per app that is routing right now. Configuration (login item, Gather/Discord, preset
/// rename) lives in Settings; the tiles' context menus reach it in one step.
struct MenuBarView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    /// Inline "Save Current as…" editor, opened from the Preset tile.
    @State private var savingPreset = false
    @State private var newPresetName = ""
    @FocusState private var presetFieldFocused: Bool

    private var assistant: ListeningAssistant { store.listening }

    /// Every built route, sorted by app name.
    private var allRoutes: [AudioRouter.ActiveRoute] {
        store.router.routes.sorted { $0.displayName.lowercased() < $1.displayName.lowercased() }
    }

    /// Only the routes whose app is running. Idle "waiting to play" routes stay in the
    /// main window's Mixer; the menu is a live view.
    private var visibleRoutes: [AudioRouter.ActiveRoute] {
        allRoutes.filter { store.isAppRunning($0) }
    }

    /// Configured routes whose output device is disconnected (see `AudioRouter.suspendedRoutes`).
    private var suspendedRoutes: [AudioRouter.SuspendedRoute] {
        store.router.suspendedRoutes.sorted { $0.displayName.lowercased() < $1.displayName.lowercased() }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            alerts
            tiles
            if savingPreset { presetEditor }
            routesSection
            footer
        }
        .padding(14)
        .frame(width: 360)
        .onAppear {
            store.refreshDevices()
            store.refreshLaunchAtLogin()
            store.setProcessMonitorFast(true, reason: "menu")
        }
        .onDisappear { store.setProcessMonitorFast(false, reason: "menu") }
    }

    // MARK: Header

    private var subtitle: String {
        let playing = visibleRoutes.filter { store.isAppProducingAudio($0) }.count
        if allRoutes.isEmpty { return suspendedRoutes.isEmpty ? "No routes yet" : "Waiting for a device" }
        if visibleRoutes.isEmpty { return "\(allRoutes.count) routes · none running" }
        return playing > 0
            ? "\(playing) playing · \(allRoutes.count) routed"
            : "\(visibleRoutes.count) open · \(allRoutes.count) routed"
    }

    private var header: some View {
        HStack(spacing: 10) {
            BrandBadge(size: 30)
            VStack(alignment: .leading, spacing: 1) {
                Text("Audio Router")
                    .font(.system(size: 15, weight: .bold, design: .rounded))
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .contentTransition(.opacity)
            }
            Spacer(minLength: 4)
            HeaderSignal { (store.router.routes.map(\.engine.currentLevel).max() ?? 0) > 0.0015 }
            CircleIconButton(symbol: "macwindow", help: "Open Audio Router") {
                openMainWindow(openWindow)
            }
            CircleIconButton(symbol: "gearshape.fill", help: "Settings") {
                openSettings()
                NSApp.activate(ignoringOtherApps: true)
            }
        }
    }

    // MARK: Alerts

    @ViewBuilder
    private var alerts: some View {
        if let warning = permissionWarning {
            Button {
                store.selectedMainPane = .permissions
                openMainWindow(openWindow)
            } label: {
                HStack(spacing: 9) {
                    Image(systemName: "lock.trianglebadge.exclamationmark.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(warning.title).font(.system(size: 12, weight: .semibold))
                        Text(warning.detail).font(.system(size: 10.5)).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    Text("Fix")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10).padding(.vertical, 4)
                        .background(Capsule().fill(.orange))
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.orange.opacity(0.12)))
                .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)
        }

        if store.anyRecording, let start = store.earliestRecordingStart {
            recordingBanner(start: start)
        }

        if let message = store.lastRouteError {
            Toast(symbol: "exclamationmark.octagon.fill", text: message, tint: .red,
                  onDismiss: { store.clearRouteError() })
        }
    }

    private var permissionWarning: (title: String, detail: String)? {
        switch (store.permissions.audioCapture, store.permissions.accessibility) {
        case (true, true):   return nil
        case (false, true):  return ("Audio permission needed", "Routing is off until Screen & System Audio Recording is granted.")
        case (true, false):  return ("Hotkeys need Accessibility", "Volume-key control is off until it's granted.")
        case (false, false): return ("Two permissions needed", "Audio capture and Accessibility are both off.")
        }
    }

    /// Red banner while any route records, with a reachable Stop (issue #49).
    private func recordingBanner(start: Date) -> some View {
        TimelineView(.periodic(from: start, by: 1)) { context in
            let count = store.recordingCount
            let dropped = store.anyRecordingDroppedFrames
            HStack(spacing: 9) {
                Circle().fill(.red).frame(width: 8, height: 8)
                    .shadow(color: .red.opacity(0.7), radius: 4)
                Text(count > 1 ? "Recording \(count) apps" : "Recording")
                    .font(.system(size: 12, weight: .semibold))
                Text(Self.elapsed(from: start, to: context.date))
                    .font(.system(size: 12, weight: .medium, design: .rounded).monospacedDigit())
                    .foregroundStyle(.secondary)
                if dropped {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                        .help("A recording's disk writer fell behind and dropped frames — the file has gaps.")
                        .accessibilityLabel("Warning: dropped frames, disk too slow")
                }
                Spacer(minLength: 0)
                Button {
                    store.stopAllRecordings()
                } label: {
                    Label(count > 1 ? "Stop All" : "Stop", systemImage: "stop.fill")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10).padding(.vertical, 4)
                        .background(Capsule().fill(.red))
                }
                .buttonStyle(.plain)
                .help("Stop and save to Music/Audio Router Recordings.")
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.red.opacity(0.1)))
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(store.recordingCount > 1 ? "Recording \(store.recordingCount) routes" : "Recording")
    }

    private static func elapsed(from start: Date, to now: Date) -> String {
        let total = max(0, Int(now.timeIntervalSince(start)))
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    // MARK: Tiles

    private var tiles: some View {
        Grid(horizontalSpacing: 8, verticalSpacing: 8) {
            GridRow {
                assistantTile
                callTile
            }
            GridRow {
                outputTile
                presetTile
            }
        }
    }

    private var assistantSubtitle: String {
        let config = assistant.configuration
        guard config.enabled else { return "Off" }
        if assistant.onCall { return "Calls first · \(config.profile.name)" }
        if assistant.pending != nil { return "Suggestion waiting" }
        return "Listening · \(config.profile.name)"
    }

    private var assistantTile: some View {
        QuickTile(title: "Assistant", subtitle: assistantSubtitle, symbol: "sparkles",
                  isOn: assistant.configuration.enabled,
                  help: "Adaptive routing: music to your speakers, calls to your headphones, a reason for every move. Right-click for profiles.") {
            assistant.update { $0.enabled.toggle() }
        }
        .contextMenu {
            Button("Open Assistant…") {
                store.selectedMainPane = .listening
                openMainWindow(openWindow)
            }
            if assistant.configuration.profiles.count > 1 {
                Divider()
                Picker("Profile", selection: Binding(
                    get: { assistant.configuration.activeProfileID },
                    set: { id in assistant.update { $0.activeProfileID = id } })) {
                    ForEach(assistant.configuration.profiles) { Text($0.name).tag($0.id) }
                }
                .pickerStyle(.inline)
            }
            if assistant.canUndo {
                Divider()
                Button("Undo Last Output Change") { assistant.undoMove() }
            }
        }
    }

    /// One call story. With the assistant on, the tile is its manual call switch and shows
    /// the detected call source. With it off, the tile is the classic Duck/Pause-all focus
    /// toggle (the assistant supersedes that flow while enabled).
    @ViewBuilder
    private var callTile: some View {
        if assistant.configuration.enabled {
            QuickTile(title: "Call Mode",
                      subtitle: assistant.manualCall ? "On · tap to end"
                          : assistant.onCall ? assistant.callDetail : callSignalSummary,
                      symbol: "phone.fill", isOn: assistant.onCall, tint: Brand.call,
                      help: "Calls come first: other media pauses or goes quiet, and the call output switches to your approved headphones. Gather and Discord turn this on by themselves. Right-click for call signals and settings.") {
                assistant.manualCall.toggle()
                assistant.tick()
            }
            .contextMenu { callContextMenu }
        } else {
            let duck = store.focusAction == .duck
            QuickTile(title: duck ? "Duck Others" : "Pause Others",
                      subtitle: store.isFocusPaused ? (duck ? "Ducked · tap to restore" : "Paused · tap to resume")
                          : store.autoPauseDuringCalls ? "Auto on calls · \(callSignalSummary)" : "Make room for a call",
                      symbol: duck ? "speaker.wave.1.fill" : "pause.fill",
                      isOn: store.isFocusPaused, tint: Brand.call,
                      help: duck
                          ? "Lowers every other route to \(Int((store.duckLevel * 100).rounded()))% so you can talk. Call apps stay untouched. Right-click for auto-detection, Gather, and Discord."
                          : "Pauses scriptable players and mutes other routes. Call apps stay untouched. Right-click for auto-detection, Gather, and Discord.") {
                store.toggleFocusPause()
            }
            .contextMenu { callContextMenu }
        }
    }

    /// Which call signals are live, for the call tile's idle subtitle.
    private var callSignalSummary: String {
        var parts: [String] = []
        if store.connectGather { parts.append(store.gather.isConnected ? "Gather" : "Gather offline") }
        if store.connectDiscord { parts.append(store.discord.isConnected ? "Discord" : "Discord offline") }
        if parts.isEmpty { return assistant.configuration.enabled ? "Watching call apps" : "No call signals" }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private var callContextMenu: some View {
        if assistant.configuration.enabled {
            Toggle("Give Calls Priority", isOn: Binding(
                get: { assistant.configuration.manageCalls },
                set: { value in assistant.update { $0.manageCalls = value } }))
            // The classic manual focus action still works beside the assistant.
            Button(store.isFocusPaused ? "Restore Other Routes"
                   : store.focusAction == .duck ? "Duck Other Routes Now" : "Pause Other Routes Now") {
                store.toggleFocusPause()
            }
            .disabled(allRoutes.isEmpty)
        } else {
            Toggle(store.focusAction == .duck ? "Auto-Duck During Calls" : "Auto-Pause During Calls",
                   isOn: Binding(get: { store.autoPauseDuringCalls },
                                 set: { store.autoPauseDuringCalls = $0 }))
        }
        Divider()
        Toggle("Connect Gather", isOn: Binding(get: { store.connectGather },
                                               set: { store.setGatherConnected($0) }))
        Toggle("Connect Discord", isOn: Binding(
            get: { store.connectDiscord },
            set: { on in
                // The opt-in is a no-op without a client ID + secret, so an unconfigured
                // ON opens Settings → Calls instead. OFF always works.
                if !on || store.isDiscordConfigured { store.setDiscordConnected(on) }
                else { openCallsSettings() }
            }))
        Divider()
        Button("Calls Settings…") { openCallsSettings() }
    }

    private func openCallsSettings() {
        store.selectedSettingsTab = .calls
        openSettings()
        NSApp.activate(ignoringOtherApps: true)
    }

    private var systemOutput: AudioDeviceInfo? {
        store.devices.first { $0.uid == store.systemOutputUID }
    }

    private var outputTile: some View {
        Menu {
            Section("System Output") {
                ForEach(store.devices.filter { $0.isAlive && $0.canBecomeDefaultOutput }, id: \.uid) { device in
                    Button {
                        if device.uid != store.systemOutputUID { store.setSystemOutput(uid: device.uid) }
                    } label: {
                        Label(device.name, systemImage: device.uid == store.systemOutputUID
                              ? "checkmark" : deviceSymbol(for: device.transportType))
                    }
                }
            }
        } label: {
            QuickTileLabel(title: "Output", subtitle: systemOutput?.name ?? "Unknown",
                           symbol: systemOutput.map { deviceSymbol(for: $0.transportType) } ?? "speaker.wave.2.fill",
                           isOn: false, showsChevron: true)
        }
        .chromelessMenu()
        .menuIndicator(.hidden)
        .help("The macOS system output. Every app you haven't routed plays here.")
    }

    private var presetTile: some View {
        let names = store.profileNames
        let active = store.activeProfileName
        return Menu {
            if names.isEmpty {
                Text("No presets yet")
            } else {
                Section("Apply a Preset") {
                    ForEach(names, id: \.self) { name in
                        Button {
                            store.applyProfile(named: name)
                        } label: {
                            if name.lowercased() == active?.lowercased() {
                                Label(name, systemImage: "checkmark")
                            } else {
                                Text(name)
                            }
                        }
                    }
                }
            }
            Divider()
            Button("Save Current as Preset…") {
                newPresetName = ""
                withAnimation(.snappy) { savingPreset = true }
                presetFieldFocused = true
            }
            .disabled(allRoutes.isEmpty)
            Button("Manage Presets…") {
                store.selectedSettingsTab = .general
                openSettings()
                NSApp.activate(ignoringOtherApps: true)
            }
        } label: {
            QuickTileLabel(title: "Preset",
                           subtitle: active ?? (names.isEmpty ? "None saved" : "\(names.count) saved"),
                           symbol: "square.stack.3d.up.fill", isOn: active != nil, showsChevron: true)
        }
        .chromelessMenu()
        .menuIndicator(.hidden)
        .help("A preset is a saved set of routes. Apply one to restore every app's output at once.")
    }

    private var presetEditor: some View {
        HStack(spacing: 6) {
            TextField("Preset name", text: $newPresetName)
                .textFieldStyle(.roundedBorder)
                .focused($presetFieldFocused)
                .onSubmit(commitPreset)
            Button("Save", action: commitPreset)
                .buttonStyle(.borderedProminent)
                .disabled(newPresetName.trimmingCharacters(in: .whitespaces).isEmpty)
            Button("Cancel") { withAnimation(.snappy) { savingPreset = false } }
        }
        .controlSize(.small)
        .transition(.move(edge: .top).combined(with: .opacity))
    }

    private func commitPreset() {
        let trimmed = newPresetName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        store.saveProfile(named: trimmed)
        withAnimation(.snappy) { savingPreset = false }
    }

    // MARK: Routes

    @ViewBuilder
    private var routesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionLabel("Routing now") {
                let idle = allRoutes.count - visibleRoutes.count
                if idle > 0 {
                    Button("\(idle) idle") {
                        store.selectedMainPane = .routes
                        openMainWindow(openWindow)
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Brand.accent)
                    .help("Routes whose app isn't running. Manage them in the Mixer.")
                }
            }
            if allRoutes.isEmpty && suspendedRoutes.isEmpty {
                placeholder(symbol: nil, title: "No routes yet",
                            detail: "Send one app to any output. Everything else stays put.",
                            cta: "Add an App")
            } else if visibleRoutes.isEmpty && !allRoutes.isEmpty {
                placeholder(symbol: "moon.zzz.fill", title: "Nothing running",
                            detail: "Routes appear here when their app opens.", cta: nil)
            }
            ForEach(visibleRoutes) { route in
                RouteRowCompact(route: route)
            }
            ForEach(suspendedRoutes) { route in
                SuspendedRouteRowCompact(route: route)
            }
        }
    }

    private func placeholder(symbol: String?, title: String, detail: String, cta: String?) -> some View {
        Button {
            store.selectedMainPane = .routes
            openMainWindow(openWindow)
        } label: {
            HStack(spacing: 11) {
                Group {
                    if let symbol {
                        Image(systemName: symbol).font(.system(size: 15, weight: .semibold)).foregroundStyle(.secondary)
                    } else {
                        RouterMark(tint: Brand.accent.opacity(0.85), accent: Brand.signal)
                    }
                }
                .frame(width: 26, height: 26)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(size: 12.5, weight: .semibold))
                    Text(detail).font(.system(size: 10.5)).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if let cta {
                    Text(cta)
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10).padding(.vertical, 4)
                        .background(Capsule().fill(Brand.controlFill))
                }
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.primary.opacity(0.045)))
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 8) {
            Button {
                store.selectedMainPane = .routes
                openMainWindow(openWindow)
            } label: {
                Label("Open Mixer", systemImage: "slider.horizontal.3")
                    .font(.system(size: 12, weight: .semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.07)))
                    .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .buttonStyle(.plain)
            Button {
                NSApp.terminate(nil)
            } label: {
                Image(systemName: "power")
                    .font(.system(size: 12, weight: .bold))
                    .frame(width: 34, height: 30)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.07)))
                    .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .buttonStyle(.plain)
            .help("Quit Audio Router")
            .accessibilityLabel("Quit Audio Router")
        }
    }
}

/// A small round icon button for the popover header.
private struct CircleIconButton: View {
    let symbol: String
    let help: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(hovering ? Color.primary : Color.secondary)
                .frame(width: 28, height: 28)
                .background(Circle().fill(Color.primary.opacity(hovering ? 0.12 : 0.07)))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityLabel(help)
    }
}

/// The travelling bead shared with the menu-bar island. `active` is sampled on a slow tick
/// because route level is a pointer read, not an observable property.
private struct HeaderSignal: View {
    var active: () -> Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: 0.5, paused: false)) { _ in
            SignalTrack(active: active(), width: 34)
        }
    }
}

/// A configured route whose output device is disconnected. Dimmed, with removal only;
/// it rebuilds by itself when the device returns.
private struct SuspendedRouteRowCompact: View {
    @Environment(AppStore.self) private var store
    let route: AudioRouter.SuspendedRoute

    var body: some View {
        HStack(spacing: 9) {
            AppIcon(bundleID: route.bundleID, name: route.displayName, size: 22)
                .saturation(0.2).opacity(0.6)
            VStack(alignment: .leading, spacing: 1) {
                Text(route.displayName)
                    .font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
                    .foregroundStyle(.secondary)
                Text("Waiting for \(route.deviceName)")
                    .font(.system(size: 10.5)).lineLimit(1)
                    .foregroundStyle(.orange)
            }
            Spacer(minLength: 6)
            Button {
                store.router.removeSuspendedRoute(id: route.id)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 20, height: 20)
                    .background(Circle().fill(Color.primary.opacity(0.07)))
            }
            .buttonStyle(.plain)
            .help("Remove route")
            .accessibilityLabel("Remove route for \(route.displayName)")
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .strokeBorder(Color.orange.opacity(0.3), style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
    }
}
