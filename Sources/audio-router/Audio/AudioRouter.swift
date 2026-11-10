import Foundation
import AppKit
import os.log
import Observation

/// Manages the set of active per-app audio routes.
///
/// Each route owns one `RouteEngine` (a single private aggregate combining the
/// app's process tap with the chosen output device). The router resolves apps and
/// devices from user input, applies per-app gain, tracks an optional per-device
/// software-volume multiplier (used by the hotkey path when a device exposes no
/// hardware volume), and persists routes to the shared `routes.json`.
/// Carries a weak `AudioRouter` reference into a `@Sendable` callback that is delivered on
/// the main queue (the router's home). The router itself is deliberately not `Sendable`;
/// this box only asserts that dereferencing it on main is safe — the same contract the
/// main-run-loop timer closures rely on.
private final class WeakRouterRef: @unchecked Sendable {
    weak var value: AudioRouter?
    init(_ value: AudioRouter) { self.value = value }
}

// NOTE: `@Observable` must sit immediately above `AudioRouter` (only doc comments may
// intervene). It was previously stranded above `WeakRouterRef` — inserted between the
// router's doc comment and its attribute — so the macro attached to the weak-ref box and
// `AudioRouter` was NOT actually observable. The UI relies on `currentAudioProcesses` (and,
// as of issue #62, `deadCaptureRoutes`) driving SwiftUI re-renders on the process-poll tick,
// which only holds when the router itself is observable.
@Observable
final class AudioRouter {
    private let logger = Logger(subsystem: "audio-router", category: "AudioRouter")

    private var activeRoutes: [String: ActiveRoute] = [:] // key = lowercased appIdentifier

    /// Per-device software volume multiplier (0...1), applied on top of each route's
    /// per-app gain. Only used when a device has no settable hardware volume. Not persisted.
    private var deviceSoftwareVolumes: [String: Float] = [:]

    /// Live per-route recordings, keyed by the lowercased `activeRoutes` key.
    /// `@Observable`, so the UI reflects which routes are recording plus their start time and
    /// dropped-frame count. The `RouteRecorder` that actually drains the ring lives in
    /// `recorders`; this is the observable mirror. Never persisted — a recording is a live
    /// session that a restart / rebuild ends.
    private(set) var activeRecordings: [String: RecordingInfo] = [:]
    /// The writer object per recording route. Separate from the engine so a route
    /// rebuild/teardown stops + finalizes the recording cleanly (the recording does not
    /// silently follow the route onto a fresh aggregate).
    private var recorders: [String: RouteRecorder] = [:]

    /// Observable snapshot of one live recording. `droppedFrames` is refreshed off the
    /// process-poll tick.
    struct RecordingInfo: Equatable {
        let startedAt: Date
        let fileURL: URL
        var droppedFrames: Int
    }

    /// Invoked on the main queue when a live recording aborts because its disk writer failed
    /// (full/slow disk). By the time this fires the router has already disarmed + closed the
    /// recording and dropped its `activeRecordings` entry; the UI layer sets this to surface an
    /// error banner. Keeps the layering clean — the router owns the state, the store owns the UI.
    var onRecordingFailed: ((_ appName: String) -> Void)?

    /// Invoked on the main run loop when a recording is finalized by an *internal* route
    /// rebuild (device health event / wake / reconcile) rather than a user Stop. Carries the
    /// app name + saved file URL so the UI layer can surface the same "Saved to…" banner the
    /// manual stop uses — otherwise a live take would vanish silently on a rebuild. Same
    /// main-confinement contract as `onRecordingFailed`; nil (and a no-op) in CLI mode.
    var onRecordingSaved: ((_ appName: String, _ url: URL) -> Void)?

    /// Multiplier applied to a route's gain while it is transiently "ducked" by the
    /// focus flow (auto-pause-on-call / Discord occupancy) in duck mode. 0...1; lower =
    /// quieter. Not persisted — ducking is always transient, like a focus mute.
    /// Changing it re-publishes the gain of every currently-ducked engine, so dragging
    /// the Settings slider during an active duck is audible immediately — otherwise a
    /// ducked route would keep the level from when `setDucked` ran.
    var duckLevel: Float = 0.25 {
        didSet {
            guard duckLevel != oldValue else { return }
            for route in activeRoutes.values where route.isDucked {
                route.engine.setGain(effectiveGain(for: route))
            }
        }
    }

    /// Output-device UIDs present at the last `reconcileRoutes()`. Used to detect
    /// when a route's target device (re)appears or disappears. `nil` until the first
    /// reconcile establishes the baseline.
    private var lastAvailableUIDs: Set<String>?

    var routes: [ActiveRoute] { Array(activeRoutes.values) }

    /// Persisted routes whose target output device is not currently present, so no
    /// live engine exists for them. Surfaced by the UI as dimmed "Device disconnected"
    /// rows (instead of vanishing, which reads as deleted); the route rebuilds
    /// automatically when its device returns. Recomputed by `reconcileRoutes`.
    private(set) var suspendedRoutes: [SuspendedRoute] = []

    /// Live list of audio-producing processes, refreshed by a timer for the UI.
    var currentAudioProcesses: [AudioProcessInfo] = ProcessDetector.listAudioProcesses()
    /// Lowercased bundle IDs of every currently-running app, refreshed alongside
    /// `currentAudioProcesses` on the same timer tick. Lets `AppStore.isAppRunning`
    /// consult a cached set instead of bridging the whole `NSWorkspace.runningApplications`
    /// array per route row per tick. `@Observable`, so callers re-evaluate as it changes.
    private(set) var runningBundleIDs: Set<String> = AudioRouter.snapshotRunningBundleIDs()
    private var processRefreshTimer: Timer?
    /// The externally-requested process-poll cadence (fast = 1.5 s, slow = ~10 s), driven by
    /// `AppStore` from UI visibility and the auto-pause trigger.
    private var processMonitorFast = true
    /// Router-internal override that forces the fast cadence while any route is parked by
    /// idle suspension, so a resumed route recovers audio within ~1.5 s of its app playing
    /// again (rather than up to ~10 s on the slow poll). OR'd with `processMonitorFast`.
    private var forceFastForIdleResume = false
    /// The cadence currently installed on `processRefreshTimer` (nil = no timer), so an
    /// override flip only re-installs the timer when the effective interval actually changes.
    private var installedFast: Bool?
    /// Per-route wall-clock of when the route's app was last seen producing audio (present in
    /// `currentAudioProcesses`). Keyed by the lowercased `activeRoutes` key. Drives idle
    /// suspension: no audio for `idleSuspendAfter` ⇒ park the engine's IOProc.
    private var lastAudioSeen: [String: Date] = [:]
    /// How long a route's app must be silent (absent from `currentAudioProcesses`) before its
    /// IOProc is suspended. Conservative, so a brief gap between tracks never parks a route.
    private static let idleSuspendAfter: TimeInterval = 30
    /// Per-route wall-clock of the last relaunch-driven rebuild, keyed by the lowercased
    /// `activeRoutes` key, so a failing rebuild can't hot-loop. See `evaluateRelaunchRebuild`.
    private var lastRelaunchRebuild: [String: Date] = [:]
    /// Minimum spacing between relaunch rebuilds of the same route.
    private static let relaunchRebuildInterval: TimeInterval = 10

    // MARK: Dead-capture health (issue #62)

    /// Route keys currently exhibiting the "engine alive but capturing nothing" signature
    /// (the app IS producing audio per `currentAudioProcesses`, yet the tap level has stayed
    /// ~0 for a sustained window). This is the known Bluetooth-format-renegotiation dead-route
    /// case: the engine stays up, the device never leaves the device list, so `reconcileRoutes`
    /// never fires and the route silently captures nothing. `@Observable`-tracked (it's a stored
    /// property of this `@Observable` type), so mutating it re-renders the route row's "No signal"
    /// badge — `engine.currentLevel` alone is a raw pointer read and can't drive a re-render.
    /// Keyed by the lowercased `activeRoutes` key (== `ActiveRoute.appIdentifier`).
    private(set) var deadCaptureRoutes: Set<String> = []
    /// Per-route wall-clock of when the no-signal signature was first observed *continuously*.
    /// Reset the instant the signature breaks (level recovers, app stops producing, route gets
    /// muted/ducked/parked), so the sustained-window measurement re-arms cleanly.
    private var noSignalSince: [String: Date] = [:]
    /// Route keys for which a health rebuild has already been fired this detection episode, so
    /// recovery is attempted AT MOST ONCE per episode — not a retry loop. Cleared when the route
    /// recovers (signature breaks) or the route is removed, which re-arms a future episode.
    /// A key is inserted only when `handleEngineHealthRestart` actually INITIATED the rebuild —
    /// its silent early-returns (stale engine, shared 10 s rate limiter) must not consume the
    /// one-shot, or the promised rebuild would never happen and never retry.
    private var deadCaptureRebuildAttempted: Set<String> = []
    /// Route keys whose suppressed-by-rate-limiter warning has already been logged this episode,
    /// so the natural next-tick retry (every 1.5 s until the limiter window passes) doesn't spam
    /// the log. Cleared with the rest of the episode state in `clearCaptureHealth`.
    private var deadCaptureSuppressionLogged: Set<String> = []
    /// Router-internal override forcing the fast poll cadence while ANY route's dead-capture
    /// episode is still UNRESOLVED — under suspicion but not yet confirmed, or confirmed with the
    /// one-shot rebuild not yet consumed — so once the signature appears, confirmation and the
    /// recovery land within a few seconds even if the UI is closed. Once a route is confirmed
    /// dead AND its one-shot rebuild has been consumed (rebuild didn't clear the fault), that
    /// route stops forcing the fast poll: pinning 1.5 s indefinitely for a permanently-dead
    /// route would break the idle-cost contract, and its RECOVERY detection rides the coarse
    /// cadence fine (recovery clears on any tick). OR'd into `pollShouldBeFast` alongside
    /// `forceFastForIdleResume`.
    private var forceFastForHealthWatch = false
    /// How long the no-signal signature must persist continuously before the route is flagged
    /// dead-capture. Comfortably longer than a between-track gap (during which the app leaves
    /// `currentAudioProcesses`, breaking the signature anyway) and than a fresh tap's attach
    /// latency, so a normal pause or route start never trips it.
    ///
    /// Known limitation: `currentAudioProcesses` keys on `kAudioProcessPropertyIsRunningOutput`,
    /// which stays true for an app rendering *digital silence* (a game sitting in a menu, a
    /// stalled stream, an idle WebAudio page), so an app sustaining intentional silence can
    /// still false-positive. The generous threshold, the one-shot rebuild per episode, and
    /// `handleEngineHealthRestart`'s rate limiter bound the harm — and recording routes are
    /// exempt from the automatic rebuild entirely (a false positive must never kill a take).
    private static let deadCaptureThreshold: TimeInterval = 10
    /// Level at or below which the tap is treated as delivering digital silence. A genuinely
    /// broken tap yields exactly 0 (RMS of a silent buffer); real audio — even quiet content —
    /// sits far above this, so it isn't mistaken for a dead route.
    private static let deadCaptureLevelFloor: Float = 1e-5
    /// Below this effective gain the level is legitimately ~0 regardless of what the tap
    /// captures (`currentLevel` = raw tap RMS × gain), so detection is skipped — this is what
    /// gates out a muted route or a slider dragged to 0, which are NOT the broken-route case.
    private static let deadCaptureGainFloor: Float = 1e-4

    private var config = AppConfig.load()
    private var statusTimer: Timer?

    /// Advisory label of the last-applied profile, mirrored from `config.activeProfile`.
    /// A genuine user route mutation clears it (the live set no longer matches the named
    /// snapshot); `applyProfile` sets it. Rebuilds/reconciles must NOT clear it — they run
    /// inside `withProfileLabelPreserved`. Read observably by the UI. Seeded from disk (a
    /// second tiny load, so it doesn't depend on `config`'s initializer ordering).
    private var activeProfileLabel: String? = AppConfig.load().activeProfile
    /// True while an internal rebuild/reconcile/restore path is running, so the
    /// `persistRoutes()` calls its `addRoute`/`removeRoute` make don't clear the
    /// active-profile label. Set/restored by `withProfileLabelPreserved` (and by
    /// `applyProfile`, which sets the label it's about to write).
    private var suppressActiveProfileClear = false
    /// Assistant attenuation is independent of persisted/manual mute and survives rebuilds.
    private var assistantMutedKeys: Set<String> = []
    private var assistantMutation = false
    private var callBypassedKeys: Set<String> = []
    private(set) var manualRevision = 0

    @MainActor
    func setAssistantSilenced(_ keys: Set<String>) {
        guard keys != assistantMutedKeys else { return }
        assistantMutedKeys = keys
        for route in routes { route.engine.setGain(effectiveGain(for: route)) }
    }

    /// A browser that becomes the call source must stop being re-rendered as media.
    /// Preserve its route intent and let the call app use its own/system output.
    @MainActor
    func setListeningCallBypasses(_ sourceIDs: Set<String>) {
        let keys = Set(config.routes.filter { sourceIDs.contains(($0.appBundleID ?? $0.restoreIdentifier).lowercased()) }
            .map { $0.restoreIdentifier.lowercased() })
        let released = !callBypassedKeys.subtracting(keys).isEmpty
        callBypassedKeys = keys
        for key in keys where !isRecording(key) {
            activeRoutes[key]?.engine.stop()
            activeRoutes.removeValue(forKey: key)
        }
        if released { reconcileRoutes() }
    }

