import SwiftUI
import AppKit

/// The menu-bar dropdown: at-a-glance active routes with quick volume control,
/// plus entries to open the main window, settings, and quit.
struct MenuBarView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    /// Inline "Save Current as…" editor state for the Profiles section.
    @State private var savingProfile = false
    @State private var newProfileName = ""

    /// Inline rename editor state: the profile currently being renamed (nil = none), its
    /// draft text, and a failure caption (cleared on edit/cancel) shown when the store
    /// refuses the rename (e.g. a name collision) rather than silently closing the editor.
    @State private var renamingProfile: String? = nil
    @State private var renameText = ""
    @State private var renameError: String? = nil

    /// Every built route, sorted by app name.
    private var allRoutes: [AudioRouter.ActiveRoute] {
        store.router.routes.sorted { $0.displayName.lowercased() < $1.displayName.lowercased() }
    }

    /// Only the routes whose app is currently running. The menu bar is a live,
    /// at-a-glance view, so it hides idle "Waiting to play" routes (apps configured but
    /// not launched); those stay visible and editable in the main window's Routes pane.
    private var visibleRoutes: [AudioRouter.ActiveRoute] {
        allRoutes.filter { store.isAppRunning($0) }
    }

    /// Configured routes whose output device is currently disconnected. Shown as
    /// dimmed placeholder rows so they don't read as deleted; they rebuild when the
    /// device returns. See `AudioRouter.suspendedRoutes`.
    private var suspendedRoutes: [AudioRouter.SuspendedRoute] {
        store.router.suspendedRoutes.sorted { $0.displayName.lowercased() < $1.displayName.lowercased() }
    }

    /// Header subtitle: the count of running (shown) routes, plus how many configured
    /// routes are idle and hidden so the user knows nothing was lost.
    private var subtitle: String {
        let active = visibleRoutes.count
        guard active > 0 else {
            return allRoutes.isEmpty ? "No active routes" : "No apps running"
        }
        let base = "\(active) active route\(active == 1 ? "" : "s")"
        let idle = allRoutes.count - active
        return idle > 0 ? "\(base) · \(idle) idle" : base
    }

    /// Live Discord status shown under the "Connect Discord" row while the opt-in is on:
    /// the client's `statusText`, plus the channel headcount when connected. Both are
    /// `@Observable` on the Discord client, so this refreshes as occupancy changes.
    private var discordStatusLine: String? {
        let discord = store.discord
        if discord.isConnected {
            return "\(discord.statusText) · \(discord.occupancy) in channel"
        }
        return discord.statusText
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header

            if store.anyRecording, let start = store.earliestRecordingStart {
                recordingIndicator(start: start)
            }

            if let message = store.lastRouteError {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.octagon.fill").foregroundStyle(.red)
                    Text(message).font(.caption).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    Button { store.clearRouteError() } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                    .help("Dismiss")
                    .accessibilityLabel("Dismiss error")
                }
                .padding(.vertical, 8).padding(.horizontal, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Brand.wash(.red, 0.12), in: RoundedRectangle(cornerRadius: Brand.radiusControl, style: .continuous))
            }

            if allRoutes.isEmpty && suspendedRoutes.isEmpty {
                emptyState
            } else {
                if !visibleRoutes.isEmpty {
                    VStack(spacing: 10) {
                        ForEach(visibleRoutes) { route in
                            RouteRowCompact(route: route)
                        }
                    }
                } else if !allRoutes.isEmpty {
                    idleState
                }
                if !suspendedRoutes.isEmpty {
                    VStack(spacing: 8) {
                        ForEach(suspendedRoutes) { route in
                            SuspendedRouteRowCompact(route: route)
                        }
                    }
                }
            }

            Divider().opacity(0.6)

            VStack(spacing: 1) {
                if !allRoutes.isEmpty {
                    // One-click "I'm hopping on a call": in pause mode, pause the scriptable
                    // players (Spotify/Music) and mute the rest; in duck mode, lower them all.
                    // Toggles back to resume.
                    let makeRoom = store.focusAction == .duck ? "Duck all routes" : "Pause all routes"
                    MenuActionRow(title: store.isFocusPaused ? "Resume all routes" : makeRoom,
                                  systemImage: store.isFocusPaused ? "play.fill" : "pause.fill") {
                        store.toggleFocusPause()
                    }
                    // The label follows the configured focus action — calling ducking
                    // "pause" reads as broken when audio keeps playing quietly.
                    MenuToggleRow(title: store.focusAction == .duck
                                      ? "Auto-duck during calls" : "Auto-pause during calls",
                                  systemImage: "phone.arrow.up.right",
                                  isOn: store.autoPauseDuringCalls,
                                  help: store.focusAction == .duck
                                      ? "While you're on a call, other routes are lowered to \(Int((store.duckLevel * 100).rounded()))% and restored afterwards. Routed call apps (Discord, Zoom, Teams, …) are left untouched."
                                      : "While you're on a call, scriptable players pause and other routes mute, restored afterwards. Routed call apps (Discord, Zoom, Teams, …) are left untouched.") {
                        store.autoPauseDuringCalls.toggle()
                    }
                    // Deep-link — duck level, pause-vs-duck choice, and the comms-app
                    // exemption above only have real estate in Settings → Calls.
                    MenuActionRow(title: "Calls & Focus settings…",
                                  systemImage: "gearshape") {
                        store.selectedSettingsTab = .calls
                        openSettings()
                    }
                    MenuToggleRow(title: "Connect Discord",
                                  systemImage: "bubble.left.and.bubble.right",
                                  isOn: store.connectDiscord,
                                  help: store.isDiscordConfigured
                                      ? nil
                                      : store.connectDiscord
                                          ? "Config is incomplete — turn off, or set your client ID and secret in Settings → Calls to reconnect"
                                          : "Set your Discord app's client ID and secret in Settings → Calls first") {
                        // Honesty: the opt-in is a no-op until a client id + secret exist
                        // (startDiscordIfEnabled early-returns), so an unconfigured tap
                        // opens Settings → Calls instead of flipping a dead toggle — but
                        // that only applies to turning it ON. An already-ON toggle must
                        // always be turnable OFF here too, even if config went incomplete
                        // afterward (cleared client ID / lost Keychain secret) — otherwise
                        // it's stuck ON with no way to turn it off from the menu bar.
                        if store.connectDiscord {
                            store.setDiscordConnected(false)
                        } else if store.isDiscordConfigured {
                            store.setDiscordConnected(true)
                        } else {
                            store.selectedSettingsTab = .calls
                            openSettings()
                        }
                    }
                    if store.connectDiscord, let status = discordStatusLine {
                        Text(status)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .padding(.horizontal, 8)
                            .padding(.bottom, 3)
                    }
                    Divider().opacity(0.4).padding(.vertical, 3)
                }
                profilesSection
                MenuToggleRow(title: "Launch at Login",
                              systemImage: "arrow.up.forward.app",
                              isOn: store.launchAtLogin,
                              help: store.launchAtLogin
                                  ? "On — Audio Router opens automatically when you log in"
                                  : "Off — open Audio Router yourself after logging in") {
                    store.setLaunchAtLogin(!store.launchAtLogin)
                }
                Divider().opacity(0.4).padding(.vertical, 3)
                MenuActionRow(title: "Open Audio Router", systemImage: "slider.horizontal.3") {
                    openMainWindow(openWindow)
                }
                MenuActionRow(title: "Settings", systemImage: "gearshape") {
                    openSettings()
                }
                MenuActionRow(title: "Quit", systemImage: "power") {
                    NSApp.terminate(nil)
                }
            }
        }
        .padding(14)
        .frame(width: 332)
        // Freshen the device list + login-item status when the dropdown opens so the
        // per-route device picker reflects current hardware and the Launch-at-Login
        // checkmark reflects System Settings (the 3s timer also refreshes devices).
        .onAppear {
            store.refreshDevices()
            store.refreshLaunchAtLogin()
            store.setProcessMonitorFast(true, reason: "menu")
        }
        .onDisappear { store.setProcessMonitorFast(false, reason: "menu") }
    }

    /// The "Profiles" menu section: apply a saved profile (checkmark = active), delete via
    /// context menu, and "Save Current as…" (inline TextField). Hidden entirely when there's
    /// nothing to show — no saved profiles and no routes to snapshot.
    @ViewBuilder
    private var profilesSection: some View {
        let names = store.profileNames
        if !names.isEmpty || !allRoutes.isEmpty {
            VStack(alignment: .leading, spacing: 1) {
                Text("Profiles")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text("A profile saves the current set of routes — apply it to restore them.")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.top, 2)

            ForEach(names, id: \.self) { name in
                if renamingProfile?.lowercased() == name.lowercased() {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            TextField("Profile name", text: $renameText)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 12))
                                .onSubmit { commitRenameProfile(original: name) }
                                .onChange(of: renameText) { renameError = nil } // edit clears a stale failure
                            Button("Rename") { commitRenameProfile(original: name) }
                                .buttonStyle(.borderedProminent).controlSize(.small)
                                .disabled(renameText.trimmingCharacters(in: .whitespaces).isEmpty)
                            Button("Cancel") { cancelRenameProfile() }
                                .buttonStyle(.bordered).controlSize(.small)
                        }
                        if let renameError {
                            Text(renameError)
                                .font(.caption2).foregroundStyle(.red)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                } else {
                    ProfileMenuRow(name: name,
                                   isActive: store.activeProfileName?.lowercased() == name.lowercased(),
                                   apply: { store.applyProfile(named: name) },
                                   rename: { beginRenameProfile(name) },
                                   delete: { store.deleteProfile(named: name) })
                }
            }

            if savingProfile {
                HStack(spacing: 6) {
                    TextField("Profile name", text: $newProfileName)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12))
                        .onSubmit { commitSaveProfile() }
                    Button("Save") { commitSaveProfile() }
                        .buttonStyle(.borderedProminent).controlSize(.small)
                        .disabled(newProfileName.trimmingCharacters(in: .whitespaces).isEmpty)
                    Button("Cancel") { cancelSaveProfile() }
                        .buttonStyle(.bordered).controlSize(.small)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
            } else if !allRoutes.isEmpty {
                MenuActionRow(title: "Save Current as…", systemImage: "plus.square.on.square") {
                    beginSaveProfile()
                }
            }

            Divider().opacity(0.4).padding(.vertical, 3)
        }
    }

    /// Enter the inline "Save Current as…" editor, closing the rename editor so only one
    /// editor is open at a time (symmetric with `beginRenameProfile`, which already closes
    /// this one — without this, opening "Save Current as…" mid-rename left both rendered).
    private func beginSaveProfile() {
        savingProfile = true
        cancelRenameProfile()
    }

    /// Commit the inline "Save Current as…" editor: snapshot the routes under the trimmed
    /// name and reset the field. No-op on an empty name (the Save button is also disabled).
    private func commitSaveProfile() {
        let trimmed = newProfileName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        store.saveProfile(named: trimmed)
        cancelSaveProfile()
    }

    private func cancelSaveProfile() {
        newProfileName = ""
        savingProfile = false
    }

    /// A red "Recording M:SS" banner shown while any route records, so a recording left
    /// running is visible without opening the main window (issue #49). The elapsed reads
    /// from the longest-running take and ticks via `TimelineView` — no fast-cadence timer
    /// is added to the store. The status-item icon itself is left untouched: it is a
    /// template `NSImage` that macOS tints, so a red overlay would fight the template
    /// contract; the indicator therefore lives in the dropdown only.
    @ViewBuilder
    private func recordingIndicator(start: Date) -> some View {
        TimelineView(.periodic(from: start, by: 1)) { context in
            let count = store.recordingCount
            // A writer falling behind (disk too slow) leaves gaps in the file; flag it here
            // so a compromised capture is visible without opening the main window (issue #7).
            // droppedFrames refreshes on the process-poll tick, forced fast while the menu is open.
            let dropped = store.anyRecordingDroppedFrames
            HStack(spacing: 8) {
                Image(systemName: "record.circle.fill")
                    .foregroundStyle(.red)
                Text(count > 1
                     ? "Recording \(count) routes · \(Self.elapsed(from: start, to: context.date))"
                     : "Recording · \(Self.elapsed(from: start, to: context.date))")
                    .font(.caption.monospacedDigit().weight(.medium))
                    .foregroundStyle(.red)
                if dropped {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .help("A recording's disk writer fell behind and dropped frames — the file has gaps.")
                        .accessibilityLabel("Warning: dropped frames, disk too slow")
                }
                Spacer(minLength: 0)
                // The per-route Stop lives behind a disclosure in the main window; give the
                // menu a reachable stop too. Aggregates: it stops ALL active recordings.
                Button {
                    store.stopAllRecordings()
                } label: {
                    Label(count > 1 ? "Stop All" : "Stop", systemImage: "stop.fill")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.red)
                .help(count > 1
                      ? "Stop all recordings and save the files to Music/Audio Router Recordings."
                      : "Stop recording and save the file to Music/Audio Router Recordings.")
                .accessibilityLabel(count > 1 ? "Stop all recordings" : "Stop recording")
            }
            .padding(.vertical, 8).padding(.horizontal, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Brand.wash(dropped ? .orange : .red, 0.12), in: RoundedRectangle(cornerRadius: Brand.radiusControl, style: .continuous))
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(store.recordingCount > 1
                            ? "Recording \(store.recordingCount) routes"
                            : "Recording")
    }

    /// `M:SS` (or `H:MM:SS` past an hour) elapsed between two dates.
    private static func elapsed(from start: Date, to now: Date) -> String {
        let total = max(0, Int(now.timeIntervalSince(start)))
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    /// Enter the inline rename editor for `name`, seeding the field with the current name and
    /// closing the "Save Current as…" editor so only one editor is open at a time.
    private func beginRenameProfile(_ name: String) {
        renameText = name
        renameError = nil
        renamingProfile = name
        savingProfile = false
    }

    /// Commit the inline rename. No-op on an empty name (the Rename button is also disabled).
    /// A name that collides with a different profile (or a source that vanished out from
    /// under the editor) is refused by the store — on failure the editor **stays open** with
    /// an inline caption rather than silently closing, so the user isn't left thinking the
    /// rename went through (issue: rename-collision silent no-op).
    private func commitRenameProfile(original: String) {
        let trimmed = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if store.renameProfile(from: original, to: trimmed) {
            cancelRenameProfile()
        } else {
            renameError = "Couldn't rename — name may already be in use"
        }
    }

    private func cancelRenameProfile() {
        renameText = ""
        renameError = nil
        renamingProfile = nil
    }

    private var header: some View {
        HStack(spacing: 10) {
            BrandBadge(size: 26)
            // The title + route-count subtitle open the main window — the "N idle"
            // count in the subtitle is a hint that more routes live there.
            Button {
                openMainWindow(openWindow)
            } label: {
                VStack(alignment: .leading, spacing: 0) {
                    Text("Audio Router")
                        .font(.system(size: 14, weight: .semibold))
                    Text(subtitle)
                        .font(.caption).foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Open Audio Router")
            Spacer()
            if let warning = permissionWarning {
                Button {
                    // Permissions live only in the main window now (issue #57); land on
                    // that pane rather than whatever was last selected.
                    store.selectedMainPane = .permissions
                    openMainWindow(openWindow)
                } label: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
                .buttonStyle(.plain)
                .help(warning)
                .accessibilityLabel(warning)
            }
        }
    }

    /// Tooltip for the header warning triangle, or `nil` when both permissions are
    /// granted (triangle hidden). Warns on a missing audio-capture grant (routing dead)
    /// and/or a missing Accessibility grant (volume-key hotkeys dead), wording varying
    /// by which is absent.
    private var permissionWarning: String? {
        switch (store.permissions.audioCapture, store.permissions.accessibility) {
        case (true, true):   return nil
        case (false, true):  return "Screen & System Audio Recording permission is needed to route audio — click to fix"
        case (true, false):  return "Accessibility permission is needed for the volume-key hotkeys — click to fix"
        case (false, false): return "Screen & System Audio Recording and Accessibility permissions are needed — click to fix"
        }
    }

    private var emptyState: some View {
        Button {
            openMainWindow(openWindow)
        } label: {
            HStack(spacing: 11) {
                RouterMark(tint: Brand.accent.opacity(0.85), accent: Brand.signal)
                    .frame(width: 26, height: 26)
                VStack(alignment: .leading, spacing: 2) {
                    Text("No routes yet").font(.subheadline.weight(.medium))
                    Text("Send an app's audio to any output device.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 10).padding(.horizontal, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .background(Brand.wash(), in: RoundedRectangle(cornerRadius: Brand.radiusControl, style: .continuous))
        }
        .buttonStyle(.plain)
        .help("Open Audio Router to add your first route")
    }

    /// Shown when routes are configured but none of their apps are running, so the
    /// active-only list is empty. Distinguishes "you have idle routes" from the truly
    /// empty `emptyState` ("no routes yet"), so a hidden route never reads as lost.
    private var idleState: some View {
        Button {
            openMainWindow(openWindow)
        } label: {
            HStack(spacing: 11) {
                Image(systemName: "moon.zzz")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 26, height: 26)
                VStack(alignment: .leading, spacing: 2) {
                    Text("No apps running").font(.subheadline.weight(.medium))
                    Text("Routes appear here when their app is running. Manage every route in the main window.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 10).padding(.horizontal, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .background(Brand.wash(), in: RoundedRectangle(cornerRadius: Brand.radiusControl, style: .continuous))
        }
        .buttonStyle(.plain)
        .help("Open Audio Router to manage every route")
    }
}

/// A compact dropdown row for a configured route whose output device is disconnected.
/// Dimmed and control-free (no live engine); rebuilds automatically when the device
/// returns, and can be removed. See `AudioRouter.suspendedRoutes`.
private struct SuspendedRouteRowCompact: View {
    @Environment(AppStore.self) private var store
    let route: AudioRouter.SuspendedRoute

    var body: some View {
        HStack(spacing: 9) {
            AppIcon(bundleID: route.bundleID, name: route.displayName, size: 22)
            VStack(alignment: .leading, spacing: 1) {
                Text(route.displayName)
                    .font(.system(size: 13, weight: .semibold)).lineLimit(1)
                HStack(spacing: 4) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 9))
                    Text("Device disconnected · \(route.deviceName)")
                        .font(.system(size: 10)).lineLimit(1)
                }
                .foregroundStyle(.orange)
            }
            Spacer(minLength: 6)
            Button(role: .destructive) {
                store.router.removeSuspendedRoute(id: route.id)
            } label: {
                Image(systemName: "trash").font(.system(size: 11)).foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .help("Remove route")
            .accessibilityLabel("Remove route for \(route.displayName)")
        }
        .opacity(0.6)
        .padding(11)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: Brand.radiusControl, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Brand.radiusControl, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.5), lineWidth: 1)
        )
    }
}

/// A menu-style full-width tappable row with hover highlight.
private struct MenuActionRow: View {
    let title: String
    let systemImage: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: systemImage)
                    .font(.system(size: 13))
                    .foregroundStyle(hovering ? AnyShapeStyle(Brand.accent) : AnyShapeStyle(.secondary))
                    .frame(width: 18)
                Text(title).font(.system(size: 13))
                Spacer()
            }
            .padding(.vertical, 6)
            .padding(.horizontal, 8)
            .contentShape(Rectangle())
            .background(hovering ? AnyShapeStyle(Brand.wash(.primary, 0.06)) : AnyShapeStyle(.clear),
                        in: RoundedRectangle(cornerRadius: Brand.radiusChip, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

/// A Profiles-list row: the leading area applies the profile (checkmark = active), with
/// always-visible rename (pencil) and delete (trash) affordances so neither is hidden behind
/// a context menu (issue #53).
private struct ProfileMenuRow: View {
    let name: String
    let isActive: Bool
    let apply: () -> Void
    let rename: () -> Void
    let delete: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 9) {
            Button(action: apply) {
                HStack(spacing: 9) {
                    Image(systemName: "square.stack.3d.up")
                        .font(.system(size: 13))
                        .foregroundStyle(hovering ? AnyShapeStyle(Brand.accent) : AnyShapeStyle(.secondary))
                        .frame(width: 18)
                    Text(name).font(.system(size: 13))
                    Spacer(minLength: 6)
                    Image(systemName: isActive ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 13))
                        .foregroundStyle(isActive ? AnyShapeStyle(Brand.accent) : AnyShapeStyle(.tertiary))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Apply the “\(name)” profile")

            Button(action: rename) {
                Image(systemName: "pencil").font(.system(size: 12))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("Rename “\(name)”")

            Button(action: delete) {
                Image(systemName: "trash").font(.system(size: 12))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("Delete “\(name)”")
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 8)
        .background(hovering ? AnyShapeStyle(Brand.wash(.primary, 0.06)) : AnyShapeStyle(.clear),
                    in: RoundedRectangle(cornerRadius: Brand.radiusChip, style: .continuous))
        .onHover { hovering = $0 }
    }
}

/// A menu-style row that reads as a checkable setting (trailing on/off indicator).
private struct MenuToggleRow: View {
    let title: String
    let systemImage: String
    let isOn: Bool
    var help: String? = nil
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        let row = Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: systemImage)
                    .font(.system(size: 13))
                    .foregroundStyle(hovering ? AnyShapeStyle(Brand.accent) : AnyShapeStyle(.secondary))
                    .frame(width: 18)
                Text(title).font(.system(size: 13))
                Spacer()
                Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 13))
                    .foregroundStyle(isOn ? AnyShapeStyle(Brand.accent) : AnyShapeStyle(.tertiary))
            }
            .padding(.vertical, 6)
            .padding(.horizontal, 8)
            .contentShape(Rectangle())
            .background(hovering ? AnyShapeStyle(Brand.wash(.primary, 0.06)) : AnyShapeStyle(.clear),
                        in: RoundedRectangle(cornerRadius: Brand.radiusChip, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        // Attach the help tag only when there is text: `.help("")` still installs an
        // (empty) macOS tooltip; only omitting the modifier truly removes it.
        if let help {
            row.help(help)
        } else {
            row
        }
    }
}
