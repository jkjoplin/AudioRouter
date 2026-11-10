import SwiftUI
import AppKit

/// The Settings scene. Holds app-level preferences (General), the Calls/Discord focus
/// flow, an audio-quality explainer, and About. Hotkeys and Permissions live *only* in
/// the main window (issue #57) — the General tab deep-links to them there instead of
/// rendering duplicate copies here.
struct SettingsView: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        @Bindable var store = store
        // Selection-bound so the menu bar can deep-link to a specific pane (e.g. Calls).
        TabView(selection: $store.selectedSettingsTab) {
            GeneralSettingsView()
                .environment(store)
                .tabItem { Label("General", systemImage: "gearshape") }
                .tag(SettingsTab.general)

            CallsSettingsView()
                .environment(store)
                .tabItem { Label("Calls", systemImage: "phone.arrow.up.right") }
                .tag(SettingsTab.calls)

            AudioQualityView()
                .tabItem { Label("Audio Quality", systemImage: "waveform") }
                .tag(SettingsTab.audioQuality)

            HelpSettingsView()
                .environment(store)
                .tabItem { Label("Help", systemImage: "questionmark.circle") }
                .tag(SettingsTab.help)

            AboutView()
                .tabItem { Label("About", systemImage: "info.circle") }
                .tag(SettingsTab.about)
        }
        .frame(width: 580, height: 500)
    }
}

/// "General" tab: app-level preferences — launch at login and the resting island.
private struct GeneralSettingsView: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("General").font(.title2.bold())
                    Text("How Audio Router starts and runs.")
                        .font(.callout).foregroundStyle(.secondary)
                }

                GroupBox {
                    VStack(alignment: .leading, spacing: 8) {
                        Toggle(isOn: Binding(get: { store.launchAtLogin },
                                             set: { store.setLaunchAtLogin($0) })) {
                            Label("Launch Audio Router at login", systemImage: "power").font(.headline)
                        }
                        Text("Starts Audio Router automatically when you log in and keeps it in the menu bar, so your routes and volume hotkeys are ready without launching it yourself. It stays out of the Dock.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(6)
                }

                GroupBox {
                    VStack(alignment: .leading, spacing: 8) {
                        Toggle(isOn: Binding(get: { store.showsRestingIsland },
                                             set: { store.showsRestingIsland = $0 })) {
                            Label("Show the island at rest", systemImage: "capsule.fill").font(.headline)
                        }
                        Text("The island is the small pill under the menu bar. At rest it shows when routed audio is playing. When this is off, the island stays hidden until a volume change or a call opens it.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(6)
                }

                ProfilesSettingsSection()

                MainWindowLinksSection()
            }
            .padding(20)
        }
        // The login-item status can be changed in System Settings outside the app;
        // re-read it whenever this pane appears so the toggle stays truthful.
        .onAppear { store.refreshLaunchAtLogin() }
    }
}

/// Deep-links to the Volume Hotkeys and Permissions panes, which live in the main window
/// (issue #57 — one canonical home each, not duplicated here). A user who opens Settings
/// looking for them lands on a signpost instead of a dead end. `requestMainWindow()` uses
/// the registered `openWindow` bridge (the Settings scene has its own `openWindow`
/// environment, but the store-registered one already handles bringing an accessory app's
/// window forward + activating), and `selectedMainPane` is set first so the main window
/// reads the target pane on appear — including the cold path where it isn't open yet.
private struct MainWindowLinksSection: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                Label("Hotkeys & Permissions", systemImage: "arrow.up.forward.square")
                    .font(.headline)
                Text("Volume hotkeys and system permissions are managed in the main window.")
                    .font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    Button {
                        store.selectedMainPane = .hotkeys
                        store.requestMainWindow()
                    } label: {
                        Label("Volume Hotkeys…", systemImage: "keyboard")
                    }
                    Button {
                        store.selectedMainPane = .permissions
                        store.requestMainWindow()
                    } label: {
                        Label("Permissions…", systemImage: "lock.shield")
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(6)
        }
    }
}