    func configuration(for identifier: String) -> RouteConfig? {
        config.routes.first { $0.restoreIdentifier.lowercased() == identifier.lowercased()
            || $0.appBundleID?.lowercased() == identifier.lowercased() }
    }

    @MainActor
    @discardableResult
    func applyListeningOutput(sourceID: String, deviceUID: String) throws -> String {
        let previous = configuration(for: sourceID)
        let key = previous?.restoreIdentifier ?? sourceID
        guard !isRecording(key) else { throw ControlError("Stop recording this app before changing its output.") }
        let wasAssistant = assistantMutation
        assistantMutation = true
        defer { assistantMutation = wasAssistant }
        return try addRoute(appIdentifier: key, deviceUIDOrName: deviceUID,
            secondaryDeviceUIDOrName: previous?.secondaryDeviceUID,
            volume: previous?.volume ?? 1, allowBoost: previous?.allowBoost ?? false,
            muted: previous?.muted ?? false, balance: previous?.balance,
            eqEnabled: previous?.eqEnabled, eqLow: previous?.eqLow, eqMid: previous?.eqMid, eqHigh: previous?.eqHigh)
    }

    @MainActor
    func restoreListeningOutput(sourceID: String, snapshot: RouteConfig?) throws {
        let key = configuration(for: sourceID)?.restoreIdentifier ?? sourceID
        guard !isRecording(key) else { throw ControlError("Stop recording this app before undoing or removing its route.") }
        let wasAssistant = assistantMutation; assistantMutation = true
        defer { assistantMutation = wasAssistant }
        if let snapshot { _ = try applyListeningOutput(sourceID: sourceID, deviceUID: snapshot.deviceUID) }
        else { removeRoute(for: sourceID) }
    }

    struct ActiveRoute: Identifiable, Equatable {
        var id: String { appIdentifier }
        let appIdentifier: String
        let bundleID: String?
        let displayName: String
        let targetDevice: AudioDeviceInfo
        /// Optional SECOND output device this route also renders onto (multi-output, issue
        /// #27). `nil` for an ordinary single-output route; also `nil` while the configured
        /// secondary is disconnected (the route runs single-output and re-attaches it when the
        /// device returns — see `reconcileRoutes`). The persisted intent lives on `RouteConfig`.
        let secondaryDevice: AudioDeviceInfo?
        /// The persisted SECONDARY-output *intent*: the device UID/name the user asked this
        /// route to also play on, kept regardless of whether that device is currently connected.
        /// `secondaryDevice` above is the RESOLVED device (nil when the intent's device is
        /// absent), so the two differ exactly while the secondary is disconnected. Every
        /// persist / undo / retarget / addRoute-fast-path comparison carries the INTENT, not the
        /// resolved device, so an absent secondary is never silently dropped or resurrected.
        let secondaryIntentUID: String?
        let secondaryIntentName: String?
        var volume: Float
        /// Whether this app may exceed 100% (up to 200%). Mirrors `RouteConfig.allowBoost`.
        var allowBoost: Bool
        /// Whether this route is muted (engine gain forced to 0) regardless of `volume`.
        /// Orthogonal to the slider so unmuting restores the exact level. Mirrors
        /// `RouteConfig.muted`.
        var isMuted: Bool = false
        /// Whether this route is transiently ducked (gain lowered to `duckLevel`) by the
        /// focus flow's duck mode. Orthogonal to `isMuted`; never persisted.
        var isDucked: Bool = false
        /// Stereo balance, −1 (full left) … 0 (center) … +1 (full right). Mirrors
        /// `RouteConfig.balance`; applied to the engine's front L/R output channels.
        var balance: Float = 0
        /// Whether the 3-band EQ is engaged. Mirrors `RouteConfig.eqEnabled`.
        var eqEnabled: Bool = false
        /// EQ band gains in dB (−12…+12): low shelf, mid peak, high shelf. Mirror
        /// `RouteConfig.eqLow/eqMid/eqHigh`; kept even while `eqEnabled` is false.
        var eqLow: Float = 0
        var eqMid: Float = 0
        var eqHigh: Float = 0
        /// PIDs the route's tap was created against. Non-empty only for a PID-pinned route
        /// (a Safari web app, or any route on macOS < 26 with no bundle-ID tap): those go
        /// dead if the app relaunches under a new pid, so the poll tick watches them and
        /// rebuilds. Empty for a bundle-ID tap (macOS 26+), which re-attaches itself.
        let tapPIDs: [pid_t]
        /// Whether this route targets a Safari web app (tapped via its live GPU helper). Its
        /// relaunch check re-resolves the helper by web-app identity, not by bundle id.
        let isWebApp: Bool
        /// Whether this route tracks the system default output device rather than a fixed
        /// one. `targetDevice` still holds the concrete device the engine is built against
        /// (the default resolved at build time); this flag drives the UI label and the
        /// re-resolve when the default changes. Its on-disk `deviceUID` is the sentinel.
        let followsSystemDefault: Bool
        let engine: RouteEngine

        /// The per-app gain ceiling this route currently enforces: 2.0 when boosted, else 1.0.
        var volumeCeiling: Float { allowBoost ? 2.0 : 1.0 }

        /// The `deviceUID` to persist for this route: the sentinel for a follow-default
        /// route (so it keeps following across restarts), else the concrete device UID.
        var persistDeviceUID: String {
            followsSystemDefault ? RouteConfig.systemDefaultUID : targetDevice.uid
        }

        /// Human-readable target for status output: names the resolved device, tagged when
        /// the route is tracking the system default. A multi-output route reads as the pair
        /// "Speakers + AirPods".
        var deviceLabel: String {
            let primary = followsSystemDefault ? "System Default (\(targetDevice.name))" : targetDevice.name
            if let secondaryDevice { return "\(primary) + \(secondaryDevice.name)" }
            return primary
        }

        static func == (lhs: ActiveRoute, rhs: ActiveRoute) -> Bool {
            lhs.appIdentifier == rhs.appIdentifier &&
            lhs.bundleID == rhs.bundleID &&
            lhs.displayName == rhs.displayName &&
            lhs.targetDevice.uid == rhs.targetDevice.uid &&
            lhs.secondaryDevice?.uid == rhs.secondaryDevice?.uid &&
            lhs.secondaryIntentUID == rhs.secondaryIntentUID &&
            lhs.volume == rhs.volume &&
            lhs.allowBoost == rhs.allowBoost &&
            lhs.isMuted == rhs.isMuted &&
            lhs.isDucked == rhs.isDucked &&
            lhs.balance == rhs.balance &&
            lhs.eqEnabled == rhs.eqEnabled &&
            lhs.eqLow == rhs.eqLow &&
            lhs.eqMid == rhs.eqMid &&
            lhs.eqHigh == rhs.eqHigh &&
            lhs.followsSystemDefault == rhs.followsSystemDefault
        }
    }

    /// A persisted route whose target device is currently absent (see `suspendedRoutes`).
    /// Carries just what the UI needs to render a placeholder row and offer removal.
    struct SuspendedRoute: Identifiable, Equatable {
        /// Lowercased restore identifier — the same key `addRoute` would rebuild under.
        let id: String
        let displayName: String
        let bundleID: String?
        let deviceName: String
    }

    deinit { stopAll() }

    // MARK: - Process monitoring

    @MainActor
    func startProcessMonitoring() {
        installProcessTimer()
    }

    /// Switches the process poll between its fast (1.5 s) and slow (~10 s) cadence.
    /// `AppStore` drives this from UI visibility and the auto-pause trigger so an all-day
    /// menu-bar app isn't sweeping the HAL + NSWorkspace every 1.5 s with nothing watching.
    /// The effective cadence also honours `forceFastForIdleResume`; `installProcessTimer`
    /// no-ops when the resulting interval is unchanged and a timer is already running.
    @MainActor
    func setProcessMonitoringInterval(fast: Bool) {
        processMonitorFast = fast
        installProcessTimer()
    }

    /// Effective poll cadence: fast when the external request, the idle-resume override, or the
    /// dead-capture health watch wants it.
    private var pollShouldBeFast: Bool {
        processMonitorFast || forceFastForIdleResume || forceFastForHealthWatch
    }

    /// Not `@MainActor`: it runs on the main run loop (where the timer fires and its
    /// `@MainActor` callers already are), but staying non-isolated lets the `@Sendable` timer
    /// closure re-install the timer for a cadence change without sending non-Sendable `self`
    /// to the main actor — the same reason the tick body below is non-isolated.
    private func installProcessTimer() {
        let fast = pollShouldBeFast
        guard installedFast != fast || processRefreshTimer == nil else { return }
        installedFast = fast
        processRefreshTimer?.invalidate()
        // Install in .common (not the default-only .scheduledTimer) so the snapshot keeps
        // refreshing while the menu-bar popover is in an event-tracking loop (slider drag /
        // open device picker). That reassignment is what re-fires the menu bar's active-only
        // filter, so a default-mode timer would stall it during interaction. The CLI metering
        // timer uses .common for the same reason.
        let timer = Timer(timeInterval: fast ? 1.5 : 10.0, repeats: true) { [weak self] _ in
            self?.pollProcesses()
        }
        RunLoop.main.add(timer, forMode: .common)
        processRefreshTimer = timer
    }

    /// One process-poll tick: refresh the audio-process + running-app snapshots, then run
    /// the idle-suspension decision. Runs on the main run loop (where the timer fires).
    private func pollProcesses() {
        currentAudioProcesses = ProcessDetector.listAudioProcesses()
        runningBundleIDs = AudioRouter.snapshotRunningBundleIDs()
        evaluateRelaunchRebuild()
        evaluateIdleSuspension()
        evaluateCaptureHealth()
        refreshRecordingStats()
    }

    /// Rebuilds a PID-pinned route whose tap points at a dead process — the app quit and
    /// relaunched under a new pid, or (Safari web app) WebKit recycled its GPU helper — so
    /// audio recovers without the user re-adding the route. Bundle-ID-tapped routes
    /// (macOS 26+) re-attach themselves via `TapAutoStart` and are skipped (empty `tapPIDs`).
    /// Rate-limited per route so a failing rebuild can't hot-loop. Runs each poll tick on the
    /// main run loop (before idle suspension, so a resumed route isn't restarted on a dead pid).
    private func evaluateRelaunchRebuild() {
        let now = Date()
        // Collect first, rebuild after: `rebuildRouteFromConfig` mutates `activeRoutes`,
        // which must not happen while iterating it.
        var toRebuild: [(key: String, route: ActiveRoute)] = []
        for (key, route) in activeRoutes {
            guard route.engine.mode != .meter, !route.tapPIDs.isEmpty else { continue }
            // The pid currently producing this route's audio — nil while the app is silent,
            // in which case there is nothing to compare (idle suspension handles quiet routes).
            guard let livePID = livePID(for: route), !route.tapPIDs.contains(livePID) else { continue }
            let last = lastRelaunchRebuild[key] ?? .distantPast
            guard now.timeIntervalSince(last) >= Self.relaunchRebuildInterval else { continue }
            lastRelaunchRebuild[key] = now
            toRebuild.append((key, route))
        }
        for (key, route) in toRebuild {
            rebuildRouteFromConfig(key: key, route: route, reason: "app relaunched under new pid")
        }
        // Forget rate-limit timestamps for routes that no longer exist ANYWHERE — live or
        // configured. A dead-but-still-configured route must KEEP its timestamp: the reconcile
        // resurrection pass rate-limits through this map, and wiping the entry every poll tick
        // would let a persistently un-buildable route retry on every reconcile.
        let configuredKeys = Set(config.routes.map { $0.restoreIdentifier.lowercased() })
        lastRelaunchRebuild = lastRelaunchRebuild.filter {
            activeRoutes[$0.key] != nil || configuredKeys.contains($0.key)
        }
    }

    /// Whether the route's app is currently running (not necessarily producing audio).
    /// PID-pinned routes (web apps) check their pinned pids directly; everything else
    /// consults the cached running-bundle-ID snapshot.
    private func isAppRunning(_ route: ActiveRoute) -> Bool {
        if !route.tapPIDs.isEmpty {
            return route.tapPIDs.contains { kill($0, 0) == 0 }
        }
        guard let bundle = route.bundleID?.lowercased() else { return false }
        return runningBundleIDs.contains(bundle)
    }

    /// An app just launched (NSWorkspace notification, forwarded by the app delegate):
    /// wake any parked route for it NOW — seconds before it could play — so the tap has
    /// an active reader (and therefore an enforced mute) from the app's first buffer.
    /// This replaces waiting for the audio poll, whose latency was the audible leak.
    @MainActor
    func handleAppLaunched(bundleID: String) {
        let bundle = bundleID.lowercased()
        for route in activeRoutes.values where !route.engine.isIORunning {
            guard route.bundleID?.lowercased() == bundle else { continue }
            route.engine.resumeIO()
            logger.info("Route IO resumed (app launched): \(route.displayName)")
        }
    }

