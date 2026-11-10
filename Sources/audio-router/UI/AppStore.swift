import SwiftUI
import Observation
import os

/// Status of the two TCC permissions the app needs.
struct PermissionState: Equatable {
    var audioCapture = false  // Screen & System Audio Recording (process taps)
    var accessibility = false // consuming CGEventTap for the volume-key hotkeys
}

/// Transient HUD payload. A volume-key change leaves `callDetail` nil. A focus
/// duck or pause sets it, and the capsule switches to the call face.
struct HUDState: Equatable {
    var deviceName: String
    var level: Float // 0...1
    var muted: Bool
    var callDetail: String? = nil
}

/// What the focus flow ("make room for a call") does to other routes — chosen by the
/// user, governs both the manual "Pause/Duck all routes" action and the automatic
/// call/Discord trigger.
enum FocusAction: String, CaseIterable {
    case pause   // hard-pause scriptable players + mute the rest (the original behavior)
    case duck    // lower every other route's gain to `duckLevel`, still audible
}

/// Which Settings tab is shown. Bound to the Settings `TabView` selection so the menu
/// bar can deep-link into a specific pane (e.g. an unconfigured "Connect Discord" toggle
/// opens the Calls tab rather than silently flipping a no-op default).
///
/// Hotkeys and Permissions are deliberately absent (issue #57): they live *only* in the
/// main window now — the Settings General tab links to them there rather than duplicating
/// their content. Keeping the enum lenient/`Hashable` means a stale selection deep-linked
/// from an older build simply has no matching tag (the `TabView` shows its first tab), so
/// removing the cases can't crash.
enum SettingsTab: Hashable {
    case general, calls, audioQuality, help, about
}

/// Single source of truth for the UI. Owns the audio router, the hotkey engine,
/// the device + permission snapshots, and the hotkey bindings. Injected once via
/// `.environment(store)` and read with `@Environment(AppStore.self)`.
@MainActor
@Observable
final class AppStore {
    /// Shared instance so the app delegate (launch) and the SwiftUI scenes refer to
    /// the same store.
    static let shared = AppStore()

    private static let logger = Logger(subsystem: "audio-router", category: "AppStore")

    let router = AudioRouter()
    let hotkeys = HotkeyEngine()
    @ObservationIgnored lazy var listening = ListeningAssistant(store: self)

    var devices: [AudioDeviceInfo] = DeviceManager.listOutputDevices()
    var hotkeyBindings: [HotkeyBinding]
    var permissions = PermissionState()
    var hud: HUDState?

    /// The most recent hotkey binding to fire (id + time), published so the Hotkeys pane
    /// can briefly flash a "triggered" confirmation on the matching row. Set from
    /// `HotkeyEngine.onBindingTriggered` on the main thread; the row keys its flash on the
    /// timestamp so repeated presses re-trigger it.
    var lastHotkeyTrigger: HotkeyTrigger?

    struct HotkeyTrigger: Equatable {
        let bindingID: UUID
        let at: Date
    }

    /// Whether the one-time "hold a key + volume keys" coaching callout in the Hotkeys
    /// pane has been dismissed. This is UI chrome, not route/binding config, so it lives
    /// in `UserDefaults` rather than `AppConfig`. Seeded in `init`.
    var hasSeenHotkeyCoachMark: Bool {
        didSet { UserDefaults.standard.set(hasSeenHotkeyCoachMark, forKey: Self.hotkeyCoachMarkKey) }
    }
    private static let hotkeyCoachMarkKey = "hasSeenHotkeyCoachMark"

    /// Transient, human-readable error from a route retarget (changing a route's output
    /// device from the Routes pane or the menu dropdown). Views render it as a dismissible
    /// banner near the list; it auto-clears after a few seconds. See `reportRouteError`.
    var lastRouteError: String?
    private var routeErrorDismiss: Task<Void, Never>?

    /// A route just removed from the Routes pane, kept briefly so the UI can offer a
    /// one-tap "Undo". Holds the full `RouteConfig` (so restore preserves volume /
    /// boost / mute / device); cleared on undo or after a short timeout. See
    /// `removeRoute`, `undoRouteRemoval`.
    var lastRemovedRoute: RemovedRoute?
    private var removedRouteDismiss: Task<Void, Never>?

    struct RemovedRoute: Equatable {
        let config: RouteConfig
        var displayName: String { config.appName ?? config.appIdentifier }
    }

    /// The most recently finalized recording, kept briefly so the Routes pane can show a
    /// "Saved to Music/…" banner with a "Show in Finder" button (issue #28). Cleared on
    /// dismiss or after a short timeout.
    var lastSavedRecording: SavedRecording?
    private var savedRecordingDismiss: Task<Void, Never>?

    struct SavedRecording: Equatable {
        let url: URL
        let appName: String
    }

    /// Opt-in: automatically pause routed audio while a detected call/comms app is
    /// producing audio, and resume when the call ends. Off by default; backed by
    /// `UserDefaults` so the choice survives relaunch. See `evaluateAutoPause`.
    var autoPauseDuringCalls: Bool {
        didSet {
            UserDefaults.standard.set(autoPauseDuringCalls, forKey: Self.autoPauseKey)
            updateBackgroundCadence()
        }
    }
    private static let autoPauseKey = "autoPauseDuringCalls"

    /// What the focus flow does to make room for a call: hard-pause/mute (`.pause`) or
    /// gently lower other routes (`.duck`). Governs both the manual "Pause/Duck all
    /// routes" action and the automatic call/Discord trigger. Backed by `UserDefaults`.
    var focusAction: FocusAction {
        didSet { UserDefaults.standard.set(focusAction.rawValue, forKey: Self.focusActionKey) }
    }
    private static let focusActionKey = "focusAction"

    /// Keep the island's resting pill under the menu bar between events. Off hides the
    /// island until a volume change or a call opens it. On by default; backed by `UserDefaults`.
    var showsRestingIsland: Bool {
        didSet {
            UserDefaults.standard.set(showsRestingIsland, forKey: Self.restingIslandKey)
            hudController.setRestingVisible(showsRestingIsland)
        }
    }
    private static let restingIslandKey = "showsRestingIsland"

    /// In `.duck` mode, the level routes are lowered to (0...1). Mirrored into the router
    /// so `effectiveGain` applies it on the RT path. Backed by `UserDefaults`.
    var duckLevel: Double {
        didSet {
            UserDefaults.standard.set(duckLevel, forKey: Self.duckLevelKey)
            router.duckLevel = Float(duckLevel)
        }
    }
    private static let duckLevelKey = "duckLevel"

    /// Opt-in: read Discord voice-channel occupancy over the local RPC socket and use
    /// "≥2 people in my channel" as the auto-pause trigger (replacing the audio heuristic
    /// while connected). Team / allow-list only. See `DiscordRPCClient`.
    var connectDiscord: Bool {
        didSet { UserDefaults.standard.set(connectDiscord, forKey: Self.connectDiscordKey) }
    }
    private static let connectDiscordKey = "connectDiscord"

    /// The Discord application (client) ID for the RPC handshake. Non-secret; the matching
    /// client secret lives in the Keychain (`DiscordSecretStore`).
    var discordClientID: String {
        didSet { UserDefaults.standard.set(discordClientID, forKey: Self.discordClientIDKey) }
    }
    private static let discordClientIDKey = "discordClientID"

    /// Opt-in: watch Gather conversation clusters and duck/pause when you're in one
    /// with at least one other person. The office socket stays up all day, so this does
    /// **not** replace the audio heuristic the way Discord does — Zoom and Teams still
    /// count. See `GatherClient`.
    var connectGather: Bool {
        didSet { UserDefaults.standard.set(connectGather, forKey: Self.connectGatherKey) }
    }
    private static let connectGatherKey = "connectGather"