/// The full profile-management surface (issue #53): a definition, the saved-profile list with
/// per-row apply / rename / delete, and a "save current routes" field. The menu-bar list stays
/// the quick-apply surface; this is where profiles are explained and edited.
private struct ProfilesSettingsSection: View {
    @Environment(AppStore.self) private var store
    @State private var newName = ""
    @State private var renaming: String? = nil
    @State private var renameText = ""
    /// Failure caption for the rename editor (cleared on edit/cancel), shown when the store
    /// refuses the rename (e.g. a name collision) instead of silently closing the editor.
    @State private var renameError: String? = nil

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                Label("Presets", systemImage: "square.stack.3d.up").font(.headline)
                Text("A preset is a snapshot of which apps go to which devices. Save your current routes as a preset, then apply it later to restore the whole setup at once. (Assistant profiles are different: they describe where kinds of audio belong.)")
                    .font(.caption).foregroundStyle(.secondary)

                let names = store.profileNames
                if names.isEmpty {
                    Text("No saved presets yet.")
                        .font(.callout).foregroundStyle(.tertiary)
                        .padding(.vertical, 2)
                } else {
                    VStack(spacing: 6) {
                        ForEach(names, id: \.self) { name in profileRow(name) }
                    }
                }

                Divider().opacity(0.5)

                HStack(spacing: 8) {
                    TextField("New preset name", text: $newName)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(saveCurrent)
                    Button("Save current routes") { saveCurrent() }
                        .disabled(newName.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(6)
        }
    }

    @ViewBuilder
    private func profileRow(_ name: String) -> some View {
        let isActive = store.activeProfileName?.lowercased() == name.lowercased()
        HStack(spacing: 8) {
            Image(systemName: isActive ? "checkmark.circle.fill" : "square.stack.3d.up")
                .foregroundStyle(isActive ? AnyShapeStyle(Brand.accent) : AnyShapeStyle(.secondary))
                .frame(width: 18)

            if renaming?.lowercased() == name.lowercased() {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        TextField("Name", text: $renameText)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { commitRename(original: name) }
                            .onChange(of: renameText) { renameError = nil } // edit clears a stale failure
                        Button("Save") { commitRename(original: name) }
                            .disabled(renameText.trimmingCharacters(in: .whitespaces).isEmpty)
                        Button("Cancel") { renaming = nil; renameError = nil }
                    }
                    if let renameError {
                        Text(renameError)
                            .font(.caption).foregroundStyle(.red)
                    }
                }
            } else {
                Text(name)
                Spacer(minLength: 6)
                Button("Apply") { store.applyProfile(named: name) }
                    .help("Restore the routes saved in “\(name)”")
                Button {
                    renameText = name
                    renameError = nil
                    renaming = name
                } label: { Image(systemName: "pencil") }
                    .help("Rename “\(name)”")
                Button(role: .destructive) { store.deleteProfile(named: name) } label: {
                    Image(systemName: "trash")
                }
                .help("Delete “\(name)”")
            }
        }
    }

    private func saveCurrent() {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        store.saveProfile(named: trimmed)
        newName = ""
    }

    /// Commit the inline rename. No-op on an empty name (the Save button is also disabled).
    /// On refusal (e.g. a name collision) the editor **stays open** with an inline caption
    /// rather than silently closing (issue: rename-collision silent no-op).
    private func commitRename(original: String) {
        let trimmed = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if store.renameProfile(from: original, to: trimmed) {
            renaming = nil
            renameError = nil
        } else {
            renameError = "Couldn't rename — name may already be in use"
        }
    }
}

/// "Calls" tab: how the focus flow makes room for a call (duck vs pause), the auto-pause
/// toggle, and the opt-in Discord voice-occupancy connection.
private struct CallsSettingsView: View {
    @Environment(AppStore.self) private var store
    @State private var secretInput = ""
    @State private var secretSaved = DiscordSecretStore.get(account: DiscordSecretStore.clientSecret) != nil
    @State private var secretSaveFailed = false

    var body: some View {
        @Bindable var store = store
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Calls & Focus").font(.title2.bold())
                    Text("What happens to your routed audio when you're on a call.")
                        .font(.callout).foregroundStyle(.secondary)
                }