    /// The pid currently producing a route's audio. A Safari web app resolves via its
    /// web-app identity (its audio helper reports the generic WebKit GPU id, not its own),
    /// everything else by bundle id. nil when the app isn't producing audio right now.
    private func livePID(for route: ActiveRoute) -> pid_t? {
        if route.isWebApp {
            return ProcessDetector.webAppAudioProcess(forIdentifier: route.appIdentifier,
                                                      in: currentAudioProcesses)?.pid
        }
        guard let bundle = route.bundleID?.lowercased() else { return nil }
        return currentAudioProcesses.first {
            $0.bundleID?.lowercased() == bundle || $0.webAppBundleID?.lowercased() == bundle
        }?.pid
    }

    /// Parks the IOProc of any live route whose app has been silent (absent from
    /// `currentAudioProcesses`) for `idleSuspendAfter`, and resumes one the instant its app
    /// produces audio again — so a paused app doesn't wake the output device's real-time
    /// thread all day. Runs each poll tick (UI mode only; the CLI has no such timer). While
    /// any route is parked it forces the fast poll so resume lands within ~1.5 s.
    private func evaluateIdleSuspension() {
        let now = Date()
        var anyParked = false
        for (key, route) in activeRoutes {
            // A metering-only engine never drives an output device, so there is nothing to
            // park; and a route with no resolvable identity (a free-text CLI name) can't be
            // matched against the audio snapshot, so we can't tell whether it's producing
            // audio — leave it running.
            if route.engine.mode == .meter || route.bundleID == nil { continue }

            if isProducingAudio(route) {
                lastAudioSeen[key] = now
                if !route.engine.isIORunning {
                    route.engine.resumeIO()
                    logger.info("Route IO resumed (audio detected): \(route.displayName)")
                }
            } else {
                let last = lastAudioSeen[key] ?? now
                lastAudioSeen[key] = last // seed on first sight so a new route gets its grace window
                // Never park a recording route: suspending the IOProc stops the render thread,
                // so the recording would silently capture nothing while its timer keeps ticking.
                // Park ONLY when the route's app is not running (issue #73, hardware-
                // verified): `mutedWhenTapped` — and even a hard `.muted` rewrite the HAL
                // *accepts* (`applied=true`) — is not enforced while nothing reads the
                // tap, so parking a running-but-paused app leaked its first post-resume
                // audio to the default device. A closed app can't produce audio, so
                // parking is safe there and that's where the battery win lives (routes
                // held overnight); a running app keeps its IOProc, keeping the mute real.
                if route.engine.isIORunning, recorders[key] == nil,
                   now.timeIntervalSince(last) >= Self.idleSuspendAfter,
                   !isAppRunning(route) {
                    route.engine.suspendIO(wakePIDs: route.tapPIDs)
                    logger.info("Route IO suspended (app closed, idle \(Int(Self.idleSuspendAfter))s): \(route.displayName)")
                }
            }
            if !route.engine.isIORunning { anyParked = true }
        }
        // Forget timestamps for routes that no longer exist so the map can't grow unbounded.
        lastAudioSeen = lastAudioSeen.filter { activeRoutes[$0.key] != nil }

        if anyParked != forceFastForIdleResume {
            forceFastForIdleResume = anyParked
            installProcessTimer()
        }
    }

    /// Whether this route's app currently appears in the audio-process snapshot — i.e. it's
    /// actively producing audio right now. Matches the same identity the "Waiting to play"
    /// badge uses (`AppStore.isAppRunning`): bundle id, plus a Safari web app's
    /// `webAppBundleID` (its route is keyed on the shell id while the helper reports the
    /// generic `com.apple.WebKit.GPU` id). A route without a bundle id never matches.
    private func isProducingAudio(_ route: ActiveRoute) -> Bool {
        guard let bundle = route.bundleID?.lowercased() else { return false }
        return currentAudioProcesses.contains {
            $0.bundleID?.lowercased() == bundle || $0.webAppBundleID?.lowercased() == bundle
        }
    }

    /// Detects the "engine alive but capturing nothing" dead-route case (issue #62): a route
    /// whose app IS producing audio while the tap's level stays at digital silence for
    /// `deadCaptureThreshold`. This is the Bluetooth-format-renegotiation failure — the engine
    /// stays up, the output device never leaves the device list, so neither `reconcileRoutes`
    /// nor the health listeners fire, and the route silently goes dead. Runs each poll tick on
    /// the main run loop (AFTER `evaluateIdleSuspension`, so a just-resumed route already reads
    /// `isIORunning == true`).
    ///
    /// State machine, per live route:
    ///   • Signature seen (see `isDeadCaptureSuspect`) ⇒ stamp `noSignalSince` on first sight;
    ///     once it has held for `deadCaptureThreshold`, flag the route (drives the "No signal"
    ///     badge) and fire ONE rebuild via the existing rate-limited `handleEngineHealthRestart`.
    ///     The one-shot is consumed only when the rebuild actually INITIATED (the handler
    ///     returns `true`); a rate-limiter suppression retries naturally on later ticks.
    ///     Recording routes are exempt from the automatic rebuild (a false positive must never
    ///     finalize a live take) — their one-shot stays armed until the recording stops.
    ///   • Signature broken on a LIVE route ⇒ clear all per-route health state, re-arming a
    ///     future episode. A route that vanished from `activeRoutes` while its config row
    ///     survives (a FAILED rebuild keeps the row via `persistConfigOnly`) keeps its badge —
    ///     see the prune below.
    /// A rebuild that doesn't clear the fault leaves the badge up (user falls back to
    /// remove/re-add) rather than hot-looping, and once that one-shot is consumed the route
    /// stops forcing the fast poll (see `forceFastForHealthWatch`).
    private func evaluateCaptureHealth() {
        let now = Date()
        // Collect confirmed keys first: `handleEngineHealthRestart` rebuilds the route (mutating
        // `activeRoutes`), which must not happen while iterating it.
        var toRebuild: [(key: String, engine: RouteEngine)] = []
        for (key, route) in activeRoutes {
            guard isDeadCaptureSuspect(route) else {
                clearCaptureHealth(key)
                continue
            }
            let since = noSignalSince[key] ?? now
            noSignalSince[key] = since
            guard now.timeIntervalSince(since) >= Self.deadCaptureThreshold else { continue }
            if !deadCaptureRoutes.contains(key) {
                // Guarded insert: an unconditional insert every 1.5 s tick would churn the
                // ObservationRegistrar (and re-render every route row) while the flag holds.
                deadCaptureRoutes.insert(key) // @Observable ⇒ re-renders the "No signal" badge
                logger.warning("Dead capture confirmed: \(route.displayName, privacy: .public) is producing audio but the tap has read silence for \(Int(Self.deadCaptureThreshold))s+")
            }
            if !deadCaptureRebuildAttempted.contains(key) {
                if recorders[key] != nil {
                    // Never auto-rebuild a recording route: `rebuildRouteFromConfig` finalizes
                    // any active recording, so a false positive here would kill the take.
                    // Badge still shows; the one-shot stays armed, so the rebuild fires on the
                    // first tick after the recording stops (mirrors the idle-suspension
                    // recording exemption).
                    if !deadCaptureSuppressionLogged.contains(key) {
                        deadCaptureSuppressionLogged.insert(key)
                        logger.info("Dead-capture auto-rebuild skipped for \(route.displayName, privacy: .public): recording active")
                    }
                } else {
                    toRebuild.append((key, route.engine))
                }
            }
        }
        for (key, engine) in toRebuild {
            // Consume the one-shot ONLY when the rebuild actually initiated — the handler's
            // silent early-returns (stale engine, shared 10 s rate limiter) must not latch the
            // flag while the promised rebuild never ran. Left unlatched, the next tick retries
            // naturally once the limiter window passes; the episode-scoped log guard keeps the
            // suppression from spamming every 1.5 s in the meantime.
            if handleEngineHealthRestart(key: key, engine: engine, reason: "dead capture") {
                deadCaptureRebuildAttempted.insert(key)
                deadCaptureSuppressionLogged.remove(key)
            } else if !deadCaptureSuppressionLogged.contains(key) {
                deadCaptureSuppressionLogged.insert(key)
                logger.warning("Dead-capture rebuild suppressed by the rebuild rate limiter for \(key, privacy: .public) — will retry on a later tick")
            }
        }
        // Prune health state only for keys that no longer exist ANYWHERE — live or configured.
        // A FAILED dead-capture rebuild drops the route from `activeRoutes` while keeping its
        // persisted row (`persistConfigOnly`); clearing its state here would erase the
        // "No signal" badge on exactly the failure the badge exists to surface (the UI promise:
        // "if the badge stays, remove and re-add"). Keeping the state also keeps the one-shot
        // latched, so a later reconcile resurrection doesn't re-fire the rebuild; if the
        // resurrected route captures fine, the live-route signature-break path above clears
        // the badge on its next tick.
        let configuredKeys = Set(config.routes.map { $0.restoreIdentifier.lowercased() })
        for key in Array(noSignalSince.keys)
        where activeRoutes[key] == nil && !configuredKeys.contains(key) {
            clearCaptureHealth(key)
        }

        // Idle-cost contract: force the fast poll only while some episode is UNRESOLVED —
        // suspected-but-unconfirmed, or confirmed with the one-shot rebuild not yet consumed.
        // A confirmed-dead route whose rebuild was consumed (and didn't help) drops its
        // contribution: the badge stays, and recovery detection for it rides the coarse
        // cadence, which is fine — recovery clears on any tick. A recording-exempt route keeps
        // the fast poll until its deferred rebuild finally runs (bounded by the recording).
        let watching = noSignalSince.keys.contains { key in
            !(deadCaptureRoutes.contains(key) && deadCaptureRebuildAttempted.contains(key))
        }
        if watching != forceFastForHealthWatch {
            forceFastForHealthWatch = watching
            installProcessTimer()
        }
    }

    /// Whether a route currently shows the dead-capture signature: it's a live output route whose
    /// app is producing audio, yet the tap reports silence. Every clause here is a guard against a
    /// FALSE positive — a legitimately-silent route must never flag:
    ///   • meter mode drives no output device (nothing to rebuild);
    ///   • a bundle-less route (free-text CLI name) can't be matched to the audio snapshot;
    ///   • a parked IOProc (idle-suspended) is expected-silent — its render thread isn't running;
    ///   • a muted/ducked route, or one whose effective gain is ~0, has `currentLevel` legitimately
    ///     at/near 0 because level = raw tap RMS × gain (verified against `RouteEngine.render`), so
    ///     the tap being "silent" tells us nothing about capture health;
    ///   • an app that isn't producing audio (paused) has simply left `currentAudioProcesses` —
    ///     that's the ordinary "Silent" state, not a broken route.
    /// Only when the app is genuinely playing AND the gain is up AND the tap still reads silence is
    /// it the broken-capture case.
    private func isDeadCaptureSuspect(_ route: ActiveRoute) -> Bool {
        guard route.engine.mode != .meter else { return false }
        guard route.bundleID != nil else { return false }
        guard route.engine.isIORunning else { return false }
        guard !route.isMuted, !route.isDucked else { return false }
        guard effectiveGain(for: route) > Self.deadCaptureGainFloor else { return false }
        guard isProducingAudio(route) else { return false }
        return route.engine.currentLevel <= Self.deadCaptureLevelFloor
    }

    /// Clears every per-route dead-capture record, re-arming a future detection episode. Mutates
    /// `deadCaptureRoutes` only when it actually changes, so an unaffected tick doesn't churn the
    /// `@Observable` set (which would re-render every route row needlessly).
    private func clearCaptureHealth(_ key: String) {
        noSignalSince.removeValue(forKey: key)
        deadCaptureRebuildAttempted.remove(key)
        deadCaptureSuppressionLogged.remove(key)
        if deadCaptureRoutes.contains(key) { deadCaptureRoutes.remove(key) }
    }

    /// Snapshots the lowercased bundle IDs of every running app. Called on the main run
    /// loop (the process timer fires there), matching where `NSWorkspace` wants to be read.
    private static func snapshotRunningBundleIDs() -> Set<String> {
        Set(NSWorkspace.shared.runningApplications.compactMap { $0.bundleIdentifier?.lowercased() })
    }

    // MARK: - Routes

    func startInitialRoutes(from configRoutes: [RouteConfig] = []) throws {
        // Launch restore isn't a user mutation, so it must not clear the active-profile label.
        let _profileGuard = beginProfilePreserved(); defer { endProfilePreserved(_profileGuard) }
        let toStart = configRoutes.isEmpty ? config.routes : configRoutes
        for routeCfg in toStart {
            do {
                try addRoute(appIdentifier: routeCfg.restoreIdentifier,
                             deviceUIDOrName: routeCfg.deviceUID,
                             secondaryDeviceUIDOrName: routeCfg.secondaryDeviceUID,
                             volume: routeCfg.volume,
                             allowBoost: routeCfg.allowBoost,
                             muted: routeCfg.muted,
                             balance: routeCfg.balance, eqEnabled: routeCfg.eqEnabled,
                             eqLow: routeCfg.eqLow, eqMid: routeCfg.eqMid, eqHigh: routeCfg.eqHigh)
            } catch {
                logger.error("Failed to start initial route for \(routeCfg.appIdentifier): \(error)")
                if Permissions.isTapCreationNoPermissionError(error) {
                    print("Could not start route for \(routeCfg.appIdentifier): permission not active yet.")
                    print("→ Quit this process completely and run again.")
                }
            }
        }
        startStatusPrinter()
    }