    /// Which office to watch. Empty means the one this account visited most recently.
    var gatherSpaceID: String {
        didSet { UserDefaults.standard.set(gatherSpaceID, forKey: Self.gatherSpaceIDKey) }
    }
    private static let gatherSpaceIDKey = "gatherSpaceID"

    /// Which Settings tab the Settings scene shows. Set before invoking `openSettings`
    /// so a deep-link (e.g. the menu bar's unconfigured Discord toggle) lands on the
    /// right pane. Bound to the `TabView` selection in `SettingsView`.
    var selectedSettingsTab: SettingsTab = .general

    /// Which sidebar pane the main window shows. Bound to `MainWindowView`'s `List`
    /// selection, same pattern as `selectedSettingsTab` — lets other views deep-link
    /// (e.g. the Routes pane's first-run setup checklist "View Permissions" CTA, #48)
    /// without owning navigation state themselves.
    var selectedMainPane: MainWindowView.Pane? = .routes

    /// The Assistant pane's section, store-held so the menu and warnings can deep-link
    /// (e.g. straight to Outputs to identify a new device).
    var assistantTab: AssistantTab = .now

    /// Whether Discord RPC is configured enough to actually connect: a client id is set
    /// *and* the matching secret is in the Keychain. The menu toggle checks this so
    /// tapping "Connect Discord" while unconfigured opens Settings → Calls instead of
    /// flipping an opt-in that `startDiscordIfEnabled` would immediately ignore.
    var isDiscordConfigured: Bool {
        !discordClientID.isEmpty && DiscordSecretStore.get(account: DiscordSecretStore.clientSecret) != nil
    }

    /// Whether Audio Router is registered to launch at login. The system
    /// (`SMAppService.mainApp`) is the source of truth; this mirror lets the
    /// `@Observable` UI bind to it. Seeded in `init`, written via `setLaunchAtLogin`,
    /// and refreshed by `refreshLaunchAtLogin` (the user can also change it in System
    /// Settings › General › Login Items, outside the app).
    private(set) var launchAtLogin = false

    /// Register/unregister the app as a login item, then mirror the resulting system
    /// status. Errors (e.g. when run from a bare `swift run` binary rather than the
    /// signed `.app`) are logged inside `LoginItem`.
    func setLaunchAtLogin(_ enabled: Bool) {
        launchAtLogin = LoginItem.setEnabled(enabled)
    }

    /// Re-read the login-item status from the system (it can change outside the app).
    func refreshLaunchAtLogin() {
        launchAtLogin = LoginItem.isEnabled
    }

    /// The Discord voice-occupancy client. `@Observable`, so the UI reads its
    /// `isConnected` / `statusText` / `occupancy` directly.
    let discord = DiscordRPCClient()

    /// Gather conversation-cluster client. Same observation pattern as `discord`.
    let gather = GatherClient(loadSavedAccount: ProcessInfo.processInfo.environment["AUDIO_ROUTER_PREVIEW"] != "1")

    /// Bundle ids of scriptable players the focus flow paused (so resume re-plays
    /// exactly those, not something the user had already stopped).
    private var focusPausedScriptable: [String] = []
    /// Route keys the focus flow muted (the non-scriptable apps, in `.pause` mode).
    private var focusMutedKeys: [String] = []
    /// Route keys the focus flow ducked (`.duck` mode). Resumed exactly.
    private var focusDuckedKeys: [String] = []
    /// True when the auto-on-call flow (not a manual press) initiated the current pause.
    private var focusAutoInitiated = false
    /// Whether a communications app was producing audio at the last (heuristic) evaluation.
    private var callOngoing = false
    /// Whether Discord occupancy was ≥2 at the last evaluation (the Discord analogue of
    /// `callOngoing`).
    private var discordOccupied = false
    /// Whether Gather cluster occupancy was ≥2 at the last evaluation.
    private var gatherOccupied = false
    /// Bumps so an in-flight "adopt the Gather login" can't connect after the user
    /// turned the switch off, or after they picked a different office.
    private var gatherStartGeneration = 0

    /// Bridges the SwiftUI-only `openWindow` action to non-view code (e.g. `bootstrap`).
    /// A SwiftUI view registers it once it appears; `requestMainWindow` opens immediately
    /// if it's set, otherwise defers via `pendingMainWindowOpen` until registration.
    private var openMainWindowAction: (() -> Void)?
    private var pendingMainWindowOpen = false

    private let hudController = HUDController()
    private var hudDismiss: Task<Void, Never>?
    /// The call face to return to after a volume-key expansion, while a duck/pause
    /// is still in effect. Cleared when routes are resumed.
    private var heldCallHUD: HUDState?
    private var refreshTimer: Timer?

    // MARK: - Self-diagnostics (memory/CPU/battery-proxy sampling + crash reports)

    /// Sampler for the app's own resource footprint. MainActor-confined by ownership
    /// (`DiagnosticsSampler` is deliberately not Sendable — single-owner state).
    private let diagnosticsSampler = DiagnosticsSampler()
    /// MetricKit crash/hang subscriber; one instance alive for the app's lifetime.
    private let crashDiagnostics = CrashDiagnostics()
    /// Latest self-metrics snapshot, for the Help pane readout and the `stats` verb.
    private(set) var latestDiagnostics: DiagnosticsSnapshot?
    /// Update checker (daily throttle; Settings → Help owns the manual button).
    let updates = UpdateChecker()

    /// Piggybacks on the 30 s fallback tick — no additional timer wakeups (the idle-cost
    /// contract in CLAUDE.md). Watchdog warnings go to the log, never the UI.
    private func sampleDiagnostics() {
        let parked = router.routes.filter { !$0.engine.isIORunning }.count
        let snapshot = diagnosticsSampler.sample(activeRoutes: router.routes.count,
                                                 parkedRoutes: parked)
        latestDiagnostics = snapshot
        _ = diagnosticsSampler.regressionWarnings(snapshot)
    }
    /// Fast (3 s) auto-pause heuristic timer. Only alive while the opt-in is on and
    /// Discord isn't driving the trigger; nil otherwise. See `updateAutoPauseTimer`.
    private var autoPauseTimer: Timer?
    /// UI surfaces currently requesting the fast (1.5 s) process poll — the menu-bar
    /// dropdown, the main window, the Add-App sheet. Fast while any is present; the
    /// router idles to the slow poll when this empties. See `setProcessMonitorFast`.
    private var fastMonitorRequesters: Set<String> = []
    private let deviceMonitor = DeviceListMonitor()
    private let defaultOutputMonitor = DefaultOutputMonitor()
    private var reconcileTask: Task<Void, Never>?
    /// The local control-channel server (UNIX socket). Started in `bootstrap` (UI mode
    /// only) so `audio-router <verb>` from the CLI scripts the running app instead of
    /// spinning up a second, tap-duplicating router. Nil until bootstrap.
    private var controlServer: ControlServer?
    /// Observer + debounce task for the system-wake route-health pass (see `handleSystemWake`).
    private var wakeObserver: NSObjectProtocol?
    private var wakeTask: Task<Void, Never>?