                // The assistant's call priority supersedes the duck/pause flow below while it
                // is on (AppStore's auto-pause paths early-return). Say so, instead of leaving
                // settings that silently do nothing.
                if store.listening.configuration.enabled {
                    HStack(alignment: .top, spacing: 10) {
                        IconTile(symbol: "sparkles", tint: Brand.accent, size: 28, filled: true)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("The Assistant is handling calls").font(.headline)
                            Text("While it's on, its call priority replaces the automatic duck/pause below. Gather and Discord still feed it call signals. The manual Duck/Pause action keeps working.")
                                .font(.caption).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            Button("Open Assistant Settings") {
                                store.selectedMainPane = .listening
                                store.assistantTab = .advanced
                                store.requestMainWindow()
                            }
                            .buttonStyle(.link)
                            .font(.caption)
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Brand.accent.opacity(0.09)))
                }

                GroupBox {
                    VStack(alignment: .leading, spacing: 10) {
                        Label("Making room for a call", systemImage: "speaker.wave.2")
                            .font(.headline)
                        Picker("When a call starts", selection: $store.focusAction) {
                            Text("Duck (lower volume)").tag(FocusAction.duck)
                            Text("Pause / mute").tag(FocusAction.pause)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        if store.focusAction == .duck {
                            HStack(spacing: 10) {
                                Text("Lower others to \(Int((store.duckLevel * 100).rounded()))%")
                                    .font(.callout).foregroundStyle(.secondary)
                                    .frame(width: 150, alignment: .leading)
                                Slider(value: $store.duckLevel, in: 0.05...1.0)
                                    .accessibilityLabel("Duck level")
                                    .accessibilityValue("\(Int((store.duckLevel * 100).rounded())) percent")
                            }
                            // Keyed on routes actually ducked right now — `isFocusPaused`
                            // also covers pause-mode sessions (paused players + mutes),
                            // where dragging this slider changes nothing audible.
                            if store.router.routes.contains(where: { $0.isDucked }) {
                                Text("Ducking is active — drag to hear the level live.")
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                        Text(store.focusAction == .duck
                             ? "Other routes are lowered (still audible) and restored when the call ends."
                             : "Scriptable players (Spotify/Music/VLC/QuickTime) are paused; everything else is muted.")
                            .font(.caption).foregroundStyle(.secondary)
                        // Applies to both modes — pauseAllRoutes() skips comms apps before
                        // branching on duck vs. pause, so this isn't duck-only behavior.
                        Text("Call apps you're routing (Gather, Discord, Zoom, Teams, …) stay at full volume — this only touches everything else, so it can't silence the call it's making room for.")
                            .font(.caption2).foregroundStyle(.tertiary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(6)
                }

                GroupBox {
                    VStack(alignment: .leading, spacing: 8) {
                        Toggle(isOn: $store.autoPauseDuringCalls) {
                            Label(store.focusAction == .duck
                                      ? "Auto-duck during calls" : "Auto-pause during calls",
                                  systemImage: "phone.arrow.up.right").font(.headline)
                        }
                        Text("Detects a communications app producing audio (Zoom, Teams, Discord, …) and applies the action above. A routed call app, including Gather, is left untouched. Connect Gather below to duck only while you're actually in a conversation there, or Discord for voice-channel occupancy.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(6)
                }

                GroupBox {
                    VStack(alignment: .leading, spacing: 10) {
                        Toggle(isOn: Binding(get: { store.connectGather },
                                             set: { store.setGatherConnected($0) })) {
                            Label("Connect Gather", systemImage: "person.2").font(.headline)
                        }
                        Text(store.gather.statusText)
                            .font(.callout)
                            .foregroundStyle(store.gather.isConnected ? Color.green : Color.secondary)
                        if let email = store.gather.accountEmail, !email.isEmpty {
                            Text(email).font(.caption).foregroundStyle(.secondary)
                        }
                        if store.gather.spaces.count > 1,
                           store.gather.spaces.contains(where: { $0.id == store.gatherSpaceID }) {
                            Picker("Office", selection: Binding(get: { store.gatherSpaceID },
                                                               set: { store.selectGatherSpace($0) })) {
                                ForEach(store.gather.spaces) { space in
                                    Text(space.name).tag(space.id)
                                }
                            }
                            .pickerStyle(.menu)
                        }
                        Button("Refresh login from Gather") { store.refreshGatherLogin() }
                            .font(.caption)
                        Text("Uses the Gather account already signed in on this Mac. Read-only — it watches who you're standing with and never moves your avatar. With the switch above turned on, other routes duck or pause only while at least one other person is in that conversation. Music stays up when you're alone, Busy, or in a focus area.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(6)
                }

                GroupBox {
                    VStack(alignment: .leading, spacing: 10) {
                        // Gated on the store's live check (client ID set + secret in Keychain),
                        // matching the menu bar's "Connect Discord" row — a stray tap can't flip
                        // an opt-in that startDiscordIfEnabled would immediately ignore.
                        // The OFF transition must always work, even if config went incomplete
                        // (cleared client ID / lost Keychain secret) while connectDiscord was
                        // already true — otherwise the toggle is stuck ON with no way to turn
                        // it off. Only the ON transition is gated on isDiscordConfigured.
                        Toggle(isOn: Binding(get: { store.connectDiscord },
                                             set: { newValue in
                                                 if newValue && !store.isDiscordConfigured { return }
                                                 store.setDiscordConnected(newValue)
                                             })) {
                            Label("Connect Discord (team)", systemImage: "bubble.left.and.bubble.right").font(.headline)
                        }
                        .disabled(!store.isDiscordConfigured && !store.connectDiscord)
                        .help(store.isDiscordConfigured
                              ? "Connect to Discord for voice-channel occupancy"
                              : store.connectDiscord
                                ? "Config is incomplete — turn off, or set your Application (client) ID and Client secret below to reconnect"
                                : "Set your Application (client) ID and Client secret below first")
                        Text(store.discord.isConnected || store.isDiscordConfigured
                             ? store.discord.statusText
                             : "Set your Application (client) ID and Client secret below to enable this.")
                            .font(.callout)
                            .foregroundStyle(store.discord.isConnected ? Color.green : Color.secondary)

                        // Two setup paths (team decision, 2026-07-21): the shared team app is
                        // the default — Discord RPC only accepts connections from the app's
                        // owner/Team members, so credentials alone aren't enough; the coworker
                        // must also accept a Team invite. BYO stays as the advanced fallback.
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Quick setup — shared team app").font(.caption.bold())
                            Text("1. Ask the app owner for a Discord developer-team invite and accept it (your Discord account needs two-factor auth — Teams require it).")
                            Text("2. Paste the team's Application (client) ID and Client secret below (the owner shares both).")
                            Text("3. Turn on Connect Discord above, then approve the consent dialog that appears in Discord.")
                        }
                        .font(.caption2).foregroundStyle(.secondary)

                        DisclosureGroup {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("1. Register your own app in the Discord Developer Portal — you're its owner, so no team invite is needed.")
                                Text("2. On its OAuth2 tab, add redirect URI http://localhost (exactly).")
                                Text("3. Paste its Application (client) ID and Client secret below, then turn on Connect Discord above.")
                                Link("Discord Developer Portal", destination: URL(string: "https://discord.com/developers/applications")!)
                                    .font(.caption)
                                    .padding(.top, 2)
                            }
                            .font(.caption2).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, 4)
                        } label: {
                            Text("Advanced: create your own Discord app instead")
                                .font(.caption)
                        }

                        Link("Full setup guide", destination: URL(string: "https://github.com/jkjoplin/AudioRouter/blob/main/docs/discord-setup.md")!)
                            .font(.caption)

                        TextField("Application (client) ID", text: $store.discordClientID)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit {
                                // Restoring a client ID while the opt-in is already ON never
                                // used to reconnect on its own (startDiscordIfEnabled only ran
                                // from bootstrap / the toggle's ON transition) — the help text
                                // above promises a reconnect, so make it true. A no-op unless
                                // both are now satisfied; also a no-op if already connected.
                                if store.connectDiscord && store.isDiscordConfigured {
                                    store.startDiscordIfEnabled()
                                }
                            }
                        HStack {
                            SecureField("Client secret", text: $secretInput)
                                .textFieldStyle(.roundedBorder)
                            Button("Save") {
                                let ok = DiscordSecretStore.set(secretInput, account: DiscordSecretStore.clientSecret)
                                secretInput = ""
                                secretSaved = ok
                                secretSaveFailed = !ok
                                // Same reconnect-on-restore as the client ID field above.
                                if ok && store.connectDiscord && store.isDiscordConfigured {
                                    store.startDiscordIfEnabled()
                                }
                            }
                            .disabled(secretInput.isEmpty)
                        }
                        if secretSaved {
                            Label("Secret saved to Keychain", systemImage: "checkmark.seal")
                                .font(.caption).foregroundStyle(Color.green)
                        } else if secretSaveFailed {
                            Label("Couldn't save to Keychain", systemImage: "exclamationmark.triangle")
                                .font(.caption).foregroundStyle(Color.orange)
                        }
                        Text("Read-only. Requires the native Discord desktop client running. Ducks/pauses your other routes only when ≥2 people are in your voice channel.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(6)
                }
            }
            .padding(20)
        }
    }
}

private struct AudioQualityView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Audio Quality").font(.title2.bold())
                    Text("How routing affects your audio.").font(.callout).foregroundStyle(.secondary)
                }

                GroupBox {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("Transparent by default, tunable per route", systemImage: "waveform")
                            .font(.headline)
                        Text("The whole path is 32-bit float (higher precision than Spotify's 16/24-bit source). With EQ and balance left untouched and volume at or below 100%, the signal passes through unaltered — the app doesn't reduce quality on its own. Balance and the 3-band EQ are opt-in per route, from the Balance & EQ control on that route's row; turning them on is a deliberate choice to shape the sound, not a hidden default.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(6)
                }

                GroupBox {
                    VStack(alignment: .leading, spacing: 10) {
                        Label("Staying close to lossless", systemImage: "tuningfork")
                            .font(.headline)
                        bullet("Match sample rates — set your output device to 44.1 kHz (Spotify Lossless) in Audio MIDI Setup so macOS doesn't resample.")
                        bullet("Keep routed volume at or below 100% — lowering it is clean digital attenuation, but boosting above 100% can clip already-loud tracks.")
                        Button {
                            NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Utilities/Audio MIDI Setup.app"))
                        } label: {
                            Label("Open Audio MIDI Setup", systemImage: "dial.medium")
                        }
                        .padding(.top, 2)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(6)
                }

                Text("Strict bit-perfect lossless isn't guaranteed through macOS's shared audio path — a process tap captures audio after the system mixer, which resamples to the output device's rate (this is true of normal playback too). Matching sample rates gets you as close as the system allows.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(20)
        }
    }

    private func bullet(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "circle.fill").font(.system(size: 5)).padding(.top, 6).foregroundStyle(.tertiary)
            Text(text).font(.callout).foregroundStyle(.secondary)
        }
    }
}

/// "Help" tab: self-serve troubleshooting for the known rough edges (so a confused
/// coworker finds the fix here instead of pinging the maintainer), the setup-guide
/// re-run, updates, and the crash-diagnostics folder.
private struct HelpSettingsView: View {
    @Environment(AppStore.self) private var store
    private var updates: UpdateChecker { store.updates }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Help").font(.title2.bold())
                    Text("Common fixes, updates, and diagnostics.")
                        .font(.callout).foregroundStyle(.secondary)
                }

                GroupBox {
                    VStack(alignment: .leading, spacing: 10) {
                        Label("Updates", systemImage: "arrow.down.circle").font(.headline)
                        HStack(spacing: 10) {
                            Button("Check for Updates") { Task { await updates.check() } }
                                .disabled(updates.status == .checking)
                            updateStatusLine
                        }
                        Text("Running version \(UpdateChecker.currentVersion). The app also checks once a day on launch.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(6)
                }

                GroupBox {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("Setup guide", systemImage: "sparkles").font(.headline)
                        Text("Re-run the first-launch walkthrough (permissions, hotkeys, first route).")
                            .font(.caption).foregroundStyle(.secondary)
                        Button("Show Setup Guide Again") { store.restartOnboarding() }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(6)
                }

                GroupBox {
                    VStack(alignment: .leading, spacing: 10) {
                        Label("If something sounds wrong", systemImage: "wrench.adjustable").font(.headline)
                        helpItem("A route went silent after switching Bluetooth devices",
                                 "Bluetooth can renegotiate the audio format without ever leaving the device list, which the auto-heal can't see. Remove the route and add it again to rebuild it.")
                        helpItem("Permissions look granted but routing still fails",
                                 "If the app was launched from a terminal (swift run), macOS attributes the permission to the terminal instead. Launch audio-router.app from Finder or /Applications. And after granting Screen & System Audio Recording, quit and reopen — the grant only takes effect on a fresh launch.")
                        helpItem("A Safari web-app route stopped working",
                                 "Safari web apps are captured through a helper process that macOS sometimes recycles. Start the web app playing, then remove and re-add the route.")
                        helpItem("Routing a Chrome web app routes all of Chrome",
                                 "That's by design — Chromium funnels every tab and web app through one shared audio process, so the whole browser is the finest granularity macOS exposes.")
                        helpItem("A route says “Waiting to play”",
                                 "The app isn't producing audio yet. The route attaches automatically the moment it plays — nothing is broken.")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(6)
                }

                GroupBox {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("Diagnostics", systemImage: "stethoscope").font(.headline)
                        if let d = store.latestDiagnostics {
                            Text("Memory \(d.formattedFootprint) · CPU \(d.formattedCPU) · \(d.activeRouteCount) route\(d.activeRouteCount == 1 ? "" : "s")\(d.parkedRouteCount > 0 ? " (\(d.parkedRouteCount) idle)" : "")")
                                .font(.callout.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .help("Sampled every 30 seconds — the same numbers Activity Monitor shows for this app.")
                        }
                        Text("If the app crashes or hangs, macOS writes a report here. Attach the newest file when reporting a problem.")
                            .font(.caption).foregroundStyle(.secondary)
                        Button("Open Diagnostics Folder") {
                            let dir = CrashDiagnostics.reportsDirectory
                            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                            NSWorkspace.shared.open(dir)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(6)
                }
            }
            .padding(20)
        }
    }

    @ViewBuilder
    private var updateStatusLine: some View {
        switch updates.status {
        case .idle:
            EmptyView()
        case .checking:
            ProgressView().controlSize(.small)
        case .upToDate:
            Label("Up to date", systemImage: "checkmark.circle")
                .font(.caption).foregroundStyle(.secondary)
        case .updateAvailable(let version, let url):
            Link(destination: url) {
                Label("Version \(version) available — open release page", systemImage: "arrow.up.circle.fill")
            }
            .font(.caption)
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle")
                .font(.caption).foregroundStyle(.orange)
        }
    }

    private func helpItem(_ title: String, _ body: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.callout.weight(.medium))
            Text(body).font(.caption).foregroundStyle(.secondary)
        }
    }
}

private struct AboutView: View {
    private var version: String {
        let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        return v ?? "0.1.0"
    }

    var body: some View {
        VStack(spacing: 14) {
            Spacer()
            AppIconView()
                .frame(width: 112, height: 112)
            VStack(spacing: 4) {
                Text("Audio Router").font(.title.bold())
                Text("Version \(version)")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text("Per-app audio routing for macOS, built on Core Audio process taps.")
                .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                .frame(maxWidth: 320)
            Spacer()
            Text("Send any app to any output — and steer a device's volume from the keyboard.")
                .font(.caption).foregroundStyle(.tertiary).multilineTextAlignment(.center)
            // Issue #58e: the About tab had no way out to the repo or the (otherwise
            // unreferenced-from-UI) Discord setup doc.
            HStack(spacing: 16) {
                Link("GitHub Repo", destination: URL(string: "https://github.com/jkjoplin/AudioRouter")!)
                Link("Discord Setup Guide", destination: URL(string: "https://github.com/jkjoplin/AudioRouter/blob/main/docs/discord-setup.md")!)
            }
            .font(.caption)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(30)
    }
}