    /// `secondaryDeviceName` is used ONLY as the persisted display-name fallback when the
    /// requested secondary device is currently unresolvable (disconnected) — callers whose
    /// config row no longer exists (undo, retarget rollback) pass the stashed name so the UI
    /// doesn't degrade to showing the raw UID. Ignored when the secondary resolves.
    @discardableResult
    func addRoute(appIdentifier requestedIdentifier: String, deviceUIDOrName: String,
                  secondaryDeviceUIDOrName: String? = nil,
                  secondaryDeviceName: String? = nil, volume: Float = 1.0,
                  allowBoost: Bool = false, muted: Bool = false,
                  balance: Float? = nil, eqEnabled: Bool? = nil,
                  eqLow: Float? = nil, eqMid: Float? = nil, eqHigh: Float? = nil) throws -> String {
        // Chromium "installed web apps" (Chrome/Edge/Brave PWAs) can't be isolated from their
        // browser — every tab and web app shares one audio service — so routing one really
        // routes the whole browser. Redirect a "<browser>.app.<hash>" pick to the browser's
        // bundle id; the Add-Route UI warns the user before they choose it.
        let appIdentifier = ProcessDetector.chromiumBrowserBundleID(forWebApp: requestedIdentifier)
            ?? requestedIdentifier
        let lowerID = appIdentifier.lowercased()

        // "Follow system default": the sentinel isn't a real UID, so resolve it to the
        // current default output device and build the engine against that, while the
        // route remembers it should track the default (persisted as the sentinel).
        // Intercept before ordinary device matching so a device literally named "default"
        // can't shadow the intent.
        let followsSystemDefault = RouteConfig.isSystemDefault(deviceUIDOrName)
        let devices = DeviceManager.listOutputDevices()
        let device: AudioDeviceInfo
        if followsSystemDefault {
            guard let defaultUID = DeviceManager.defaultOutputDeviceUID(),
                  let resolved = devices.first(where: { $0.uid == defaultUID }) else {
                throw NSError(domain: "AudioRouter", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "No system default output device available"])
            }
            device = resolved
        } else {
            // Resolve the target device (UID preferred, then name, then UID substring).
            guard let matched = devices.first(where: { $0.uid == deviceUIDOrName })
                ?? devices.first(where: { $0.name.lowercased().contains(deviceUIDOrName.lowercased()) })
                ?? devices.first(where: { $0.uid.lowercased().contains(deviceUIDOrName.lowercased()) }) else {
                throw NSError(domain: "AudioRouter", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "No device matched '\(deviceUIDOrName)'"])
            }
            device = matched
        }

        // Resolve the optional SECOND output device (multi-output route, issue #27). Unlike
        // the primary it can't "follow the system default" — a companion device must be
        // concrete, keeping the aggregate to one clock master + one drift-compensated slave —
        // and it can't be the same device as the primary. An absent secondary is NOT an error:
        // the route is built single-output and the requested secondary is still persisted, so
        // `reconcileRoutes` re-attaches it when the device returns (mirroring how a vanished
        // primary keeps its config row). Only the sentinel and secondary==primary are rejected.
        var secondaryDevice: AudioDeviceInfo? = nil
        var persistSecondaryUID: String? = nil
        var persistSecondaryName: String? = nil
        if let secReq = secondaryDeviceUIDOrName, !secReq.isEmpty {
            if RouteConfig.isSystemDefault(secReq) {
                throw NSError(domain: "AudioRouter", code: 4, userInfo: [
                    NSLocalizedDescriptionKey: "A second output can't follow the system default — pick a specific device."])
            }
            let matchedSec = devices.first(where: { $0.uid == secReq })
                ?? devices.first(where: { $0.name.lowercased().contains(secReq.lowercased()) })
                ?? devices.first(where: { $0.uid.lowercased().contains(secReq.lowercased()) })
            if let matchedSec {
                if matchedSec.uid == device.uid {
                    // The primary and the configured secondary resolve to the SAME device. For a
                    // FIXED primary that's user error — reject. But a FOLLOW-DEFAULT primary can
                    // legitimately land on the secondary device when the user switches the system
                    // default to it: we can't put one device in the aggregate twice, so build
                    // SINGLE-output for this build while KEEPING the secondary intent persisted.
                    // The state-based reconcile converge re-attaches the secondary the instant the
                    // default moves off this device (guarding on primary != secondary), so no loop.
                    guard followsSystemDefault else {
                        throw NSError(domain: "AudioRouter", code: 5, userInfo: [
                            NSLocalizedDescriptionKey: "The second output must be a different device than the primary."])
                    }
                    logger.info("Follow-default primary equals configured secondary (\(matchedSec.name)); building single-output, keeping secondary intent")
                    persistSecondaryUID = matchedSec.uid
                    persistSecondaryName = matchedSec.name
                    // secondaryDevice stays nil ⇒ single-output build this time.
                } else {
                    secondaryDevice = matchedSec
                    persistSecondaryUID = matchedSec.uid
                    persistSecondaryName = matchedSec.name
                }
            } else {
                // Secondary not present right now: build single-output but remember the intent
                // (and a display name — the caller's stashed one, else any previously-stored
                // one) so reconcile re-attaches it and the UI can still name the device.
                persistSecondaryUID = secReq
                persistSecondaryName = secondaryDeviceName
                    ?? config.routes.first { $0.restoreIdentifier.lowercased() == lowerID }?.secondaryDeviceName
            }
        }

        // Tuning (balance/EQ) the caller didn't specify is inherited — from the live route
        // on a retarget, else from the persisted row — so switching a route's output device
        // never silently resets a hard-panned or EQ'd route back to flat.
        let prior = activeRoutes[lowerID]
            .map { (balance: $0.balance, eqEnabled: $0.eqEnabled, low: $0.eqLow, mid: $0.eqMid, high: $0.eqHigh) }
            ?? config.routes.first { $0.restoreIdentifier.lowercased() == lowerID }
                .map { (balance: $0.balance ?? 0, eqEnabled: $0.eqEnabled ?? false,
                        low: $0.eqLow ?? 0, mid: $0.eqMid ?? 0, high: $0.eqHigh ?? 0) }
        let balance = balance ?? prior?.balance ?? 0
        let eqEnabled = eqEnabled ?? prior?.eqEnabled ?? false
        let eqLow = eqLow ?? prior?.low ?? 0
        let eqMid = eqMid ?? prior?.mid ?? 0
        let eqHigh = eqHigh ?? prior?.high ?? 0

        // Existing route for this app: just retarget/adjust. The follow-default *intent*
        // is part of the target, so switching a fixed route to "System Default" (or back)
        // rebuilds even when it resolves to the same device the route is already on.
        // Snapshot of the outgoing route, captured before we tear it down, so a failed rebuild
        // below can be rolled back instead of destroying a working route (finding: retarget
        // must be transactional). `nil` for a brand-new add (nothing to restore).
        var rollbackSnapshot: RouteConfig? = nil
        if let existing = activeRoutes[lowerID] {
            // Compare the NEW requested secondary INTENT against the live route's intent, not the
            // resolved device — otherwise a disconnected secondary (resolved nil) would read as
            // "no secondary" and the fast path would skip a genuine intent change (or a re-add of
            // the same intent would needlessly rebuild).
            if existing.targetDevice.uid == device.uid, existing.followsSystemDefault == followsSystemDefault,
               existing.secondaryIntentUID == persistSecondaryUID {
                setVolume(for: appIdentifier, to: volume)
                return lowerID
            }
            rollbackSnapshot = routeConfig(from: existing)
            removeRoute(for: appIdentifier) // device / follow-intent / secondary changed → rebuild
        }

        // Resolve the app: prefer a running audio process, fall back to bundle/name.
        // A Safari web app emits audio from a WebKit helper with a *generic* bundle id, so
        // first try to match it by the web app's own identity (unique bundle id or clean
        // name); only then fall back to the ordinary bundle/name search.
        let procs = ProcessDetector.listAudioProcesses()
        let match = ProcessDetector.webAppAudioProcess(forIdentifier: appIdentifier, in: procs)
            ?? procs.first { p in
                (p.bundleID?.lowercased().contains(lowerID) ?? false) || p.name.lowercased().contains(lowerID)
            }
        let isWebApp = match?.isWebApp ?? false
        // Routing/persistence identity. For a web app use its stable, unique
        // `com.apple.Safari.WebApp.<UUID>` id — never the shared `com.apple.WebKit.GPU`
        // helper id, which collides with every other web app and Safari tab (it would
        // mis-restore to the wrong helper and, on the macOS-26 bundle-id tap path, capture
        // *all* WebKit audio).
        let bundleID = (isWebApp ? match?.webAppBundleID : match?.bundleID)
            ?? (appIdentifier.contains(".") ? appIdentifier : nil)
        // Resolve a friendly app name: the web-app name ("YouTube") for a web app, else the
        // clean parent-app name from the bundle id ("Spotify", "Discord") whether live or
        // restored while silent, so an Electron app shows "Discord" not its helper. Fall
        // back to the live process's name, then the raw identifier.
        let displayName = (isWebApp ? match?.webAppName : nil)
            ?? bundleID.flatMap { ProcessDetector.appDisplayName(forBundleID: $0) }
            ?? match?.name
            ?? appIdentifier

        if !Permissions.hasScreenAndSystemAudioRecording {
            throw NSError(domain: "AudioRouter", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "Screen & System Audio Recording permission is required to capture and route app audio."
            ])
        }

        // Clamp the per-app gain to the route's ceiling (100% normally, 200% boosted).
        let clampedVolume = max(0.0, min(allowBoost ? 2.0 : 1.0, volume))

        // A web app is tapped strictly by the live helper's process object — never via the
        // bundle-id tap path: its stable id is the web-app shell's, but the audio is emitted
        // by the generic `com.apple.WebKit.GPU` helper, so a bundle-id tap would either miss
        // it or (matching the generic id) grab every web app's and Safari tab's audio at once.
        let engineBundleIDs: [String] = isWebApp ? [] : (bundleID.map { [$0] } ?? [])
        // On macOS 26+ prefer the bundle-ID tap even when the app is currently live: it
        // survives the app quitting and relaunching under a new pid (a PID-pinned tap would
        // then point at a dead process object and go silent). Web apps stay PID-pinned, and
        // pre-26 has no bundle-ID tap path, so both keep the process-object route.
        var preferBundleTap = false
        if #available(macOS 26.0, *) { preferBundleTap = !isWebApp && !engineBundleIDs.isEmpty }
        let liveProcessObjects = match.flatMap { ProcessDetector.processObject(forPID: $0.pid) }.map { [$0] } ?? []
        let processObjects = preferBundleTap ? [] : liveProcessObjects
        // Record the pids a PID-pinned tap was built against so the poll tick can rebuild the
        // route if the app relaunches under a new pid. A bundle-ID tap re-attaches itself.
        let tapPIDs: [pid_t] = processObjects.isEmpty ? [] : (match.map { [$0.pid] } ?? [])
        let engine = RouteEngine(processObjectIDs: processObjects,
                                 bundleIDs: engineBundleIDs,
                                 name: "router-\(bundleID ?? appIdentifier)",
                                 mode: .route(outputUID: device.uid, secondaryUID: secondaryDevice?.uid))
        // Set gain before the first IO callback; a pre-muted route must not emit a burst.
        engine.setGain(muted || assistantMutedKeys.contains(lowerID) ? 0 :
            clampedVolume * (deviceSoftwareVolumes[device.uid] ?? 1))
        do {
            try engine.start()
        } catch {
            // Transactional retarget: starting the new engine failed AFTER we tore down the
            // working route. Rebuild the old route from its snapshot so it isn't destroyed; if
            // even that fails (its device also vanished), keep the config row so it survives as a
            // suspended/visible route. Never run two engines for one app — the old one is already
            // stopped. Then rethrow the original build error.
            if let rollbackSnapshot {
                do {
                    try addRoute(appIdentifier: rollbackSnapshot.restoreIdentifier,
                                 deviceUIDOrName: rollbackSnapshot.deviceUID,
                                 secondaryDeviceUIDOrName: rollbackSnapshot.secondaryDeviceUID,
                                 secondaryDeviceName: rollbackSnapshot.secondaryDeviceName,
                                 volume: rollbackSnapshot.volume,
                                 allowBoost: rollbackSnapshot.allowBoost,
                                 muted: rollbackSnapshot.muted,
                                 balance: rollbackSnapshot.balance, eqEnabled: rollbackSnapshot.eqEnabled,
                                 eqLow: rollbackSnapshot.eqLow, eqMid: rollbackSnapshot.eqMid,
                                 eqHigh: rollbackSnapshot.eqHigh)
                    logger.info("Retarget failed; rolled back to previous route for \(rollbackSnapshot.restoreIdentifier)")
                } catch {
                    persistConfigOnly(rollbackSnapshot)
                    logger.error("Retarget rollback also failed for \(rollbackSnapshot.restoreIdentifier); persisted config only")
                }
            }
            throw error
        }
        let clampedBalance = max(-1.0, min(1.0, balance))
        let route = ActiveRoute(appIdentifier: lowerID, bundleID: bundleID,
                                displayName: displayName, targetDevice: device,
                                secondaryDevice: secondaryDevice,
                                secondaryIntentUID: persistSecondaryUID,
                                secondaryIntentName: persistSecondaryName,
                                volume: clampedVolume, allowBoost: allowBoost,
                                isMuted: muted,
                                balance: clampedBalance, eqEnabled: eqEnabled,
                                eqLow: eqLow, eqMid: eqMid, eqHigh: eqHigh,
                                tapPIDs: tapPIDs, isWebApp: isWebApp,
                                followsSystemDefault: followsSystemDefault, engine: engine)
        route.engine.setGain(effectiveGain(for: route))
        route.engine.setBalance(clampedBalance)
        route.engine.setEQ(enabled: eqEnabled, low: eqLow, mid: eqMid, high: eqHigh)
        activeRoutes[lowerID] = route

        // Rebuild this route if its engine reports a health event (Bluetooth format
        // renegotiation / output-device death) that `reconcileRoutes` can't see because no
        // device appeared or vanished. The engine debounces and dispatches to main; the
        // handler guards on engine identity so a stale callback from a torn-down engine (a
        // rebuild recreates the aggregate, tripping device notifications) is ignored.
        route.engine.onNeedsRestart = { [weak self, weak engine] in
            guard let self, let engine else { return }
            self.handleEngineHealthRestart(key: lowerID, engine: engine)
        }

        config.addOrUpdate(route: RouteConfig(appBundleID: bundleID, appName: displayName,
                                              lookupKey: lowerID,
                                              deviceUID: route.persistDeviceUID, deviceName: device.name,
                                              secondaryDeviceUID: persistSecondaryUID,
                                              secondaryDeviceName: persistSecondaryName,
                                              volume: clampedVolume,
                                              allowBoost: allowBoost, muted: muted,
                                              balance: clampedBalance, eqEnabled: eqEnabled,
                                              eqLow: eqLow, eqMid: eqMid, eqHigh: eqHigh))
        persistRoutes()
        logger.info("Route started: \(displayName) -> \(route.deviceLabel) @ \(clampedVolume) boost=\(allowBoost) muted=\(muted)")
        return lowerID
    }

    /// The engine gain a route should currently run at — the single source of truth
    /// so mute, the per-app volume slider, the "Allow 200%" boost ceiling, and the
    /// per-device software volume (the hotkey fallback) can't disagree about the
    /// gain: a muted route is silent (0); otherwise it's the app volume times any
    /// per-device software multiplier. The engine still hard-clamps to [0, 4].
    ///
    /// Multi-output note: the engine applies ONE gain to both output devices, so the per-device
    /// software multiplier here follows only the PRIMARY device's UID. A secondary device's
    /// software-volume hotkey therefore doesn't attenuate this route (its own hardware volume
    /// still works). This keeps the single-gain engine simple; see the PR notes.
    private func effectiveGain(for route: ActiveRoute) -> Float {
        guard !route.isMuted, !assistantMutedKeys.contains(route.appIdentifier) else { return 0 }
        let base = route.volume * (deviceSoftwareVolumes[route.targetDevice.uid] ?? 1.0)
        return route.isDucked ? base * duckLevel : base
    }

    /// Sets a route's per-app gain. Pass `persist: false` for live slider dragging
    /// (updates audio immediately without writing the config); persist on release.
    func setVolume(for appIdentifier: String, to newVolume: Float, persist: Bool = true) {
        let key = appIdentifier.lowercased()
        guard var route = activeRoutes[key] else { return }

        let clamped = max(0.0, min(route.volumeCeiling, newVolume))
        route.volume = clamped
        route.engine.setGain(effectiveGain(for: route))
        activeRoutes[key] = route

        guard persist else { return }
        if let idx = configIndex(forKey: key, bundleID: route.bundleID) {
            config.routes[idx].volume = clamped
        } else {
            config.addOrUpdate(route: routeConfig(from: route))
        }
        persistRoutes()
    }

    /// Toggles a route's permission to exceed 100% (up to 200%). Disabling boost
    /// while the app is currently above 100% clamps it back down to 100% so the new
    /// ceiling is actually enforced. Persists both the flag and any clamped volume.
    func setBoostAllowed(for appIdentifier: String, _ allowed: Bool) {
        let key = appIdentifier.lowercased()
        guard var route = activeRoutes[key] else { return }

        route.allowBoost = allowed
        if !allowed, route.volume > 1.0 {
            route.volume = 1.0
            route.engine.setGain(effectiveGain(for: route))
        }
        activeRoutes[key] = route

        if let idx = configIndex(forKey: key, bundleID: route.bundleID) {
            config.routes[idx].allowBoost = allowed
            config.routes[idx].volume = route.volume
        } else {
            config.addOrUpdate(route: routeConfig(from: route))
        }
        persistRoutes()
        logger.info("Route boost \(allowed ? "enabled" : "disabled"): \(route.displayName)")
    }

    /// Mutes or unmutes a route. A muted route's engine gain is forced to 0 while its
    /// volume slider value is preserved, so unmuting restores the exact level — mute
    /// is a distinct concept from a 0% volume.
    ///
    /// `persist: false` (used by the transient "pause all routes" / auto-pause-on-call
    /// focus flow in `AppStore`) updates only the live engine without writing
    /// `routes.json`, so a focus mute never survives a restart; a deliberate per-app
    /// mute from the UI persists. Locates the on-disk row the same way `setVolume`
    /// does (`configIndex`), never by `appBundleID == nil`.
    func setMuted(for appIdentifier: String, to muted: Bool, persist: Bool = true) {
        let key = appIdentifier.lowercased()
        guard var route = activeRoutes[key] else { return }

        route.isMuted = muted
        route.engine.setGain(effectiveGain(for: route))
        activeRoutes[key] = route

        guard persist else { return }
        if let idx = configIndex(forKey: key, bundleID: route.bundleID) {
            config.routes[idx].muted = muted
        } else {
            config.addOrUpdate(route: routeConfig(from: route))
        }
        persistRoutes()
        logger.info("Route \(muted ? "muted" : "unmuted"): \(route.displayName)")
    }

    /// Sets a route's stereo balance (−1 full left … 0 center … +1 full right). Pass
    /// `persist: false` for live slider dragging (updates audio immediately without writing
    /// the config); persist on release. Locates the on-disk row like `setVolume`
    /// (`configIndex`), never by `appBundleID == nil`.
    func setBalance(for appIdentifier: String, to newBalance: Float, persist: Bool = true) {
        let key = appIdentifier.lowercased()
        guard var route = activeRoutes[key] else { return }

        let clamped = max(-1.0, min(1.0, newBalance))
        route.balance = clamped
        route.engine.setBalance(clamped)
        activeRoutes[key] = route

        guard persist else { return }
        if let idx = configIndex(forKey: key, bundleID: route.bundleID) {
            config.routes[idx].balance = clamped
        } else {
            config.addOrUpdate(route: routeConfig(from: route))
        }
        persistRoutes()
    }

    /// Sets a route's 3-band EQ: `enabled` engages/bypasses it, and `low`/`mid`/`high` are the
    /// band gains in dB (−12…+12). Pass `persist: false` for live slider dragging; persist on
    /// release. Locates the on-disk row like `setVolume` (`configIndex`), never by
    /// `appBundleID == nil`.
    func setEQ(for appIdentifier: String, enabled: Bool, low: Float, mid: Float, high: Float,
               persist: Bool = true) {
        let key = appIdentifier.lowercased()
        guard var route = activeRoutes[key] else { return }

        let lo = max(-12.0, min(12.0, low))
        let md = max(-12.0, min(12.0, mid))
        let hi = max(-12.0, min(12.0, high))
        route.eqEnabled = enabled
        route.eqLow = lo; route.eqMid = md; route.eqHigh = hi
        route.engine.setEQ(enabled: enabled, low: lo, mid: md, high: hi)
        activeRoutes[key] = route

        guard persist else { return }
        if let idx = configIndex(forKey: key, bundleID: route.bundleID) {
            config.routes[idx].eqEnabled = enabled
            config.routes[idx].eqLow = lo
            config.routes[idx].eqMid = md
            config.routes[idx].eqHigh = hi
        } else {
            config.addOrUpdate(route: routeConfig(from: route))
        }
        persistRoutes()
    }

    /// Builds the persisted `RouteConfig` mirror of a live route — the full shape, so a
    /// fallback write (when `configIndex` misses) can't drop balance/EQ/boost/mute.
    private func routeConfig(from route: ActiveRoute) -> RouteConfig {
        // Write the persisted secondary INTENT (equal to the resolved uid when connected, and
        // still present when the device is unplugged and the live route runs single-output) so a
        // fallback write can't silently drop the multi-output intent. Fall back to the on-disk
        // row only for a legacy live route with no intent field populated.
        let existing = config.routes.first { $0.restoreIdentifier.lowercased() == route.appIdentifier }
        let secUID = route.secondaryIntentUID ?? existing?.secondaryDeviceUID
        let secName = route.secondaryIntentName ?? existing?.secondaryDeviceName
        return RouteConfig(appBundleID: route.bundleID, appName: route.displayName,
                    lookupKey: route.appIdentifier,
                    deviceUID: route.persistDeviceUID, deviceName: route.targetDevice.name,
                    secondaryDeviceUID: secUID, secondaryDeviceName: secName,
                    volume: route.volume, allowBoost: route.allowBoost, muted: route.isMuted,
                    balance: route.balance, eqEnabled: route.eqEnabled,
                    eqLow: route.eqLow, eqMid: route.eqMid, eqHigh: route.eqHigh)
    }

    /// Ducks or un-ducks a route — lowers its engine gain to `duckLevel` of normal while
    /// `isDucked` is set, without touching the slider value or `isMuted`. Always transient
    /// (never persisted): the focus flow's duck mode uses it so un-ducking restores the
    /// exact level. Orthogonal to mute (a muted route stays silent regardless).
    func setDucked(for appIdentifier: String, to ducked: Bool) {
        let key = appIdentifier.lowercased()
        guard var route = activeRoutes[key] else { return }
        route.isDucked = ducked
        route.engine.setGain(effectiveGain(for: route))
        activeRoutes[key] = route
    }

    // MARK: - Recording

    /// Whether a live recording exists for a route key.
    func isRecording(_ appIdentifier: String) -> Bool {
        activeRecordings[appIdentifier.lowercased()] != nil
    }

    /// How many routes are recording right now. Derived from the observable
    /// `activeRecordings`, so a menu-bar indicator that reads it re-renders as recordings
    /// start/stop without any extra state.
    var recordingCount: Int { activeRecordings.count }

    /// The earliest start time across all live recordings, or nil if none. The menu-bar
    /// "Recording M:SS" indicator ticks off this so it doesn't need to know the
    /// route-key scheme, and the elapsed reads from the longest-running take.
    var earliestRecordingStart: Date? {
        activeRecordings.values.map(\.startedAt).min()
    }

    /// Starts recording a route's clean post-tap audio (post-EQ, pre-gain/pan/mute) to a
    /// `.caf` under `~/Music/Audio Router Recordings`. Arms the engine's ring, opens the
    /// writer, and publishes an observable `RecordingInfo`. Returns the file URL, or throws if
    /// there's no live route, it's a metering engine, it's already recording, or the file
    /// can't be created. UI-mode only (never wired to the CLI-in-process path).
    @discardableResult
    func startRecording(for appIdentifier: String) throws -> URL {
        let key = appIdentifier.lowercased()
        guard let route = activeRoutes[key] else {
            throw NSError(domain: "AudioRouter", code: 10,
                          userInfo: [NSLocalizedDescriptionKey: "No active route to record for '\(appIdentifier)'"])
        }
        guard recorders[key] == nil else { return recorders[key]!.fileURL }
        // A route parked by idle suspension has a live engine but a stopped IOProc, so its
        // render thread wouldn't fire and the recording would capture silence. Wake it and
        // stamp its last-audio time so `evaluateIdleSuspension` keeps it running (it also
        // refuses to park a route that's recording).
        if !route.engine.isIORunning {
            route.engine.resumeIO()
            lastAudioSeen[key] = Date()
        }
        guard let (ring, sampleRate) = route.engine.startRecordingBuffer() else {
            throw NSError(domain: "AudioRouter", code: 11,
                          userInfo: [NSLocalizedDescriptionKey: "This route can't be recorded right now."])
        }
        do {
            let url = try Self.makeRecordingURL(for: route.displayName)
            let recorder = try RouteRecorder(ring: ring, sampleRate: sampleRate, fileURL: url)
            // The failure callback is @Sendable (it crosses from the writer queue), but it
            // is DELIVERED on the main queue, where the router already lives — the same
            // main-confinement contract as the timer closures. A weak @unchecked Sendable
            // box carries the reference across the boundary without claiming AudioRouter
            // itself is Sendable.
            let box = WeakRouterRef(self)
            recorder.onWriteFailure = { box.value?.handleRecordingFailure(key: key) }
            recorders[key] = recorder
            activeRecordings[key] = RecordingInfo(startedAt: recorder.startedAt, fileURL: url, droppedFrames: 0)
            logger.info("Recording started: \(route.displayName) → \(url.path)")
            return url
        } catch {
            // The writer failed to open — disarm the engine so we don't leave the RT thread
            // filling a ring nobody drains.
            route.engine.stopRecordingBuffer()
            throw error
        }
    }

    /// Stops a route's recording, finalizing the file, and returns its URL (nil if the route
    /// wasn't recording). Disarms the engine ring after the writer's final drain.
    @discardableResult
    func stopRecording(for appIdentifier: String) -> URL? {
        finalizeRecording(key: appIdentifier.lowercased())
    }

    /// Stops + finalizes any recording for a route key, returning the saved file URL. Called
    /// both by the explicit stop action and by every route-teardown path (remove, suspend,
    /// rebuild, stop-all): a recording is a live session tied to the current engine, so a
    /// rebuild deliberately ends and saves it rather than trying to splice across aggregates.
    /// A cheap no-op when the key isn't recording (the common case, and always so in CLI mode).
    @discardableResult
    private func finalizeRecording(key: String) -> URL? {
        guard let recorder = recorders.removeValue(forKey: key) else { return nil }
        // Disarm the engine first (if the route still exists) so the render thread stops
        // writing before the recorder's final drain closes the file.
        activeRoutes[key]?.engine.stopRecordingBuffer()
        recorder.stop()
        activeRecordings.removeValue(forKey: key)
        logger.info("Recording stopped: \(key) → \(recorder.fileURL.path)")
        return recorder.fileURL
    }

    /// Handles a recording that self-aborted on a disk-write failure (dispatched to main from
    /// the writer). Finalizes it (disarms the engine, closes the already-failed writer, drops
    /// the observable entry) and notifies the UI layer so it can surface an error. A no-op if
    /// the recorder was already torn down by a racing stop/rebuild.
    private func handleRecordingFailure(key: String) {
        guard recorders[key] != nil else { return }
        let name = activeRoutes[key]?.displayName ?? key
        finalizeRecording(key: key)
        logger.error("Recording aborted (disk write failed): \(name)")
        onRecordingFailed?(name)
    }

    /// Builds `~/Music/Audio Router Recordings/<App> — YYYY-MM-DD HH.mm.ss.caf`, creating the
    /// directory. The app is un-sandboxed, so a plain write to ~/Music is allowed.
    private static func makeRecordingURL(for appName: String) throws -> URL {
        let base = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Music", isDirectory: true)
            .appendingPathComponent("Audio Router Recordings", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd HH.mm.ss"
        // Strip path-hostile characters from the app name so the filename is always valid.
        let safeName = appName.components(separatedBy: CharacterSet(charactersIn: "/:\\")).joined(separator: "-")
        let stem = "\(safeName) — \(fmt.string(from: Date()))"
        // The timestamp is only 1-second resolution, so two recordings of the same app started
        // within a second would collide. Probe and disambiguate with " (2)", " (3)"… rather
        // than silently overwriting the earlier take (`eraseFile` still applies to the unique name).
        var candidate = base.appendingPathComponent("\(stem).caf")
        var suffix = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = base.appendingPathComponent("\(stem) (\(suffix)).caf")
            suffix += 1
        }
        return candidate
    }

    /// Refreshes the observable dropped-frame counts from the live writers. Called on the
    /// process-poll tick so the UI's "N dropped" reflects a writer that fell behind.
    private func refreshRecordingStats() {
        for (key, recorder) in recorders {
            let dropped = recorder.droppedFrames
            if activeRecordings[key]?.droppedFrames != dropped {
                activeRecordings[key]?.droppedFrames = dropped
            }
        }
    }

    func removeRoute(for appIdentifier: String) {
        let key = appIdentifier.lowercased()
        // Finalize any recording while the route (and its engine) is still in `activeRoutes`,
        // so the engine's record flag is cleared before its final drain.
        finalizeRecording(key: key)
        guard let route = activeRoutes.removeValue(forKey: key) else { return }
        route.engine.stop()
        config.removeRoute(forAppIdentifier: key)
        persistRoutes()
        logger.info("Route removed: \(route.displayName)")
    }

    func stopAll() {
        statusTimer?.invalidate(); statusTimer = nil
        processRefreshTimer?.invalidate(); processRefreshTimer = nil
        for key in Array(recorders.keys) { finalizeRecording(key: key) }
        for route in activeRoutes.values { route.engine.stop() }
        activeRoutes.removeAll()
    }

    /// Reconciles live routes against the currently-present output devices. Meant
    /// to be driven by a `DeviceListMonitor` (with the periodic refresh as a
    /// fallback) so routes survive output-device hot-plugging:
    ///
    ///  - A live route whose target device has disappeared is torn down (engine
    ///    stopped, dead aggregate destroyed) but its persisted config is kept, so
    ///    it restores automatically when the device returns.
    ///  - A persisted route whose target device has just *reappeared* and isn't
    ///    currently live is rebuilt.
    ///
    /// Rebuilds are gated on the appeared-device *transition* (not mere
    /// availability) so a route that can't currently be built isn't retried on
    /// every callback. Our own private routing aggregates are hidden from
    /// `DeviceManager.listOutputDevices()`, so building one never registers as an
    /// "appeared" device — there is no rebuild feedback loop. Idempotent; call on
    /// the main thread only (it mutates `activeRoutes`).
    ///
    /// Pass `using:` a device list already fetched this tick (the periodic fallback
    /// shares the one `refreshDevices` just made) to avoid a second full enumeration;
    /// it defaults to `nil` and self-fetches, so the `DeviceListMonitor` and CLI paths
    /// are unchanged.
    @MainActor
    func reconcileRoutes(using devices: [AudioDeviceInfo]? = nil) {
        // Reconciling is not a user mutation; its rebuilds must not clear the profile label.
        let _profileGuard = beginProfilePreserved(); defer { endProfilePreserved(_profileGuard) }
        let current = Set((devices ?? DeviceManager.listOutputDevices()).map(\.uid))
        let previous = lastAvailableUIDs
        lastAvailableUIDs = current

        // Suspend live routes whose output device is gone (keep the config entry). A recording
        // in progress is finalized here — the engine is about to be torn down, so its file is
        // closed and saved rather than left dangling.
        for (key, route) in activeRoutes where !current.contains(route.targetDevice.uid) {
            finalizeRecording(key: key)
            route.engine.stop()
            activeRoutes.removeValue(forKey: key)
            logger.info("Route suspended (device disconnected): \(route.displayName) [\(route.targetDevice.name)]")
        }

        // Rebuild persisted routes whose device just reappeared. The first call
        // only establishes the baseline; there is nothing to rebuild yet.
        if let previous, Permissions.hasScreenAndSystemAudioRecording {
            let appeared = current.subtracting(previous)
            for routeCfg in config.routes where appeared.contains(routeCfg.deviceUID) {
                if callBypassedKeys.contains(routeCfg.restoreIdentifier.lowercased()) { continue }
                // Use the same identifier the route was created under so the rebuilt
                // route's `activeRoutes` key matches (and this guard isn't fooled into
                // double-building a route that's already live under that key).
                let identifier = routeCfg.restoreIdentifier
                guard activeRoutes[identifier.lowercased()] == nil else { continue }
                do {
                    try addRoute(appIdentifier: identifier,
                                 deviceUIDOrName: routeCfg.deviceUID,
                                 secondaryDeviceUIDOrName: routeCfg.secondaryDeviceUID,
                                 volume: routeCfg.volume,
                                 allowBoost: routeCfg.allowBoost,
                                 muted: routeCfg.muted,
                                 balance: routeCfg.balance, eqEnabled: routeCfg.eqEnabled,
                                 eqLow: routeCfg.eqLow, eqMid: routeCfg.eqMid, eqHigh: routeCfg.eqHigh)
                    logger.info("Route restored (device reconnected): \(identifier) -> \(routeCfg.deviceUID)")
                } catch {
                    logger.error("reconcileRoutes: rebuild failed for \(identifier): \(error)")
                }
            }
        }

        // Converge follow-default routes. The default-change listener is the fast path,
        // but it has no retry: a change that lands before the new device enumerates, or a
        // rebuild that fails against a not-yet-ready device, would otherwise leave the
        // route on the old device (or dead) until the *next* default change. Every
        // reconcile pass re-checks: live-but-off-default → retarget; not-live → rebuild.
        // Rate-limited through the shared rebuild limiter because a failing addRoute
        // creates-then-destroys an aggregate, which itself trips the device listener.
        if Permissions.hasScreenAndSystemAudioRecording,
           let defaultUID = DeviceManager.defaultOutputDeviceUID(), current.contains(defaultUID) {
            let now = Date()
            for cfg in config.routes where RouteConfig.isSystemDefault(cfg.deviceUID) {
                if callBypassedKeys.contains(cfg.restoreIdentifier.lowercased()) { continue }
                let key = cfg.restoreIdentifier.lowercased()
                let live = activeRoutes[key]
                if let live, live.targetDevice.uid == defaultUID { continue }
                let last = lastRelaunchRebuild[key] ?? .distantPast
                guard now.timeIntervalSince(last) >= Self.relaunchRebuildInterval else { continue }
                lastRelaunchRebuild[key] = now
                if let live {
                    rebuildRouteFromConfig(key: key, route: live, reason: "default output converge")
                } else {
                    do {
                        try addRoute(appIdentifier: cfg.restoreIdentifier,
                                     deviceUIDOrName: cfg.deviceUID,
                                     secondaryDeviceUIDOrName: cfg.secondaryDeviceUID,
                                     volume: cfg.volume,
                                     allowBoost: cfg.allowBoost,
                                     muted: cfg.muted,
                                     balance: cfg.balance, eqEnabled: cfg.eqEnabled,
                                     eqLow: cfg.eqLow, eqMid: cfg.eqMid, eqHigh: cfg.eqHigh)
                        logger.info("Follow-default route rebuilt (reconcile converge): \(cfg.restoreIdentifier)")
                    } catch {
                        logger.error("reconcileRoutes: follow-default rebuild failed for \(cfg.restoreIdentifier): \(error)")
                    }
                }
            }
        }

        // Converge multi-output routes to match their persisted secondary INTENT. STATE-based,
        // NOT transition-gated: a transition (appeared/vanished) edge skipped by the shared rate
        // limiter would be lost forever, permanently stranding the route in the wrong shape.
        // Instead, every pass compares the live shape against what's currently attachable and
        // rebuilds when they disagree — idempotent, so a persistent mismatch simply retries next
        // pass (nothing is lost). The primary governs whether the route lives at all
        // (suspend/rebuild above); the secondary only adds or removes a fan-out, so we rebuild the
        // LIVE route in place:
        //   - live single-output but the secondary device is present  → rebuild to dual
        //   - live dual-output but the secondary device is now absent  → rebuild to single
        // A secondary that currently RESOLVES TO THE PRIMARY (follow-default landed on it) is
        // treated as not-attachable, so we don't rebuild-loop against the single-output build the
        // collision handling in `addRoute` produces; it re-attaches once the default moves off.
        // Rate-limited through the shared rebuild limiter. Collect first, then rebuild
        // (rebuildRouteFromConfig mutates `activeRoutes`).
        if Permissions.hasScreenAndSystemAudioRecording {
            let now = Date()
            var toRebuild: [(key: String, route: ActiveRoute, reconnected: Bool)] = []
            for (key, route) in activeRoutes {
                guard let cfg = config.routes.first(where: { $0.restoreIdentifier.lowercased() == key }),
                      let secUID = cfg.secondaryDeviceUID, !secUID.isEmpty,
                      !RouteConfig.isSystemDefault(secUID) else { continue }
                let secondaryAttachable = current.contains(secUID) && secUID != route.targetDevice.uid
                let liveHasSecondary = route.secondaryDevice != nil
                guard secondaryAttachable != liveHasSecondary else { continue }
                let last = lastRelaunchRebuild[key] ?? .distantPast
                guard now.timeIntervalSince(last) >= Self.relaunchRebuildInterval else { continue }
                lastRelaunchRebuild[key] = now
                toRebuild.append((key, route, secondaryAttachable))
            }
            for (key, route, reconnected) in toRebuild {
                rebuildRouteFromConfig(key: key, route: route,
                                       reason: "secondary output \(reconnected ? "reconnected" : "disconnected")")
            }
        }

        // Resurrect DEAD routes: a config row whose primary device is present (the sentinel
        // resolves to the current default) but that has no live engine. STATE-based like the
        // secondary converge — the appearance-transition rebuild above can't help a route
        // whose device was present all along (a failed health-restart rebuild, a profile-apply
        // build failure, a rebuildRouteFromConfig that lost both attempts). An app-not-running
        // failure throws before any aggregate is created (cheap), but the shared 10 s rate
        // limiter still gates every retry so a persistently un-buildable route can't churn.
        // Keys the converge passes just rebuilt this tick are live (skipped) and already
        // stamped in the shared limiter, so this can't fight them.
        if Permissions.hasScreenAndSystemAudioRecording {
            let defaultUID = DeviceManager.defaultOutputDeviceUID()
            let now = Date()
            for cfg in config.routes {
                if callBypassedKeys.contains(cfg.restoreIdentifier.lowercased()) { continue }
                let key = cfg.restoreIdentifier.lowercased()
                guard activeRoutes[key] == nil else { continue }
                let primaryUID: String? = RouteConfig.isSystemDefault(cfg.deviceUID) ? defaultUID : cfg.deviceUID
                guard let primaryUID, current.contains(primaryUID) else { continue }
                let last = lastRelaunchRebuild[key] ?? .distantPast
                guard now.timeIntervalSince(last) >= Self.relaunchRebuildInterval else { continue }
                lastRelaunchRebuild[key] = now
                do {
                    try addRoute(appIdentifier: cfg.restoreIdentifier,
                                 deviceUIDOrName: cfg.deviceUID,
                                 secondaryDeviceUIDOrName: cfg.secondaryDeviceUID,
                                 secondaryDeviceName: cfg.secondaryDeviceName,
                                 volume: cfg.volume,
                                 allowBoost: cfg.allowBoost,
                                 muted: cfg.muted,
                                 balance: cfg.balance, eqEnabled: cfg.eqEnabled,
                                 eqLow: cfg.eqLow, eqMid: cfg.eqMid, eqHigh: cfg.eqHigh)
                    logger.info("Route resurrected (reconcile, device present): \(cfg.restoreIdentifier)")
                } catch {
                    logger.error("reconcileRoutes: resurrection failed for \(cfg.restoreIdentifier): \(error)")
                }
            }
        }

        refreshSuspendedRoutes(available: current)
    }

    /// Re-resolves every "follow system default" route onto the new default output device
    /// when it changes (the user picked a different output, or macOS switched after a
    /// disconnect). Driven by `DefaultOutputMonitor`; a default change is a discrete user
    /// action, so it acts immediately (no rate-limit). Fixed-UID routes are untouched.
    /// Main-thread only (mutates `activeRoutes`).
    ///
    /// Rebuilds from the persisted (sentinel) config so `addRoute` re-resolves the new
    /// default naturally, and covers a follow route that a concurrent reconcile suspended
    /// mid-switch (gone from `activeRoutes`) by building it fresh. Guards defensively
    /// against the new default being one of our own private aggregates — they are hidden
    /// from `listOutputDevices()` and can't be the system default, but a rebuild onto one
    /// would be a routing loop, so bail if the default isn't a visible output device.
    @MainActor
    func handleDefaultOutputChanged() {
        // Converging follow-default routes is internal, not a user mutation.
        let _profileGuard = beginProfilePreserved(); defer { endProfilePreserved(_profileGuard) }
        guard Permissions.hasScreenAndSystemAudioRecording else { return }
        guard let newDefaultUID = DeviceManager.defaultOutputDeviceUID() else { return }
        let visible = Set(DeviceManager.listOutputDevices().map(\.uid))
        guard visible.contains(newDefaultUID) else {
            logger.error("Default output changed to a non-visible device (\(newDefaultUID)); skipping follow-default rebuild")
            return
        }

        for cfg in config.routes where RouteConfig.isSystemDefault(cfg.deviceUID) {
            if callBypassedKeys.contains(cfg.restoreIdentifier.lowercased()) { continue }
            let key = cfg.restoreIdentifier.lowercased()
            if let route = activeRoutes[key] {
                // Already on the new default (e.g. the change resolved back to this
                // device): nothing to rebuild.
                guard route.targetDevice.uid != newDefaultUID else { continue }
                rebuildRouteFromConfig(key: key, route: route, reason: "system default output changed")
            } else {
                // Not live (suspended when the previous default vanished) — build fresh
                // against the new default.
                do {
                    try addRoute(appIdentifier: cfg.restoreIdentifier,
                                 deviceUIDOrName: cfg.deviceUID,
                                 secondaryDeviceUIDOrName: cfg.secondaryDeviceUID,
                                 volume: cfg.volume,
                                 allowBoost: cfg.allowBoost,
                                 muted: cfg.muted,
                                 balance: cfg.balance, eqEnabled: cfg.eqEnabled,
                                 eqLow: cfg.eqLow, eqMid: cfg.eqMid, eqHigh: cfg.eqHigh)
                    logger.info("Follow-default route rebuilt on new default: \(cfg.restoreIdentifier)")
                } catch {
                    logger.error("handleDefaultOutputChanged: rebuild failed for \(cfg.restoreIdentifier): \(error)")
                }
            }
        }
    }

    /// Rebuilds every live route's engine from its persisted config. After system wake a
    /// private aggregate can come back wedged while the output-device UID set is unchanged,
    /// so the transition-gated `reconcileRoutes` sees nothing to rebuild — recreating the
    /// aggregate is the only reliable recovery. Skips a route whose device has meanwhile
    /// vanished (`reconcileRoutes` suspends those). Main-thread only (mutates `activeRoutes`).
    /// Keys of the currently-live routes — lets the wake handler snapshot what existed
    /// before its reconcile pass so `restartAllRoutes(only:)` skips routes that pass just
    /// restored (already-fresh engines don't need a second teardown).
    var liveRouteKeys: Set<String> { Set(activeRoutes.keys) }

    @MainActor
    func restartAllRoutes(only keys: Set<String>? = nil) {
        // Post-wake engine recovery is internal, not a user mutation.
        let _profileGuard = beginProfilePreserved(); defer { endProfilePreserved(_profileGuard) }
        guard !activeRoutes.isEmpty else { return }
        let available = Set(DeviceManager.listOutputDevices().map(\.uid))
        for key in Array(activeRoutes.keys) {
            if let keys, !keys.contains(key) { continue }
            guard let route = activeRoutes[key], available.contains(route.targetDevice.uid) else { continue }
            rebuildRouteFromConfig(key: key, route: route, reason: "system wake")
        }
    }

    /// Rebuilds a route whose engine reported a health event (`RouteEngine.onNeedsRestart`) —
    /// a Bluetooth format renegotiation or the output device dropping to not-alive, neither of
    /// which changes the device list, so `reconcileRoutes` stays quiet. Runs on the main run
    /// loop (the engine debounces and dispatches there). Shares the relaunch rebuild
    /// rate-limiter so a flapping device can't rebuild-loop, and ignores a callback from an
    /// engine that has already been replaced — creating the fresh aggregate itself trips
    /// device notifications, and the new engine registers its own fresh listeners.
    ///
    /// Not `@MainActor` — it runs on the main run loop (the engine dispatches its debounced
    /// callback there) but stays nonisolated to match `rebuildRouteFromConfig` / `addRoute`,
    /// which the CLI also drives off the main actor.
    ///
    /// Returns `true` only when it actually INITIATED the rebuild (regardless of whether that
    /// rebuild then succeeded); `false` on the stale-engine guard or the rate limiter. The
    /// dead-capture path keys its one-shot `deadCaptureRebuildAttempted` on this, so a
    /// silently-suppressed call can't consume the episode's single recovery attempt. `reason`
    /// flows into `rebuildRouteFromConfig`'s log line so a dead-capture rebuild is
    /// distinguishable from a generic device health event.
    @discardableResult
    private func handleEngineHealthRestart(key: String, engine: RouteEngine,
                                           reason: String = "device health event") -> Bool {
        guard let route = activeRoutes[key], route.engine === engine else { return false } // stale engine
        let now = Date()
        let last = lastRelaunchRebuild[key] ?? .distantPast
        guard now.timeIntervalSince(last) >= Self.relaunchRebuildInterval else { return false }
        lastRelaunchRebuild[key] = now
        rebuildRouteFromConfig(key: key, route: route, reason: reason)
        return true
    }

    /// Tears down a route's engine and rebuilds it from its persisted config, preserving
    /// volume / boost / mute / device — the same effect `reconcileRoutes` produces when a
    /// device reappears. Shared by the relaunch check and the post-wake health pass.
    /// Main-thread only (mutates `activeRoutes`).
    @discardableResult
    private func rebuildRouteFromConfig(key: String, route: ActiveRoute, reason: String) -> Bool {
        // A rebuild preserves the route, so it must not clear the active-profile label.
        let _profileGuard = beginProfilePreserved(); defer { endProfilePreserved(_profileGuard) }
        let cfg = config.routes.first { $0.restoreIdentifier.lowercased() == key }
        let identifier = cfg?.restoreIdentifier ?? route.appIdentifier
        // Transient focus state (never persisted) would otherwise silently reset — a route
        // rebuilt mid-"Pause Others" must come back ducked/muted, or the focus session turns
        // audibly ineffective while AppStore's bookkeeping still thinks it owns the route.
        let wasDucked = route.isDucked
        let persistedMuted = cfg?.muted ?? false
        let hadTransientMute = route.isMuted && !persistedMuted
        let secondaryIntent = cfg?.secondaryDeviceUID ?? route.secondaryIntentUID
        // A rebuild replaces the engine (and its recording ring), so finalize any recording
        // now — honest and simple: the file is saved and the user re-arms on the fresh route.
        // Surface the saved take through the UI's "Saved to…" banner (via onRecordingSaved)
        // so an internal rebuild doesn't silently pocket a recording the user started.
        let recordingAppName = route.displayName
        if let savedURL = finalizeRecording(key: key) {
            onRecordingSaved?(recordingAppName, savedURL)
        }
        route.engine.stop()
        activeRoutes.removeValue(forKey: key)

        func attempt(secondary: String?) throws {
            try addRoute(appIdentifier: identifier,
                         deviceUIDOrName: cfg?.deviceUID ?? route.persistDeviceUID,
                         secondaryDeviceUIDOrName: secondary,
                         secondaryDeviceName: cfg?.secondaryDeviceName ?? route.secondaryIntentName,
                         volume: cfg?.volume ?? route.volume,
                         allowBoost: cfg?.allowBoost ?? route.allowBoost,
                         muted: persistedMuted,
                         balance: cfg?.balance ?? route.balance,
                         eqEnabled: cfg?.eqEnabled ?? route.eqEnabled,
                         eqLow: cfg?.eqLow ?? route.eqLow,
                         eqMid: cfg?.eqMid ?? route.eqMid,
                         eqHigh: cfg?.eqHigh ?? route.eqHigh)
        }

        do {
            try attempt(secondary: secondaryIntent)
        } catch {
            // The live route is already torn down; failing here would leave the user with
            // nothing. If the failed attempt carried a secondary, retry ONCE single-output —
            // the shape that was working before a dual-attach problem (e.g. a flaky secondary
            // device) broke the rebuild. The state-based secondary converge re-attaches the
            // intent on a later reconcile pass once it's actually attachable.
            guard secondaryIntent != nil else {
                logger.error("rebuildRouteFromConfig failed for \(identifier) (\(reason)): \(error)")
                if let cfg { persistConfigOnly(cfg) } // keep the row visible/suspended
                return false
            }
            do {
                try attempt(secondary: nil)
                // The single-output addRoute just persisted the row WITHOUT the secondary —
                // restore the intent so the converge pass (and the UI) still knows about it.
                if let idx = config.routes.firstIndex(where: { $0.restoreIdentifier.lowercased() == key }) {
                    config.routes[idx].secondaryDeviceUID = secondaryIntent
                    config.routes[idx].secondaryDeviceName = cfg?.secondaryDeviceName ?? route.secondaryIntentName
                    persistRoutes()
                }
                logger.notice("Route rebuilt single-output after dual-output failure (\(reason)): \(route.displayName) — \(error)")
            } catch let fallbackError {
                logger.error("rebuildRouteFromConfig failed for \(identifier) (\(reason)): \(error); single-output retry also failed: \(fallbackError)")
                if let cfg { persistConfigOnly(cfg) } // keep the row visible/suspended
                return false
            }
        }
        // Reapply transient focus state through whichever attempt succeeded.
        if wasDucked { setDucked(for: identifier, to: true) }
        if hadTransientMute { setMuted(for: identifier, to: true, persist: false) }
        logger.info("Route rebuilt (\(reason)): \(route.displayName)")
        return true
    }

    /// Recomputes `suspendedRoutes` from the persisted config: every route whose
    /// target device is absent and that has no live engine. Called at the end of
    /// `reconcileRoutes` (so it also covers launch-time configs whose device never
    /// appeared) and after removing a suspended route.
    private func refreshSuspendedRoutes(available: Set<String>) {
        let suspended = config.routes.compactMap { cfg -> SuspendedRoute? in
            // A follow-default route normally can't be "device disconnected" — its target
            // is the system default, which macOS moves off a vanished device, and the
            // change listener plus the reconcile converge pass rebuild it. The sentinel is
            // never a real UID, so it always fails the `available` check; only list it
            // when it is genuinely not live (a rebuild keeps failing), labelled honestly,
            // instead of hiding a dead route from the UI entirely.
            if RouteConfig.isSystemDefault(cfg.deviceUID) {
                // Without the capture permission no route is live — that's not a
                // follow-default problem, so stay consistent with fixed routes (hidden).
                guard Permissions.hasScreenAndSystemAudioRecording,
                      activeRoutes[cfg.restoreIdentifier.lowercased()] == nil else { return nil }
                return SuspendedRoute(id: cfg.restoreIdentifier.lowercased(),
                                      displayName: cfg.appName ?? cfg.appIdentifier,
                                      bundleID: cfg.appBundleID,
                                      deviceName: "System Default (unavailable)")
            }
            guard !available.contains(cfg.deviceUID),
                  activeRoutes[cfg.restoreIdentifier.lowercased()] == nil else { return nil }
            return SuspendedRoute(id: cfg.restoreIdentifier.lowercased(),
                                  displayName: cfg.appName ?? cfg.appIdentifier,
                                  bundleID: cfg.appBundleID,
                                  deviceName: cfg.deviceName ?? cfg.deviceUID)
        }
        if suspended != suspendedRoutes { suspendedRoutes = suspended }
    }

    /// Deletes the persisted config for a suspended route (one whose device is gone,
    /// so there is no live engine to stop). Removing it from the config path only,
    /// like `removeRoute`, but keyed by the suspended row's stable id.
    func removeSuspendedRoute(id: String) {
        config.removeRoute(forAppIdentifier: id)
        persistRoutes()
        suspendedRoutes.removeAll { $0.id == id }
        logger.info("Suspended route removed: \(id)")
    }

    /// Writes a config row back to disk without starting an engine — used when a
    /// live re-add fails (e.g. the device vanished mid-undo) so the route survives
    /// as a suspended row instead of evaporating with the failed attempt.
    func persistConfigOnly(_ cfg: RouteConfig) {
        config.addOrUpdate(route: cfg)
        persistRoutes()
    }

    // MARK: - Per-device software volume (hotkey fallback)

    func deviceSoftwareVolume(forUID uid: String) -> Float { deviceSoftwareVolumes[uid] ?? 1.0 }

    func setDeviceSoftwareVolume(forUID uid: String, _ value: Float) {
        let v = max(0, min(1, value))
        deviceSoftwareVolumes[uid] = v
        for route in activeRoutes.values where route.targetDevice.uid == uid {
            route.engine.setGain(effectiveGain(for: route))
        }
    }

    func activeRoutes(forDeviceUID uid: String) -> [ActiveRoute] {
        activeRoutes.values.filter { $0.targetDevice.uid == uid }
    }

    // MARK: - Status

    func statusString() -> String {
        if activeRoutes.isEmpty { return "No active routes." }
        var lines = ["Active routes (\(activeRoutes.count)):"]
        for (_, r) in activeRoutes.sorted(by: { $0.key < $1.key }) {
            lines.append(String(format: "  • %@ → %@  vol %.2f  level %.3f",
                                r.displayName, r.deviceLabel, r.volume, r.engine.currentLevel))
        }
        return lines.joined(separator: "\n")
    }

    private func startStatusPrinter() {
        statusTimer?.invalidate()
        statusTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            guard let self, !self.activeRoutes.isEmpty else { return }
            print("\n[status] \(Date().formatted(date: .omitted, time: .shortened))\n\(self.statusString())")
        }
    }

    // MARK: - Persistence

    /// Locates the on-disk config row for a live route. Prefers the stable creation
    /// key (`lookupKey`, which equals the route's lowercased `activeRoutes` key),
    /// then a **non-nil** bundle-ID match, then the display name. The bundle-ID clause
    /// must guard against nil — `$0.appBundleID == route.bundleID` is `true` for every
    /// bundle-less row when `route.bundleID` is nil, which would collide two free-text
    /// (CLI) routes and persist one's volume/boost onto the other.
    private func configIndex(forKey key: String, bundleID: String?) -> Int? {
        config.routes.firstIndex {
            $0.lookupKey?.lowercased() == key
            || (bundleID != nil && $0.appBundleID == bundleID)
            || $0.appName?.lowercased() == key
        }
    }

    /// Writes only the routes, preserving any hotkey bindings already on disk. A genuine
    /// user route mutation also invalidates the active-profile label (the live set no
    /// longer matches the named snapshot); internal rebuild/reconcile paths suppress that
    /// via `withProfileLabelPreserved`.
    private func persistRoutes() {
        if !suppressActiveProfileClear && !assistantMutation { manualRevision &+= 1 }
        AppConfig.updatingRoutes(config.routes)
        clearActiveProfileIfUserMutation()
    }

    // MARK: - Profiles (named route-set snapshots)

    /// Saved profile names (sorted), read observably by the menu bar.
    var profileNames: [String] { config.profileNames }

    /// The advisory label of the last-applied profile, or nil once a manual change
    /// invalidated it. Read observably by the menu bar (checkmark).
    var activeProfileName: String? { activeProfileLabel }

    /// Snapshot the current routes as a named profile (case-insensitive overwrite). Updates
    /// the in-memory config (so the `@Observable` UI refreshes) and persists just the
    /// profiles slice. Returns the stored (trimmed) name, or nil if the name was empty.
    @discardableResult
    func saveProfile(named name: String) -> String? {
        // Overlay live route values onto the persisted rows first: a slider mid-drag
        // (persist: false) hasn't hit the config yet, and "save current" should capture
        // what the user is hearing, not the value from before the drag started.
        let snapshot = config.routes.map { cfg -> RouteConfig in
            guard let live = activeRoutes[cfg.restoreIdentifier.lowercased()] else { return cfg }
            var row = cfg
            row.volume = live.volume
            row.muted = live.isMuted
            row.allowBoost = live.allowBoost
            row.balance = live.balance
            row.eqEnabled = live.eqEnabled
            row.eqLow = live.eqLow
            row.eqMid = live.eqMid
            row.eqHigh = live.eqHigh
            return row
        }
        guard let stored = config.saveProfile(named: name, routes: snapshot) else { return nil }
        persistProfiles()
        logger.info("Profile saved: \(stored) (\(snapshot.count) route(s))")
        return stored
    }

    /// Route count of a saved profile — lets callers report what was actually snapshotted
    /// (persisted + suspended rows), not just the live-engine count.
    func profileRouteCount(named name: String) -> Int? {
        config.profile(named: name)?.count
    }

    /// Delete a profile by name (case-insensitive). Mirrors any resulting active-label clear
    /// and persists the profiles slice. Returns whether a profile was removed.
    @discardableResult
    func deleteProfile(named name: String) -> Bool {
        let removed = config.deleteProfile(named: name)
        if activeProfileLabel != config.activeProfile { activeProfileLabel = config.activeProfile }
        if removed { persistProfiles(); logger.info("Profile deleted: \(name)") }
        return removed
    }

    /// Rename a saved profile (case-insensitive match on the old name). This mutates the
    /// profile *list*, not the routes, so the active-profile label is **retained** — if the
    /// renamed profile was active it follows to the new name (handled in `config.renameProfile`).
    /// Refuses a collision with a different existing profile (returns nil). Persists the
    /// profiles slice on success. Returns the stored new name, or nil if the rename was rejected.
    @discardableResult
    func renameProfile(from oldName: String, to newName: String) -> String? {
        guard let stored = config.renameProfile(from: oldName, to: newName) else { return nil }
        if activeProfileLabel != config.activeProfile { activeProfileLabel = config.activeProfile }
        persistProfiles()
        logger.info("Profile renamed: \(oldName) → \(stored)")
        return stored
    }

    /// Applies a named profile: diff the current persisted routes against the profile's
    /// routes by `restoreIdentifier` (lowercased) and converge —
    ///  - only-in-profile → `addRoute` (a route whose device is absent fails the add and is
    ///    written as a config row instead, so it surfaces as a suspended row);
    ///  - only-in-current → remove (live route or suspended config row);
    ///  - in-both → `addRoute` retargets/rebuilds, then every field is set explicitly so the
    ///    profile's volume/boost/mute/balance/EQ win even when the device is unchanged (the
    ///    fast retarget path in `addRoute` otherwise only touches volume).
    /// Sets the advisory `activeProfile` label. The whole body runs with the label-clear
    /// suppressed, so the many internal `persistRoutes` writes don't wipe the label it sets.
    /// Returns the identifiers of profile routes whose engines failed to build (kept as
    /// config rows — absent devices surface as suspended rows, but a present-device build
    /// failure, e.g. a tap error, is otherwise invisible). Empty means a clean apply;
    /// callers surface non-empty results to the user instead of reporting silent success.
    @MainActor
    @discardableResult
    func applyProfile(named name: String) throws -> [String] {
        guard let profileRoutes = config.profile(named: name) else {
            throw NSError(domain: "AudioRouter", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "No profile named '\(name)'"])
        }
        let storedName = config.profileKey(named: name) ?? name

        let _profileGuard = beginProfilePreserved(); defer { endProfilePreserved(_profileGuard) }

        // Index both sides by the stable restore key (lowercased), matching every other
        // restore path. Duplicate keys keep the first (config never holds two live rows
        // under one key anyway).
        let currentByKey = Dictionary(config.routes.map { ($0.restoreIdentifier.lowercased(), $0) },
                                      uniquingKeysWith: { first, _ in first })
        let profileByKey = Dictionary(profileRoutes.map { ($0.restoreIdentifier.lowercased(), $0) },
                                      uniquingKeysWith: { first, _ in first })

        // Routes only in the current set → remove (live engine, else the suspended config row).
        for (key, cur) in currentByKey where profileByKey[key] == nil {
            if activeRoutes[key] != nil {
                removeRoute(for: cur.restoreIdentifier)
            } else {
                removeSuspendedRoute(id: key)
            }
        }

        // Routes in the profile → (re)build and apply every field explicitly.
        var failed: [String] = []
        for cfg in profileByKey.values {
            let id = cfg.restoreIdentifier
            do {
                try addRoute(appIdentifier: id,
                             deviceUIDOrName: cfg.deviceUID,
                             secondaryDeviceUIDOrName: cfg.secondaryDeviceUID,
                             volume: cfg.volume,
                             allowBoost: cfg.allowBoost,
                             muted: cfg.muted,
                             balance: cfg.balance, eqEnabled: cfg.eqEnabled,
                             eqLow: cfg.eqLow, eqMid: cfg.eqMid, eqHigh: cfg.eqHigh)
                // Re-assert the profile's values: `addRoute`'s same-device retarget path only
                // updates volume, so without this a profile switch could leave stale
                // boost/mute/balance/EQ on a route it merely re-pointed. No-ops for a route
                // that failed to build (the config row below already carries the values).
                setBoostAllowed(for: id, cfg.allowBoost)
                setVolume(for: id, to: cfg.volume)
                setMuted(for: id, to: cfg.muted, persist: true)
                setBalance(for: id, to: cfg.balance)
                setEQ(for: id, enabled: cfg.eqEnabled, low: cfg.eqLow, mid: cfg.eqMid, high: cfg.eqHigh)
            } catch {
                // The device is absent (or the tap couldn't be created): keep the row so it
                // shows as a suspended route and rebuilds when the device returns.
                logger.error("applyProfile: build failed for \(id): \(error) — kept as config row")
                persistConfigOnly(cfg)
                failed.append(cfg.appName ?? id)
            }
        }

        // Record the advisory label and persist the profiles slice.
        config.activeProfile = storedName
        activeProfileLabel = storedName
        persistProfiles()

        // Recompute the suspended-route list against the new config set.
        reconcileRoutes()
        logger.info("Profile applied: \(storedName) (\(failed.count) failed build(s))")
        return failed
    }

    /// Suppress the active-profile-label clear for the duration of an internal
    /// rebuild/reconcile/restore path, returning the prior suppression state to restore.
    /// Paired with `endProfilePreserved`, saved-and-restored so nested machinery composes:
    ///
    ///     let prev = beginProfilePreserved(); defer { endProfilePreserved(prev) }
    ///
    /// so only a genuine user mutation clears the label.
    private func beginProfilePreserved() -> Bool {
        let previous = suppressActiveProfileClear
        suppressActiveProfileClear = true
        return previous
    }

    private func endProfilePreserved(_ previous: Bool) { suppressActiveProfileClear = previous }

    /// Clears the active-profile label (in memory + on disk) when a genuine user route
    /// mutation invalidates it. A cheap guard first: no-op when suppression is on (an
    /// internal rebuild) or no label is set (the common case — nothing to write).
    private func clearActiveProfileIfUserMutation() {
        guard !suppressActiveProfileClear, activeProfileLabel != nil else { return }
        activeProfileLabel = nil
        config.activeProfile = nil
        AppConfig.updatingProfiles { $0.activeProfile = nil }
    }

    /// Persists the profiles dict + active label, preserving on-disk routes and bindings.
    private func persistProfiles() {
        let profiles = config.profiles
        let active = config.activeProfile
        AppConfig.updatingProfiles { cfg in
            cfg.profiles = profiles
            cfg.activeProfile = active
        }
    }
}

// MARK: - UI snapshot seam

extension AudioRouter {
    /// Installs demo routes for `audio-router ui-snapshot`. Refused outside the isolated
    /// preview process, so it can never replace a real session's routes.
    func installPreviewRoutes(_ routes: [ActiveRoute]) {
        guard ProcessInfo.processInfo.environment["AUDIO_ROUTER_PREVIEW"] == "1" else { return }
        activeRoutes = Dictionary(uniqueKeysWithValues: routes.map { ($0.appIdentifier.lowercased(), $0) })
    }
}