    init() {
        autoPauseDuringCalls = UserDefaults.standard.bool(forKey: Self.autoPauseKey)
        focusAction = FocusAction(rawValue: UserDefaults.standard.string(forKey: Self.focusActionKey) ?? "") ?? .duck
        showsRestingIsland = (UserDefaults.standard.object(forKey: Self.restingIslandKey) as? Bool) ?? true
        duckLevel = (UserDefaults.standard.object(forKey: Self.duckLevelKey) as? Double) ?? 0.25
        connectDiscord = UserDefaults.standard.bool(forKey: Self.connectDiscordKey)
        discordClientID = UserDefaults.standard.string(forKey: Self.discordClientIDKey) ?? ""
        connectGather = UserDefaults.standard.bool(forKey: Self.connectGatherKey)
        gatherSpaceID = UserDefaults.standard.string(forKey: Self.gatherSpaceIDKey) ?? ""
        launchAtLogin = LoginItem.isEnabled
        hasSeenHotkeyCoachMark = UserDefaults.standard.bool(forKey: Self.hotkeyCoachMarkKey)
        hotkeyBindings = AppConfig.load().hotkeyBindings
        refreshPermissions()
        hotkeys.configure(router: router)
        hotkeys.onVolumeChange = { [weak self] name, level, muted in
            self?.showHUD(deviceName: name, level: level, muted: muted)
        }
        hotkeys.onBindingTriggered = { [weak self] id in
            self?.lastHotkeyTrigger = HotkeyTrigger(bindingID: id, at: Date())
        }
        hotkeys.updateBindings(hotkeyBindings)
        seedDefaultBindingIfNeeded()
    }

    // MARK: - Lifecycle

