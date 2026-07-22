import SwiftUI
import AppKit

/// Flow for adding a route: pick an app (currently-playing apps first, then other
/// running apps), choose an output device and an initial volume.
struct AddAppSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    @State private var selection: String?
    @State private var deviceUID: String = ""
    // The UID the sheet auto-selected on open (see .onAppear below), captured so the
    // "Pre-selected…" caption can tell an untouched default from a deliberate pick.
    @State private var initialDeviceUID: String?
    // Whether that seed actually landed on a non-built-in device, vs. falling back to
    // the first device (built-in) because no external output exists — so the caption
    // doesn't claim "non-built-in" when the seed was really "only available output".
    @State private var initialSeedWasNonBuiltIn = false
    @State private var volume: Float = 1.0
    @State private var search: String = ""
    @State private var installedApps: [InstalledAppInfo] = []
    /// True while the macOS-26 installed-apps disk scan is running, so the list can show a
    /// "Scanning…" row instead of an empty section (no section yet vs. no installed apps).
    @State private var installedLoading = false
    /// Set when `addRoute` throws on submit: shown as an inline banner and the sheet stays
    /// open so the user can fix the cause (e.g. grant the permission) and retry.
    @State private var errorMessage: String?
    @FocusState private var searchFocused: Bool

    private struct Candidate: Identifiable, Hashable {
        let id: String        // appIdentifier passed to addRoute (bundleID preferred)
        let name: String
        let bundleID: String?
        var isWebApp: Bool = false
        /// Set to the browser's friendly name ("Google Chrome") when this is a Chromium
        /// installed web app, whose audio can't be isolated — picking it routes the whole
        /// browser. Drives the warning tag/footnote so the user knows before choosing.
        var routesAllOf: String? = nil
        /// A known voice/video call app (Discord/Zoom/Teams/…). Routing one invites echo and
        /// feedback during calls and screen sharing, so the picker warns (but still allows it).
        var isCommsApp: Bool = false
    }

    private enum RowStatus { case playing, running, installed }

    /// Currently-playing apps. A Safari web app's audio is produced by a WebKit helper the
    /// OS names "YouTube Graphics and Media" with the generic `com.apple.WebKit.GPU` id;
    /// `AudioProcessInfo` re-attributes it to the owning web app, so we surface the clean
    /// "YouTube" name and route on the stable `com.apple.Safari.WebApp.<UUID>` id. Because
    /// that id equals the web-app shell's, the idle shell in "Running apps" dedups away —
    /// leaving exactly one "YouTube" row instead of a scary helper plus a dead shell.
    private var playing: [Candidate] {
        store.router.currentAudioProcesses.map {
            Candidate(id: $0.webAppBundleID ?? $0.bundleID ?? $0.name,
                      name: $0.displayName,
                      bundleID: $0.webAppBundleID ?? $0.bundleID,
                      isWebApp: $0.isWebApp,
                      isCommsApp: ProcessDetector.isCommunicationsApp($0.webAppBundleID ?? $0.bundleID))
        }
    }

    private var running: [Candidate] {
        let playingIDs = Set(playing.map(\.id))
        let selfBundle = Bundle.main.bundleIdentifier
        return NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.localizedName != nil && $0.bundleIdentifier != selfBundle }
            .map { Candidate(id: $0.bundleIdentifier ?? ($0.localizedName ?? ""), name: $0.localizedName ?? "Unknown",
                             bundleID: $0.bundleIdentifier,
                             routesAllOf: ProcessDetector.chromiumBrowserName(forWebApp: $0.bundleIdentifier ?? ""),
                             isCommsApp: ProcessDetector.isCommunicationsApp($0.bundleIdentifier)) }
            .filter { !$0.id.isEmpty && !playingIDs.contains($0.id) }
            .sorted { $0.name.lowercased() < $1.name.lowercased() }
    }

    /// Installed-but-not-running apps, so a route can be pre-configured before the app
    /// launches. Only surfaced on macOS 26+ (the view gates the section), where the
    /// engine's bundle-ID tap attaches when the app eventually plays. De-duplicated by
    /// bundle ID against the lists above *and* apps that already have a route (so a
    /// pre-configured-but-still-idle app doesn't reappear here); each carries its bundle
    /// ID as the identifier so `addRoute` takes the bundle-ID tap path. Bundle IDs are
    /// compared original-case — `ActiveRoute.bundleID` and `InstalledAppInfo.bundleID` are
    /// both stored as-is (only `activeRoutes`' dictionary key is lowercased).
    private var installed: [Candidate] {
        let routed = Set(store.router.routes.compactMap(\.bundleID))
        let taken = Set(playing.map(\.id)).union(running.map(\.id)).union(routed)
        return InstalledAppEnumerator.candidates(from: installedApps, excludingIDs: taken)
            .map { Candidate(id: $0.bundleID, name: $0.name, bundleID: $0.bundleID,
                             routesAllOf: ProcessDetector.chromiumBrowserName(forWebApp: $0.bundleID),
                             isCommsApp: ProcessDetector.isCommunicationsApp($0.bundleID)) }
    }

    private func filtered(_ list: [Candidate]) -> [Candidate] {
        guard !search.isEmpty else { return list }
        let q = search.lowercased()
        return list.filter { $0.name.lowercased().contains(q) || ($0.bundleID?.lowercased().contains(q) ?? false) }
    }

    var body: some View {
        // Filter each section once per render (used by both the section guard and its
        // ForEach), and track which ids are actually visible so a selection hidden by the
        // search field can't be silently submitted.
        let visiblePlaying = filtered(playing)
        let visibleRunning = filtered(running)
        let visibleInstalled = filtered(installed)
        let visibleIDs = Set(visiblePlaying.map(\.id) + visibleRunning.map(\.id) + visibleInstalled.map(\.id))
        let selectionVisible = selection.map(visibleIDs.contains) ?? false
        // The browser a selected Chromium web app would route in full (nil otherwise), used
        // to surface a plain-language warning before the user commits to the route.
        let selectedBrowser = selection.flatMap { id in
            (visiblePlaying + visibleRunning + visibleInstalled).first { $0.id == id }?.routesAllOf
        }
        // Whether the selected app is a known call/meeting app, to warn about echo/feedback.
        let selectedIsCommsApp = selection.flatMap { id in
            (visiblePlaying + visibleRunning + visibleInstalled).first { $0.id == id }?.isCommsApp
        } ?? false

        return VStack(spacing: 0) {
            HStack(spacing: 10) {
                BrandBadge(size: 26)
                VStack(alignment: .leading, spacing: 0) {
                    Text("Add a Route").font(.headline)
                    Text("Choose an app, then where its audio should go.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(16)

            Divider()

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search apps", text: $search)
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
            }
            .padding(.horizontal, 16).padding(.vertical, 8)

            Divider()

            List(selection: $selection) {
                if !visiblePlaying.isEmpty {
                    Section("Playing now") {
                        ForEach(visiblePlaying) { candidateRow($0, status: .playing) }
                    }
                }
                if !visibleRunning.isEmpty {
                    Section("Running apps") {
                        ForEach(visibleRunning) { candidateRow($0, status: .running) }
                    }
                }
                if #available(macOS 26.0, *), !visibleInstalled.isEmpty {
                    Section("Installed apps") {
                        ForEach(visibleInstalled) { candidateRow($0, status: .installed) }
                    }
                } else if #available(macOS 26.0, *), installedLoading {
                    Section("Installed apps") {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Scanning installed apps…").foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .listStyle(.inset)
            .environment(\.defaultMinListRowHeight, 36)

            if #unavailable(macOS 26.0) {
                Text("Pre-configuring apps that aren't running requires macOS 26.")
                    .font(.caption2).foregroundStyle(.tertiary)
                    .padding(.horizontal, 16).padding(.bottom, 6)
            }

            Divider()

            VStack(spacing: 12) {
                if let errorMessage {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.octagon.fill").foregroundStyle(.red)
                        Text(errorMessage)
                        Spacer(minLength: 0)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10).padding(.vertical, 8)
                    .background(Brand.wash(.red, 0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                if let browser = selectedBrowser {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        Text("\(browser) can't isolate individual web apps — this routes all of \(browser)'s audio.")
                        Spacer(minLength: 0)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10).padding(.vertical, 8)
                    .background(Brand.wash(.orange, 0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                if selectedIsCommsApp {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.bubble.fill").foregroundStyle(.orange)
                        Text("Call & meeting apps can cause echo or feedback during calls and screen sharing — routing them usually isn't needed.")
                        Spacer(minLength: 0)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10).padding(.vertical, 8)
                    .background(Brand.wash(.orange, 0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                HStack {
                    Label("Output", systemImage: "speaker.wave.2.fill")
                        .foregroundStyle(.secondary)
                        .frame(width: 84, alignment: .leading)
                    Picker("", selection: $deviceUID) {
                        // "Follow system default" — the new route rides wherever the OS
                        // sends sound, re-resolving when the default output changes.
                        Text("System Default").tag(RouteConfig.systemDefaultUID)
                        Divider()
                        ForEach(store.devices, id: \.uid) { Text($0.name).tag($0.uid) }
                    }
                    .labelsHidden()
                }
                HStack {
                    Spacer().frame(width: 84)
                    Text(deviceUID == RouteConfig.systemDefaultUID
                         ? "Follows your Mac's current output device — switches automatically when you change speakers (e.g. AirPods)."
                         : (!deviceUID.isEmpty && deviceUID == initialDeviceUID)
                           ? (initialSeedWasNonBuiltIn
                               ? "Pre-selected to your first non-built-in device; pick a different one above."
                               : "Pre-selected to your only available output; pick a different one above.")
                           : " ")
                        .font(.caption2).foregroundStyle(.tertiary)
                    Spacer(minLength: 0)
                }
                HStack {
                    Label("Volume", systemImage: "dial.medium")
                        .foregroundStyle(.secondary)
                        .frame(width: 84, alignment: .leading)
                    // New routes start capped at 100%; the per-app "Allow 200%"
                    // checkbox in the Routes pane unlocks boosting after adding.
                    Slider(value: $volume, in: 0...1)
                    Text("\(Int((volume * 100).rounded()))%")
                        .font(.callout.monospacedDigit())
                        .frame(width: 48, alignment: .trailing)
                }
                HStack {
                    Spacer().frame(width: 84)
                    Text("Caps at 100%. Turn on “Allow 200%” on the route row after adding to boost.")
                        .font(.caption2).foregroundStyle(.tertiary)
                    Spacer(minLength: 0)
                }
                HStack {
                    Spacer()
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button("Add Route") { add() }
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(.borderedProminent)
                        .disabled(!selectionVisible || deviceUID.isEmpty)
                }
            }
            .padding(16)
        }
        .frame(width: 480, height: 560)
        .onAppear {
            store.refreshDevices()
            if deviceUID.isEmpty {
                let nonBuiltIn = store.devices.first(where: { !$0.isBuiltIn })?.uid
                let seeded = nonBuiltIn ?? store.devices.first?.uid ?? ""
                deviceUID = seeded
                initialDeviceUID = seeded
                initialSeedWasNonBuiltIn = nonBuiltIn != nil
            }
            searchFocused = true
            // The picker's "Playing now" / running sections read the live process snapshot,
            // so keep it on the fast poll while the sheet is up.
            store.setProcessMonitorFast(true, reason: "addSheet")
        }
        .onDisappear { store.setProcessMonitorFast(false, reason: "addSheet") }
        .onChange(of: selection) { errorMessage = nil } // a new pick clears a stale failure
        .onChange(of: deviceUID) { _, newValue in
            // A deliberate move away from the seeded device permanently retires the
            // "Pre-selected…" caption — returning to that same UID later is a fresh
            // pick, not the untouched default, and shouldn't relabel itself.
            if let initial = initialDeviceUID, newValue != initial {
                initialDeviceUID = nil
            }
        }
        .task {
            // Scan installed apps once per open, off the main thread. Only needed on
            // macOS 26+, where a bundle-ID tap can pre-attach to a not-yet-running app.
            if #available(macOS 26.0, *), installedApps.isEmpty {
                installedLoading = true
                installedApps = await Task.detached(priority: .userInitiated) {
                    InstalledAppEnumerator.list()
                }.value
                installedLoading = false
            }
        }
    }

    @ViewBuilder
    private func candidateRow(_ candidate: Candidate, status: RowStatus) -> some View {
        HStack(spacing: 10) {
            AppIcon(bundleID: candidate.bundleID, name: candidate.name, size: 22)
            Text(candidate.name)
            if candidate.isWebApp { statusTag("safari", "web app", .secondary) }
            if let browser = candidate.routesAllOf { statusTag("exclamationmark.triangle.fill", "all of \(browser)", .orange) }
            if candidate.isCommsApp { statusTag("exclamationmark.bubble.fill", "call app", .orange) }
            Spacer()
            switch status {
            case .playing:   statusTag("waveform", "playing", Brand.signal)
            case .installed: statusTag("moon.zzz", "not running", .secondary)
            case .running:   EmptyView()
            }
        }
        .tag(candidate.id)
    }

    private func statusTag(_ symbol: String, _ text: String, _ color: Color) -> some View {
        HStack(spacing: 4) {
            Image(systemName: symbol)
            Text(text)
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(color)
        .padding(.horizontal, 7).padding(.vertical, 2)
        .background(Brand.wash(color, 0.15), in: Capsule())
    }

    private func add() {
        guard let id = selection, !deviceUID.isEmpty else { return }
        do {
            _ = try store.router.addRoute(appIdentifier: id, deviceUIDOrName: deviceUID, volume: volume)
            dismiss()
        } catch {
            // Keep the sheet open so the user can act on the message (grant the permission,
            // pick a different device) and retry without re-picking the app.
            errorMessage = AppStore.routeErrorMessage(error)
        }
    }
}