    /// Called once when the UI appears: request capture permission, start process
    /// monitoring, apply saved routes (patiently, for TCC propagation), arm hotkeys.
    func bootstrap() {
        hudController.start(restingVisible: showsRestingIsland) { [weak self] in
            self?.router.routes.map(\.engine.currentLevel).max() ?? 0
        }
        // Existing installs get the once-at-launch request (covers granted-then-revoked).
        // A FRESH install skips it so the one-per-launch consent dialog isn't already
        // spent when the setup wizard's Grant button asks for it (#69).
        if UserDefaults.standard.bool(forKey: Self.onboardingKey) {
            _ = Permissions.requestScreenAndSystemAudioRecording()
        }
        refreshPermissions()
        router.startProcessMonitoring()
        applyInitialRoutes()
        _ = hotkeys.start()

        // Establish the device baseline, then react to output-device hot-plugging:
        // rebuild a route when its target device reconnects, suspend it when the
        // device disappears. The 3s timer below is a coarse fallback.
        router.reconcileRoutes()
        deviceMonitor.start { [weak self] in self?.scheduleReconcile() }

        // Re-resolve "follow system default" routes onto the new output whenever the
        // system default changes (a user action, so it's applied directly — no debounce).
        defaultOutputMonitor.start { [weak self] in self?.router.handleDefaultOutputChanged() }

        // A private aggregate can come back wedged after system sleep while the output-device
        // UID set is unchanged, so the transition-gated reconcile never fires and the 30 s
        // fallback sees nothing to do. Force a full engine rebuild a beat after wake.
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleSystemWake() }
        }

        router.duckLevel = Float(duckLevel)
        // Surface a disk-write failure that aborted a live recording (the router has already
        // disarmed + closed it) as the usual dismissible error banner.
        router.onRecordingFailed = { [weak self] appName in
            // A lost recording is consequential, so the banner persists until dismissed
            // rather than auto-clearing after 5s (issue: failure banners scroll past).
            self?.reportRouteError("Recording of \(appName) stopped — the disk couldn't keep up.",
                                   persistent: true)
        }
        // A route rebuild (device health event, wake, reconcile) finalizes any live recording;
        // surface that saved take through the same banner the manual Stop uses so it doesn't
        // vanish silently. Delivered on the main run loop, where the router already lives.
        router.onRecordingSaved = { [weak self] appName, url in
            self?.stashSavedRecording(SavedRecording(url: url, appName: appName))
        }
        startDiscordIfEnabled()
        Task { await startGatherIfEnabled(generation: gatherStartGeneration) }
        // Order matters: the onboarding check reads the #48 first-run flag to decide
        // whether this is an existing install, so it must run before that flag is stamped.
        presentOnboardingIfNeeded()
        openMainWindowOnFirstRun()

        // Serve the local control channel so the CLI scripts THIS running instance rather
        // than building a duplicate router. UI mode only — the CLI must never bind it.
        let server = ControlServer(store: self)
        controlServer = server
        server.start()

        // Coarse 30 s fallback: DeviceListMonitor already reconciles on real hot-plug
        // (debounced ~400 ms), so this only catches anything the listener missed. One
        // device fetch per tick, shared into reconcileRoutes so it doesn't re-list.
        // The comms-app auto-pause heuristic runs on its own faster cadence, gated on
        // the opt-in (see updateAutoPauseTimer), rather than piggy-backing here.
        refreshTimer?.invalidate()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 30.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.refreshDevices()
                self.router.reconcileRoutes(using: self.devices)
                self.refreshPermissions()
                self.hotkeys.reconcile()
                self.sampleDiagnostics()
            }
        }
        updateBackgroundCadence()
        crashDiagnostics.start()
        updates.checkIfDue()
        listening.start()
    }

    /// On the very first launch, surface the main window so the app isn't an invisible
    /// menu-bar icon the user has to discover — but only when there's nothing to see yet
    /// (no persisted routes) or setup is incomplete (audio-capture permission missing).
    /// Guarded by a `UserDefaults` flag so it only ever fires once, regardless of state.
    private func openMainWindowOnFirstRun() {
        guard !UserDefaults.standard.bool(forKey: Self.firstRunKey) else { return }
        UserDefaults.standard.set(true, forKey: Self.firstRunKey)
        let hasRoutes = !AppConfig.load().routes.isEmpty
        if !hasRoutes || !permissions.audioCapture {
            requestMainWindow()
        }
    }
    private static let firstRunKey = "hasCompletedFirstRun"

    // MARK: - First-run onboarding wizard

    /// Whether the setup-guide sheet (`OnboardingView`, attached over the main window in
    /// `AudioRouterUIApp`) is showing. UI chrome, not route config, so its backing flag
    /// lives in `UserDefaults` (like the hotkey coach mark).
    var isOnboardingPresented = false
    private static let onboardingKey = "hasCompletedOnboarding"

    /// Present the setup guide at launch unless it was already completed. Installs that
    /// predate the wizard (the #48 first-run flag is already stamped) are seeded as
    /// completed — a working setup shouldn't get a setup guide sprung on it mid-life.
    /// When presenting, the flag is written as an explicit `false` so a mid-wizard
    /// relaunch (the Screen Recording "Quit & Reopen" step) is distinguishable from that
    /// legacy migration and the guide reopens as promised. Must run BEFORE
    /// `openMainWindowOnFirstRun` stamps the first-run flag.
    private func presentOnboardingIfNeeded() {
        let defaults = UserDefaults.standard
        if defaults.bool(forKey: Self.firstRunKey), defaults.object(forKey: Self.onboardingKey) == nil {
            defaults.set(true, forKey: Self.onboardingKey)
        }
        guard !defaults.bool(forKey: Self.onboardingKey) else { return }
        defaults.set(false, forKey: Self.onboardingKey)
        isOnboardingPresented = true
        requestMainWindow()
    }

    /// Mark the setup guide done and close it. Called by the wizard's Finish button and
    /// by any other dismissal of the sheet (escape/close counts as "no thanks" — the
    /// guide never nags on the next launch; `restartOnboarding` brings it back on demand).
    func completeOnboarding() {
        UserDefaults.standard.set(true, forKey: Self.onboardingKey)
        isOnboardingPresented = false
    }

    /// Re-run the setup guide on demand ("Show setup guide again"): clears the completed
    /// flag, opens the main window, and presents the wizard. Public so a menu row or
    /// Settings affordance can call it.
    func restartOnboarding() {
        UserDefaults.standard.set(false, forKey: Self.onboardingKey)
        isOnboardingPresented = true
        requestMainWindow()
    }

    /// Registered by a SwiftUI view (the menu-bar label, rendered at launch) to expose
    /// the `openWindow` environment action to non-view code. Flushes a pending open.
    func registerOpenMainWindow(_ action: @escaping () -> Void) {
        openMainWindowAction = action
        if pendingMainWindowOpen {
            pendingMainWindowOpen = false
            action()
        }
    }

    /// Opens the main window from non-view code, deferring until a view registers the
    /// action if it hasn't yet (bootstrap can run before the menu-bar label appears).
    func requestMainWindow() {
        if let open = openMainWindowAction {
            open()
        } else {
            // The menu-bar label (which registers openMainWindowAction) hasn't rendered
            // yet — defer until it does. Logged because a status item that never renders
            // would otherwise leave this queued open silently wedged forever.
            Self.logger.notice("requestMainWindow deferred: no openMainWindowAction registered yet.")
            pendingMainWindowOpen = true
        }
    }

    /// Coalesces a burst of device-list callbacks into a single reconcile after a
    /// short settle delay (a freshly-attached device may need a moment to be
    /// usable, and our own aggregate creation also fires the listener). Refreshes
    /// the UI device snapshot and re-arms the hotkey tap in the same pass.
    private func scheduleReconcile() {
        reconcileTask?.cancel()
        reconcileTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled, let self else { return }
            self.refreshDevices()
            // Share the snapshot refreshDevices just fetched — enumeration now probes each
            // device's volume control, so a second full pass per hot-plug callback is real
            // main-thread work (and a slow Bluetooth property response would block twice).
            self.router.reconcileRoutes(using: self.devices)
            self.hotkeys.reconcile()
        }
    }

    /// Runs a short delay after `didWakeNotification` (aggregates need a beat to settle),
    /// then reconciles for any device that changed across sleep and rebuilds every live
    /// route's engine to recover any that came back wedged. Cancels a pending device
    /// reconcile so the two don't stack, and re-arms the hotkey tap.
    private func handleSystemWake() {
        wakeTask?.cancel()
        reconcileTask?.cancel()
        wakeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self else { return }
            self.refreshDevices()
            // Snapshot what was live before reconcile: a route reconcile just restored
            // (device reappeared across sleep) has a fresh engine and doesn't need the
            // wedge-recovery teardown a survivor does.
            let preexisting = self.router.liveRouteKeys
            self.router.reconcileRoutes(using: self.devices)
            self.router.restartAllRoutes(only: preexisting)
            self.hotkeys.reconcile()
        }
    }

    private func applyInitialRoutes() {
        // RouteEngine.start preflight-gates on the permission and retries the brief
        // post-grant 'nope' window itself, so a single attempt is enough here — no
        // outer re-request loop (that was part of the "keeps prompting" problem).
        guard permissions.audioCapture else { return }
        try? router.startInitialRoutes()
    }

    /// Tear down the control-channel server (close its socket, unlink the file) on app
    /// termination. Harmless if it was never started; a stale socket left behind is also
    /// cleaned up on the next launch's bind.
    func shutdownControl() {
        controlServer?.stop()
        controlServer = nil
    }

    /// Full teardown on app termination. `router.stopAll()` finalizes every in-flight
    /// recording (flushing + closing its `.caf` synchronously — it blocks on each writer
    /// queue, so the files are complete on disk before the process exits) and then stops the
    /// engines; without this an app quit mid-recording left the file truncated/unclosed.
    /// Blocking the main thread here is acceptable — the app is on its way out.
    func shutdownForTermination() {
        listening.stop()
        router.stopAll()
        shutdownControl()
    }

    /// Relaunch the app — needed because the Screen & System Audio Recording grant
    /// only takes effect in a freshly launched process.
    func relaunch() {
        let url = Bundle.main.bundleURL
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: url, configuration: config) { [weak self] _, error in
            // Terminate this instance ONLY once the new one has actually launched — quitting
            // unconditionally would leave the user with no app if the reopen failed. The
            // completion handler is delivered off the main queue, so hop back to touch state.
            if let error {
                Task { @MainActor in
                    self?.reportRouteError(
                        "Couldn't reopen Audio Router automatically — quit and reopen it yourself to finish applying the permission. (\(error.localizedDescription))",
                        persistent: true)
                }
                return
            }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(500))
                NSApp.terminate(nil)
            }
        }
    }

    // MARK: - Snapshots

    func refreshDevices() {
        devices = DeviceManager.listOutputDevices()
        systemOutputUID = DeviceManager.defaultOutputDeviceUID()
    }

    /// The system default output, snapshotted with `devices` so the menu's output tile can
    /// show it. A HAL read, so it rides the same refresh instead of a poll of its own.
    private(set) var systemOutputUID: String? = DeviceManager.defaultOutputDeviceUID()

    /// Switches the macOS default output from the menu's output tile. The assistant's
    /// output lease treats this as a manual change, the same as System Settings.
    func setSystemOutput(uid: String) {
        do {
            try DeviceManager.setDefaultOutput(uid: uid)
        } catch {
            reportRouteError(error.localizedDescription)
        }
        refreshDevices()
    }

    func refreshPermissions() {
        permissions = PermissionState(audioCapture: Permissions.hasScreenAndSystemAudioRecording,
                                      accessibility: Permissions.hasAccessibilityPermission)
    }

    func deviceName(forUID uid: String) -> String {
        devices.first { $0.uid == uid }?.name ?? "Unknown device"
    }

    /// Sets an output device's volume to an absolute scalar (0...1) from the Routes-pane
    /// device header, using the same write path as the volume-key hotkeys: the device's
    /// hardware volume when it exposes one (`DeviceVolume.setVolume`), falling back to the
    /// per-device software multiplier (`AudioRouter.setDeviceSoftwareVolume`) when it
    /// doesn't. Optimistically mirrors a successful hardware write into the `devices`
    /// snapshot so the header slider tracks immediately, without waiting for the 30 s
    /// refresh. Returns the level actually applied.
    @discardableResult
    func setDeviceVolume(uid: String, to scalar: Float) -> Float {
        let v = max(0, min(1, scalar))
        if let device = devices.first(where: { $0.uid == uid }), device.isVolumeSettable,
           DeviceVolume.setVolume(device.id, v) {
            if let idx = devices.firstIndex(where: { $0.uid == uid }) {
                devices[idx].hardwareVolume = v
            }
            // A hardware write succeeding must clear any software multiplier a previous
            // *failed* write left behind — otherwise both attenuate (50% plays at ~25%).
            if router.deviceSoftwareVolume(forUID: uid) < 1.0 {
                router.setDeviceSoftwareVolume(forUID: uid, 1.0)
            }
            return v
        }
        // No settable hardware volume → the hotkeys' software-multiplier fallback.
        router.setDeviceSoftwareVolume(forUID: uid, v)
        return v
    }

    // MARK: - Route activity

    /// Whether a route's app is currently running — producing audio *or* merely launched.
    /// Drives the menu bar's active-only filter and the Routes pane's "Waiting to play"
    /// badge (shown when this is false). Reads `router.currentAudioProcesses` (the
    /// `@Observable` snapshot the router refreshes on a 1.5 s timer) so SwiftUI re-evaluates
    /// callers on that cadence — `NSWorkspace.runningApplications` isn't observation-tracked
    /// on its own, so without that read a newly-launched app wouldn't surface. A running-but-
    /// paused app reads true, so pausing playback doesn't hide a working route. A route with
    /// no bundle ID (a free-text CLI name) can't be matched, so it's always treated as running
    /// and never hidden/badged.
    func isAppRunning(_ route: AudioRouter.ActiveRoute) -> Bool {
        guard let bundle = route.bundleID?.lowercased() else { return true }
        // Match the live audio snapshot first — including `webAppBundleID`. A Safari web
        // app's route bundle id is its shell id (`com.apple.Safari.WebApp.<UUID>`) while
        // its audio helper reports the generic `com.apple.WebKit.GPU` and carries the real
        // identity only in `webAppBundleID`; without that clause the snapshot check is dead
        // for web apps and visibility would rest solely on the un-observed NSWorkspace lookup.
        if router.currentAudioProcesses.contains(where: {
            $0.bundleID?.lowercased() == bundle || $0.webAppBundleID?.lowercased() == bundle
        }) {
            return true
        }
        // Consult the cached running-app set (refreshed on the same tick as
        // currentAudioProcesses) rather than bridging the whole NSWorkspace array here.
        return router.runningBundleIDs.contains(bundle)
    }

    /// Whether a route's app is currently *producing audio* — i.e. present in the live
    /// `currentAudioProcesses` snapshot, the same observation-tracked read `isAppRunning`
    /// checks first. Isolated so callers can distinguish "not open" from "open but silent"
    /// (issue #45): `isAppRunning == true` but this returns `false` for a launched-but-quiet
    /// app. Deliberately does NOT read `engine.currentLevel` — that raw pointer isn't
    /// observation-tracked and can't drive a SwiftUI re-render on its own. A route with no
    /// bundle ID can't be matched, so (matching `isAppRunning`) it's always treated as
    /// producing audio and never badged.
    func isAppProducingAudio(_ route: AudioRouter.ActiveRoute) -> Bool {
        guard let bundle = route.bundleID?.lowercased() else { return true }
        return router.currentAudioProcesses.contains(where: {
            $0.bundleID?.lowercased() == bundle || $0.webAppBundleID?.lowercased() == bundle
        })
    }

    /// Whether a route is in the dead-capture health state (issue #62): its app is producing
    /// audio, yet the engine's tap has captured only silence for a sustained window — the known
    /// Bluetooth-format-renegotiation failure that leaves the route silently dead. Reads the
    /// router's `@Observable` `deadCaptureRoutes` set (updated on the process-poll tick), so the
    /// "No signal" badge re-renders as the state flips — unlike `engine.currentLevel`, which is a
    /// raw pointer read and can't drive a SwiftUI update. Supersedes the reassuring "Silent" badge.
    func isRouteCaptureDead(_ route: AudioRouter.ActiveRoute) -> Bool {
        router.deadCaptureRoutes.contains(route.appIdentifier)
    }

    // MARK: - Permission grant actions

    /// Asks macOS to show its permission dialog (which itself offers an "Open
    /// System Settings" button). We deliberately do NOT also open Settings here —
    /// that double-opened it and raced with the system dialog. But once the
    /// one-per-launch dialog is spent, a re-request is a silent no-op (#69's dead
    /// Grant button) — so a spent Grant deep-links to the Settings pane instead.
    /// `captureGrantOpensSettings` lets the buttons label themselves honestly.
    func requestAudioCapture() {
        if Permissions.captureGrantShouldOpenSettings {
            Permissions.openScreenRecordingSettings()
        } else {
            _ = Permissions.requestScreenAndSystemAudioRecording()
        }
        refreshPermissions()
    }

    /// Whether the next capture "Grant" will open System Settings rather than show the
    /// system dialog (dialog already consumed this launch). Not observation-tracked on
    /// its own — every Grant path calls `refreshPermissions()`, whose stored-state write
    /// re-renders the buttons that read this.
    var captureGrantOpensSettings: Bool { Permissions.captureGrantShouldOpenSettings }

    func requestAccessibility() {
        _ = Permissions.requestAccessibilityPermission()
        refreshPermissions()
        _ = hotkeys.start()
    }

    func openAudioCaptureSettings() { Permissions.openScreenRecordingSettings() }
    func openAccessibilitySettings() { Permissions.openAccessibilitySettings() }

    // MARK: - Hotkey bindings

    func addOrUpdateBinding(_ binding: HotkeyBinding) {
        if let idx = hotkeyBindings.firstIndex(where: { $0.id == binding.id }) {
            hotkeyBindings[idx] = binding
        } else if let idx = hotkeyBindings.firstIndex(where: { $0.modifier == binding.modifier }) {
            hotkeyBindings[idx] = binding // one device per modifier
        } else {
            hotkeyBindings.append(binding)
        }
        persistBindings()
    }

    func removeBinding(_ id: UUID) {
        hotkeyBindings.removeAll { $0.id == id }
        persistBindings()
    }

    private func persistBindings() {
        AppConfig.updatingBindings(hotkeyBindings)
        hotkeys.updateBindings(hotkeyBindings)
    }

    private func seedDefaultBindingIfNeeded() {
        guard hotkeyBindings.isEmpty else { return }
        if let device = devices.first(where: { $0.transportType != "BuiltIn" }) ?? devices.first {
            addOrUpdateBinding(HotkeyBinding(modifier: .rightOption, deviceUID: device.uid, deviceName: device.name))
        }
    }

    // MARK: - Route errors

    /// Turns a route-creation/retarget error into a readable message, special-casing the
    /// TCC 'nope' error (the tap can't be created until Screen & System Audio Recording is
    /// granted *and* the app relaunched) with actionable guidance.
    static func routeErrorMessage(_ error: Error) -> String {
        if Permissions.isTapCreationNoPermissionError(error) {
            return "Grant Screen & System Audio Recording in System Settings, then Quit & Reopen from the Permissions pane."
        }
        return (error as NSError).localizedDescription
    }

    /// Surface a route error/message to the UI. Ordinary informational errors auto-clear
    /// after a few seconds; a `persistent` one (a genuine failure — a lost recording, a
    /// failed relaunch) stays until the user dismisses it via the banner's X, so a
    /// consequential message can't scroll past in 5 seconds unnoticed.
    func reportRouteError(_ message: String, persistent: Bool = false) {
        lastRouteError = message
        routeErrorDismiss?.cancel()
        routeErrorDismiss = nil
        guard !persistent else { return }
        routeErrorDismiss = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            self?.lastRouteError = nil
        }
    }

    func clearRouteError() {
        routeErrorDismiss?.cancel()
        lastRouteError = nil
    }

    // MARK: - Route removal + undo

    /// Removes a live route and stashes its config so the last deletion can be undone
    /// for a few seconds (a stray trash-button click is cheap to recover from).
    /// Reconstructs the on-disk shape from the live route rather than reaching into the
    /// router's private config, so restore carries volume / boost / mute / device.
    func removeRoute(_ route: AudioRouter.ActiveRoute) {
        let config = RouteConfig(appBundleID: route.bundleID, appName: route.displayName,
                                 lookupKey: route.appIdentifier,
                                 deviceUID: route.persistDeviceUID, deviceName: route.targetDevice.name,
                                 secondaryDeviceUID: route.secondaryIntentUID,
                                 secondaryDeviceName: route.secondaryIntentName,
                                 volume: route.volume, allowBoost: route.allowBoost, muted: route.isMuted,
                                 balance: route.balance, eqEnabled: route.eqEnabled,
                                 eqLow: route.eqLow, eqMid: route.eqMid, eqHigh: route.eqHigh)
        router.removeRoute(for: route.appIdentifier)
        stashRemovedRoute(config)
    }

    private func stashRemovedRoute(_ config: RouteConfig) {
        lastRemovedRoute = RemovedRoute(config: config)
        removedRouteDismiss?.cancel()
        removedRouteDismiss = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            self?.lastRemovedRoute = nil
        }
    }

    /// Re-adds the last-removed route from its stashed config, restoring its original
    /// output device, volume, boost, and mute state.
    func undoRouteRemoval() {
        guard let removed = lastRemovedRoute else { return }
        removedRouteDismiss?.cancel()
        lastRemovedRoute = nil
        do {
            _ = try router.addRoute(appIdentifier: removed.config.restoreIdentifier,
                                    deviceUIDOrName: removed.config.deviceUID,
                                    secondaryDeviceUIDOrName: removed.config.secondaryDeviceUID,
                                    secondaryDeviceName: removed.config.secondaryDeviceName,
                                    volume: removed.config.volume,
                                    allowBoost: removed.config.allowBoost,
                                    muted: removed.config.muted,
                                    balance: removed.config.balance,
                                    eqEnabled: removed.config.eqEnabled,
                                    eqLow: removed.config.eqLow,
                                    eqMid: removed.config.eqMid,
                                    eqHigh: removed.config.eqHigh)
        } catch {
            // The stash was the only copy of the config; a failed re-add (device
            // unplugged mid-undo) must not lose it. Persist it back to disk so the
            // route resurfaces as a suspended row and rebuilds when the device returns.
            router.persistConfigOnly(removed.config)
            router.reconcileRoutes()
            reportRouteError(AppStore.routeErrorMessage(error))
        }
    }

    func clearRemovedRoute() {
        removedRouteDismiss?.cancel()
        lastRemovedRoute = nil
    }

    // MARK: - Recording (issue #28)

    /// Whether a route is currently being recorded.
    func isRecording(_ route: AudioRouter.ActiveRoute) -> Bool {
        router.isRecording(route.appIdentifier)
    }

    /// Whether any route is recording, for the menu-bar "Recording" indicator. Reads the
    /// router's observable `activeRecordings`, so the dropdown re-renders as recordings
    /// begin/end (no timer needed to know a recording exists).
    var anyRecording: Bool { router.recordingCount > 0 }

    /// How many routes are recording, so the indicator can distinguish one take from several.
    var recordingCount: Int { router.recordingCount }

    /// Start time of the longest-running live recording, or nil if none. The menu-bar
    /// elapsed readout ticks off this via `TimelineView` — no fast-cadence timer.
    var earliestRecordingStart: Date? { router.earliestRecordingStart }

    /// Whether any live recording's writer has fallen behind and dropped frames (disk too
    /// slow), so an aggregate indicator can flag a compromised capture. Reads the router's
    /// observable `activeRecordings` (refreshed on the process-poll tick).
    var anyRecordingDroppedFrames: Bool {
        router.activeRecordings.values.contains { $0.droppedFrames > 0 }
    }

    /// Stops + finalizes every live recording, surfacing each saved file through the
    /// "Saved to…" banner (the last one shown). Backs the menu-bar indicator's Stop button,
    /// which aggregates all takes; reuses the same stop/finalize path as the per-route toggle.
    func stopAllRecordings() {
        for route in router.routes where router.isRecording(route.appIdentifier) {
            if let url = router.stopRecording(for: route.appIdentifier) {
                stashSavedRecording(SavedRecording(url: url, appName: route.displayName))
            }
        }
    }

    /// Toggles recording for a route: starts it, or stops + finalizes and shows the
    /// "Saved to…" banner. A start failure (no live engine, un-writable file) surfaces as
    /// the usual dismissible route-error banner.
    func toggleRecording(_ route: AudioRouter.ActiveRoute) {
        if router.isRecording(route.appIdentifier) {
            if let url = router.stopRecording(for: route.appIdentifier) {
                stashSavedRecording(SavedRecording(url: url, appName: route.displayName))
            }
        } else {
            do { _ = try router.startRecording(for: route.appIdentifier) }
            catch { reportRouteError(AppStore.routeErrorMessage(error)) }
        }
    }

    private func stashSavedRecording(_ saved: SavedRecording) {
        lastSavedRecording = saved
        savedRecordingDismiss?.cancel()
        savedRecordingDismiss = Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled else { return }
            self?.lastSavedRecording = nil
        }
    }

    func clearSavedRecording() {
        savedRecordingDismiss?.cancel()
        lastSavedRecording = nil
    }

    /// Reveal a saved recording in Finder.
    func revealRecording(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    // MARK: - HUD

    func showHUD(deviceName: String, level: Float, muted: Bool, callDetail: String? = nil) {
        let state = HUDState(deviceName: deviceName, level: level, muted: muted, callDetail: callDetail)
        hud = state
        // A duck/pause stays expanded for the whole call. A volume change, and the
        // "Resumed" confirmation, spring open and then settle back to the resting pill.
        let holdsOpen = state.callDetail != nil && state.deviceName != "Resumed"
        if holdsOpen {
            heldCallHUD = state
        } else if state.deviceName == "Resumed" {
            heldCallHUD = nil
        }
        hudController.present(kind: state.callDetail == nil ? .volume : .call, state: state)
        announceHUD(state)
        hudDismiss?.cancel()
        guard !holdsOpen else { return }
        hudDismiss = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1700))
            guard let self, !Task.isCancelled else { return }
            if self.isFocusPaused, let held = self.heldCallHUD {
                self.hudController.present(kind: .call, state: held)
            } else {
                self.hudController.present(kind: .compact, state: nil)
            }
            self.hud = nil
        }
    }

    /// Posts a VoiceOver announcement mirroring the HUD, so a hotkey-driven device
    /// volume change (which otherwise only flashes a visual HUD) is spoken. High
    /// priority so it isn't dropped mid-adjust.
    private func announceHUD(_ state: HUDState) {
        let value = state.callDetail
            ?? (state.muted ? "muted" : "\(Int((state.level * 100).rounded())) percent")
        NSAccessibility.post(
            element: NSApp as Any,
            notification: .announcementRequested,
            userInfo: [
                .announcement: "\(state.deviceName), \(value)",
                .priority: NSAccessibilityPriorityLevel.high.rawValue,
            ]
        )
    }

    // MARK: - Playback & focus ("Pause all" + auto-pause on calls)

    /// Whether "Pause all routes" is currently in effect (we paused/muted something).
    /// Ignores entries whose route no longer exists, so a route removed (or suspended
    /// on device disconnect) while paused can't leave this stuck `true` — which would
    /// otherwise mislabel the menu and block auto-pause. `pruneFocusState` clears such
    /// stale keys before the next pause so they never accumulate.
    var isFocusPaused: Bool {
        focusPausedScriptable.contains { id in router.routes.contains { $0.bundleID == id } }
            || focusMutedKeys.contains { key in router.routes.contains { $0.appIdentifier == key } }
            || focusDuckedKeys.contains { key in router.routes.contains { $0.appIdentifier == key } }
    }

    /// Play / pause one scriptable route — the per-row transport button. A no-op for
    /// apps without an AppleScript transport (those rows show no button).
    func togglePlayback(for route: AudioRouter.ActiveRoute) {
        listening.manualPlaybackChange()
        MediaControl.playPause(bundleID: route.bundleID)
    }

    /// The one-click "I'm hopping on a call": pause every routed app — truly pausing
    /// the scriptable players (Spotify/Music/…) so they keep their place, and muting
    /// the rest. Toggling back restores exactly what it changed. A manual press takes
    /// ownership from the auto-on-call flow.
    func toggleFocusPause() {
        if isFocusPaused { resumeAllRoutes() } else { pauseAllRoutes() }
        focusAutoInitiated = false
    }

    func pauseAllRoutes() {
        pruneFocusState()
        for route in router.routes {
            // Never pause/mute/duck a routed communications app: that would silence the
            // very call this is meant to make room for. Auto-pause triggers *on* a comms
            // app (or Discord occupancy), so touching it would invert the feature.
            // (Routing a comms app is allowed but the picker warns it's usually a
            // mistake — see ProcessDetector.isCommunicationsApp.)
            if ProcessDetector.isCommunicationsApp(route.bundleID) || ProcessDetector.isGatherApp(route.bundleID)
                || listening.protectsCallSource(route.bundleID ?? route.appIdentifier) {
                continue
            }

            switch focusAction {
            case .duck:
                // Gently lower every other route (still audible). No transport pause.
                if !route.isMuted, !route.isDucked {
                    router.setDucked(for: route.appIdentifier, to: true)
                    focusDuckedKeys.append(route.appIdentifier)
                }
            case .pause:
                if MediaControl.canControlPlayback(bundleID: route.bundleID) {
                    // Only pause (and remember) players actually playing, so resume can't
                    // start something the user had deliberately stopped.
                    if MediaControl.isPlaying(bundleID: route.bundleID) == true, let id = route.bundleID {
                        MediaControl.pause(bundleID: id)
                        focusPausedScriptable.append(id)
                    }
                } else if !route.isMuted {
                    router.setMuted(for: route.appIdentifier, to: true, persist: false)
                    focusMutedKeys.append(route.appIdentifier)
                }
            }
        }
        if isFocusPaused {
            let title = focusAction == .duck ? "Ducked" : "Paused"
            showHUD(deviceName: title, level: Float(duckLevel), muted: focusAction == .pause,
                    callDetail: focusHUDDetail)
        }
    }

    /// One line for the call capsule: the precise signal when we have one, otherwise
    /// a plain description of what just happened to the other routes.
    private var focusHUDDetail: String {
        if connectGather, gather.isConnected, gather.occupancy >= 2 {
            return "Gather · \(gather.occupancy) in the conversation"
        }
        if connectDiscord, discord.isConnected, discord.occupancy >= 2 {
            return "Discord · \(discord.occupancy) in the channel"
        }
        return focusAction == .duck ? "Other routes lowered" : "Other routes paused"
    }

    func resumeAllRoutes() {
        let didChange = isFocusPaused
        for id in focusPausedScriptable { MediaControl.play(bundleID: id) }
        for key in focusMutedKeys { router.setMuted(for: key, to: false, persist: false) }
        for key in focusDuckedKeys { router.setDucked(for: key, to: false) }
        focusPausedScriptable.removeAll()
        focusMutedKeys.removeAll()
        focusDuckedKeys.removeAll()
        if didChange {
            showHUD(deviceName: "Resumed", level: 1, muted: false, callDetail: "Routes restored")
        }
    }

    /// Drops focus entries whose route no longer exists (removed, or suspended when
    /// its device disconnected) while a pause-all was in effect, so stale keys can't
    /// accumulate across pauses. Cheap; called before (re)pausing.
    private func pruneFocusState() {
        focusPausedScriptable.removeAll { id in !router.routes.contains { $0.bundleID == id } }
        focusMutedKeys.removeAll { key in !router.routes.contains { $0.appIdentifier == key } }
        focusDuckedKeys.removeAll { key in !router.routes.contains { $0.appIdentifier == key } }
    }

    /// Drives opt-in auto-pause-on-call from the periodic tick: when a detected
    /// communications app starts producing audio, pause everything else; resume when
    /// it stops. Cheap when disabled. Guards keep it from fighting a manual pause —
    /// it only auto-pauses when nothing is already paused, and only auto-resumes a
    /// pause it started itself.
    private func evaluateAutoPause() {
        guard !listening.configuration.enabled else { return }
        guard autoPauseDuringCalls else { return }
        // When the Discord client is connected it owns the trigger (via
        // discordOccupancyChanged); the audio heuristic is only the fallback for the
        // disconnected/unavailable case, so it must not fight Discord here.
        // Discord owns this heuristic while its RPC session is up (a notification blip
        // would otherwise look like a call). Gather does not: its socket stays connected
        // all day, and Gather itself is not in the communications-app list, so Zoom and
        // Teams still have to be seen here.
        guard !discord.isConnected else { return }
        let onCall = router.currentAudioProcesses.contains { ProcessDetector.isCommunicationsApp($0.bundleID) }
        if onCall, !callOngoing {
            callOngoing = true
            engageFromSignal()
        } else if !onCall, callOngoing {
            callOngoing = false
            releaseIfNobodyElse()
        }
    }

    /// Pause/duck unless something else (a manual press, or another signal) already did.
    private func engageFromSignal() {
        guard !listening.configuration.enabled else { return }
        if !isFocusPaused {
            pauseAllRoutes()
            focusAutoInitiated = true
        }
    }

    /// Resume only when Discord, Gather, and the audio heuristic all agree the call is
    /// over. A stale `callOngoing` left over from before Discord connected is ignored
    /// while that session is still up — the heuristic isn't sampling then.
    private func releaseIfNobodyElse() {
        guard !listening.configuration.enabled else { return }
        if discordOccupied || gatherOccupied { return }
        if !discord.isConnected && callOngoing { return }
        if focusAutoInitiated {
            resumeAllRoutes()
            focusAutoInitiated = false
        }
    }

    // MARK: - Idle polling cadence

    /// Recomputes both background pollers after a state change that affects them (the
    /// auto-pause opt-in flipping, Discord connecting/disconnecting). UI-surface changes
    /// go through `setProcessMonitorFast` and only touch the process poll.
    private func updateBackgroundCadence() {
        updateAutoPauseTimer()
        recomputeProcessMonitoring()
    }

    func listeningSettingsDidChange() {
        if listening.configuration.enabled, focusAutoInitiated {
            resumeAllRoutes()
            focusAutoInitiated = false
        }
        updateBackgroundCadence()
    }

    /// Registers/clears a UI surface's request for the fast (1.5 s) process poll. Called
    /// as the menu-bar dropdown, main window, and Add-App sheet appear/disappear.
    func setProcessMonitorFast(_ fast: Bool, reason: String) {
        if fast { fastMonitorRequesters.insert(reason) } else { fastMonitorRequesters.remove(reason) }
        recomputeProcessMonitoring()
    }

    /// Drives the router's process-poll cadence: fast while any UI surface is open, or
    /// while the comms-app heuristic is the live auto-pause trigger (opt-in on, Discord
    /// not connected — it reads `currentAudioProcesses` on this same tick); slow otherwise.
    private func recomputeProcessMonitoring() {
        let needFast = !fastMonitorRequesters.isEmpty
            || (autoPauseDuringCalls && !discord.isConnected && !listening.configuration.enabled)
        router.setProcessMonitoringInterval(fast: needFast)
    }

    /// Arms/disarms the 3 s comms-app auto-pause heuristic. It only needs to run while
    /// the opt-in is on and Discord isn't connected — Discord occupancy supersedes the
    /// audio heuristic (`evaluateAutoPause` early-returns while `discord.isConnected`),
    /// so there's no reason to wake every 3 s for a check that would immediately no-op.
    private func updateAutoPauseTimer() {
        let wantHeuristic = autoPauseDuringCalls && !discord.isConnected && !listening.configuration.enabled
        if wantHeuristic {
            guard autoPauseTimer == nil else { return }
            let timer = Timer(timeInterval: 3.0, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.evaluateAutoPause() }
            }
            RunLoop.main.add(timer, forMode: .common)
            autoPauseTimer = timer
        } else {
            autoPauseTimer?.invalidate()
            autoPauseTimer = nil
        }
    }

    // MARK: - Profiles (named route-set snapshots)

    /// Saved profile names, for the menu-bar list. Reads through the `@Observable` router.
    var profileNames: [String] { router.profileNames }

    /// The active-profile label (checkmark in the menu), or nil once a manual route change
    /// invalidated it.
    var activeProfileName: String? { router.activeProfileName }

    /// Snapshot the current routes as a named profile (overwrites an existing same-name one).
    func saveProfile(named name: String) { _ = router.saveProfile(named: name) }

    /// Delete a saved profile by name.
    func deleteProfile(named name: String) { _ = router.deleteProfile(named: name) }

    /// Rename a saved profile. Returns whether it succeeded — false if rejected (empty name,
    /// no such profile, or a case-insensitive collision with a *different* existing profile,
    /// which is refused rather than overwriting the other snapshot).
    @discardableResult
    func renameProfile(from oldName: String, to newName: String) -> Bool {
        router.renameProfile(from: oldName, to: newName) != nil
    }

    /// Switch to a saved profile; surfaces any failure — including a partial apply where
    /// some routes' engines failed to build — as the usual dismissible route banner.
    func applyProfile(named name: String) {
        do {
            let failed = try router.applyProfile(named: name)
            if !failed.isEmpty {
                reportRouteError("Profile applied, but some routes failed to start: "
                    + failed.joined(separator: ", "))
            }
        } catch { reportRouteError(AppStore.routeErrorMessage(error)) }
    }

    // MARK: - Discord voice-occupancy auto-pause

    /// Starts the Discord RPC client if the user opted in and configured it. The occupancy
    /// callback drives `discordOccupancyChanged`. A no-op when not configured (no client
    /// id or no stored secret) so the audio heuristic remains the fallback. Also a no-op
    /// when already connected — `DiscordRPCClient.start` unconditionally tears down and
    /// reconnects, so calling this again on a live connection (e.g. from the Settings
    /// "reconnect on credential restore" path) would cause a needless disconnect/reconnect
    /// flicker; callers that want to force a reconnect with new credentials should `stop()`
    /// first themselves.
    func startDiscordIfEnabled() {
        guard connectDiscord, !discord.isConnected, !discordClientID.isEmpty,
              let secret = DiscordSecretStore.get(account: DiscordSecretStore.clientSecret) else { return }
        discord.onOccupancyChanged = { [weak self] n in self?.discordOccupancyChanged(n) }
        // Connection flips must re-derive the heuristic timer + poll cadence themselves:
        // a connect that seeds occupancy at its current value fires no occupancy callback,
        // which would leave both fast pollers running while Discord supersedes them.
        discord.onConnectionChanged = { [weak self] _ in
            self?.updateAutoPauseTimer()
            self?.recomputeProcessMonitoring()
        }
        discord.start(clientID: discordClientID, clientSecret: secret)
    }

    /// Flips the opt-in and connects/disconnects the Discord client. On disconnect it also
    /// releases any pause/duck the Discord trigger had initiated.
    func setDiscordConnected(_ on: Bool) {
        connectDiscord = on
        if on {
            startDiscordIfEnabled()
        } else {
            let wasHolding = discordOccupied
            discord.stop()
            discordOccupied = false
            if wasHolding { releaseIfNobodyElse() }
        }
        updateBackgroundCadence()
    }

    /// Discord-driven auto-pause. Mirrors `evaluateAutoPause`'s `focusAutoInitiated`
    /// machinery exactly; the trigger is voice-channel occupancy ≥ 2 (me + at least one
    /// other) rather than a comms app producing audio. Called on the main actor from the
    /// Discord client's `onOccupancyChanged`.
    func discordOccupancyChanged(_ occupancy: Int) {
        // The client's connection state may have just flipped (this fires on the READY
        // seed and again on disconnect's drop-to-0), which changes whether the audio
        // heuristic and its 3 s timer should be live.
        updateBackgroundCadence()
        guard autoPauseDuringCalls, connectDiscord else { return }
        // Engage only on a live authenticated session, but always allow *release*: on
        // disconnect the client sets isConnected=false then occupancy=0, and that 0 must
        // still resume the routes it paused.
        let occupied = occupancy >= 2 && discord.isConnected
        if occupied, !discordOccupied {
            discordOccupied = true
            engageFromSignal()
        } else if !occupied, discordOccupied {
            discordOccupied = false
            releaseIfNobodyElse()
        }
    }

    // MARK: - Gather conversation auto-pause

    /// Adopts the desktop Gather login if we don't have one yet, then connects the
    /// observer. `generation` drops a task that lost a race with a toggle-off or an
    /// office change.
    func startGatherIfEnabled(generation: Int) async {
        guard connectGather, generation == gatherStartGeneration else { return }
        if GatherSecretStore.get(account: GatherSecretStore.refreshToken) == nil {
            gather.note("Reading the Gather login…")
            do {
                let identity = try await GatherSession.adoptDesktopSession()
                guard connectGather, generation == gatherStartGeneration else { return }
                gather.remember(identity)
            } catch {
                guard generation == gatherStartGeneration else { return }
                gather.note(error.localizedDescription)
                return
            }
        }
        guard connectGather, generation == gatherStartGeneration, !gather.isConnected else { return }
        gather.onOccupancyChanged = { [weak self] n in self?.gatherOccupancyChanged(n) }
        gather.onConnectionChanged = { [weak self] _ in self?.updateBackgroundCadence() }
        gather.onSpaceChosen = { [weak self] id in
            guard let self, self.gatherSpaceID != id else { return }
            self.gatherSpaceID = id
        }
        gather.start(preferredSpaceID: gatherSpaceID)
    }

    /// Flips the opt-in. Turning it off releases a pause Gather itself was holding,
    /// and leaves a Zoom/Discord hold alone.
    func setGatherConnected(_ on: Bool) {
        connectGather = on
        gatherStartGeneration += 1
        let generation = gatherStartGeneration
        if on {
            Task { await startGatherIfEnabled(generation: generation) }
        } else {
            let wasHolding = gatherOccupied
            gather.stop()
            gatherOccupied = false
            if wasHolding { releaseIfNobodyElse() }
            updateBackgroundCadence()
        }
    }

    /// Points the observer at a different office. No-op when the id didn't change,
    /// so resolving the default office during connect doesn't reconnect.
    func selectGatherSpace(_ id: String) {
        guard id != gatherSpaceID else { return }
        gatherSpaceID = id
        guard connectGather else { return }
        gatherStartGeneration += 1
        let generation = gatherStartGeneration
        Task { await restartGather(generation: generation) }
    }

    /// Re-reads the desktop app's session (after an account switch) and reconnects
    /// if the opt-in is on.
    func refreshGatherLogin() {
        gatherStartGeneration += 1
        let generation = gatherStartGeneration
        Task { await adoptAndMaybeReconnect(generation: generation) }
    }

    private func restartGather(generation: Int) async {
        let wasHolding = gatherOccupied
        gather.stop()
        gatherOccupied = false
        if wasHolding { releaseIfNobodyElse() }
        await startGatherIfEnabled(generation: generation)
    }

    private func adoptAndMaybeReconnect(generation: Int) async {
        gather.note("Reading the Gather login…")
        do {
            let identity = try await GatherSession.adoptDesktopSession()
            guard generation == gatherStartGeneration else { return }
            gather.remember(identity)
            gather.note(identity.email.map { "Signed in as \($0)" } ?? "Gather login saved")
            guard connectGather else { return }
            await restartGather(generation: generation)
        } catch {
            guard generation == gatherStartGeneration else { return }
            gather.note(error.localizedDescription)
        }
    }

    /// Gather-driven auto-pause. Occupancy is already 0 for Busy, Away, and focus
    /// statuses, and for an empty or solo cluster. Shares the hold with Discord and
    /// the audio heuristic so one of them ending doesn't resume over the others.
    func gatherOccupancyChanged(_ occupancy: Int) {
        updateBackgroundCadence()
        guard autoPauseDuringCalls, connectGather else { return }
        let occupied = occupancy >= 2 && gather.isConnected
        if occupied, !gatherOccupied {
            gatherOccupied = true
            engageFromSignal()
        } else if !occupied, gatherOccupied {
            gatherOccupied = false
            releaseIfNobodyElse()
        }
    }
}
