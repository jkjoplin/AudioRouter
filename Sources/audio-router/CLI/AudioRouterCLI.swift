import Foundation
import AppKit

/// Command-line interface, used for scripting and diagnostics. The menu-bar UI is
/// the primary experience; the CLI shares the same `AudioRouter` core.
enum AudioRouterCLI {
    static func main() {
        let args = CommandLine.arguments.dropFirst()
        guard let subcommand = args.first else { printUsage(); return }

        let rest = Array(args.dropFirst())
        switch subcommand {
        case "devices":                 listDevices(args: rest)
        case "processes":               listAudioProcesses(args: rest)
        case "meter":                   runMeter(args: rest)
        case "route":                   runRoute(args: rest)
        case "status":                  runStatus(args: rest)
        case "stats":                   runStats(args: rest)
        case "set-volume", "setvolume": runSetVolume(args: rest)
        case "mute":                    runMute(args: rest)
        case "boost":                   runBoost(args: rest)
        case "balance":                 runBalance(args: rest)
        case "eq":                      runEQ(args: rest)
        case "record":                  runRecord(args: rest)
        case "pause-all", "pauseall":   runPauseAll(args: rest)
        case "resume-all", "resumeall": runResumeAll(args: rest)
        case "profile", "profiles":     runProfile(args: rest)
        case "remove", "rm":            runRemove(args: rest)
        case "permissions", "perm", "perms":
            _ = Permissions.requestScreenAndSystemAudioRecording()
        case "bundle", "build-app", "app":
            BundleBuilder.run(notarize: rest.contains("--notarize"))
        case "icon":                    generateIcon()
        case "preview":                 generatePreviews()
        case "assistant-preview":       MainActor.assumeIsolated { ListeningPreview.run() }
        case "ui-snapshot":             MainActor.assumeIsolated { UISnapshot.run() }
        case "assistant-policy-benchmark": ListeningBenchmark.run(args: rest, audio: false)
        case "assistant-audio-benchmark": ListeningBenchmark.run(args: rest, audio: true)
        case "assistant-diagnose":
            let config = (try? ListeningConfigFile.load()) ?? ListeningConfiguration()
            let sources = ProcessDetector.listeningSources(purposes: config.purposes)
            printJSON(sources.map { s in ["id": s.id, "name": s.name, "purpose": s.purpose.rawValue,
                "inputActive": s.runningInput, "outputActive": s.runningOutput] as [String: Any] })
        case "help", "-h", "--help":    printUsage()
        default:
            print("Unknown subcommand: \(subcommand)")
            printUsage()
        }
    }

    static func printUsage() {
        print("""
        audio-router — macOS per-app audio router (Core Audio process taps, 14.2+)

        Usage:
          audio-router                              Launch the menu-bar app (no arguments)
          audio-router devices [--json]             List output devices (with UIDs for routing)
          audio-router processes [--json]           List apps currently producing audio
          audio-router meter --app <name>           Capture + meter an app's level
          audio-router route [--app X --to Y [--and Z] --volume V]...
                                                    Route through the running app if it's up,
                                                    else start a standalone controller.
                                                    Use --to default to follow the system
                                                    default output device. Add --and <device>
                                                    to also play on a second output (e.g.
                                                    speakers + AirPods).

        Scripting the running app (via its local control socket; these need the app running):
          audio-router status [--json]              Show live routes + devices (or config if the app is down)
          audio-router stats [--json]               Show the app's own memory/CPU/battery footprint
          audio-router set-volume <app> <pct>       Set an app's volume (percent, e.g. 85, or a 0-2.0 fraction)
          audio-router mute <app> on|off            Mute/unmute a route
          audio-router boost <app> on|off           Allow this app to exceed 100% (up to 200%)
          audio-router balance <app> <-1..1>        Set stereo balance (-1 left, 0 center, +1 right)
          audio-router eq <app> on|off [low mid high]
                                                    Toggle the 3-band EQ; optional band gains in dB
                                                    (-12..12): low shelf, mid peak, high shelf
          audio-router record <app> on|off          Record a route's audio to ~/Music/Audio Router Recordings (.caf)
          audio-router pause-all                    Pause/duck every route ("make room for a call")
          audio-router resume-all                   Undo pause-all
          audio-router remove <app>                 Remove a route (live app, else from the config)

          audio-router profile list [--json]        List saved profiles (* marks the active one)
          audio-router profile save <name>          Snapshot the current routes as a named profile
          audio-router profile apply <name>         Switch to a saved profile (needs the app running)
          audio-router profile delete <name>        Delete a saved profile

          audio-router permissions                  Request Screen & System Audio Recording permission
          audio-router bundle [--notarize]          Build audio-router.app (recommended for clean TCC);
                                                    --notarize submits to Apple + staples (needs a
                                                    Developer ID and the `audio-router` notarytool
                                                    keychain profile)
          audio-router icon                         Regenerate Resources/AppIcon.icns from the brand artwork
          audio-router preview                      Render brand/UI previews to .build/preview (design review)
          audio-router assistant-preview            Open native assistant screens with isolated settings and automation off
          audio-router ui-snapshot                  Render the menu, Mixer, and Assistant with demo data to .build/ui-snapshots
          audio-router assistant-diagnose           Read app input/output activity metadata; never captures microphone audio
          audio-router assistant-policy-benchmark --manifest <json> --output <jsonl>
          audio-router assistant-audio-benchmark --manifest <json> --output <jsonl>
                                                    Offline evaluation; no routing, capture, or playback
          audio-router help

        Grant "Screen & System Audio Recording" when prompted. For the volume-key
        hotkeys, also grant Accessibility (menu-bar app → Settings).
        """)
    }

    // MARK: - devices / processes

    /// Device + process listing read the HAL directly, so they work whether or not the app
    /// is running (no control socket needed); `--json` emits the same data machine-readably.
    static func listDevices(args: [String] = []) {
        let devices = DeviceManager.listOutputDevices()
        if args.contains("--json") {
            printJSON(devices.map { d -> [String: Any] in
                var dict: [String: Any] = [
                    "uid": d.uid, "name": d.name, "channels": d.channels,
                    "sampleRate": d.nominalSampleRate, "transport": d.transportType,
                    "purposeHint": d.outputRoleHint.rawValue, "alive": d.isAlive,
                    "canBeCallOutput": d.canBecomeDefaultOutput,
                ]
                if let vol = DeviceVolume.volume(d.id) { dict["volume"] = Double(vol) }
                return dict
            })
            return
        }
        print("=== Audio Output Devices ===\n")
        if devices.isEmpty { print("No output devices found."); return }
        for (i, d) in devices.enumerated() {
            let vol = DeviceVolume.volume(d.id).map { String(format: "%.0f%%", $0 * 100) } ?? "n/a"
            print("[\(i)] \(d.name)")
            print("    UID: \(d.uid)")
            print("    \(d.channels)ch  \(Int(d.nominalSampleRate)) Hz  \(d.transportType)  volume: \(vol)")
            print("")
        }
        print("Tip: use the UID with `route --to <uid>`.")
    }

    static func listAudioProcesses(args: [String] = []) {
        let procs = ProcessDetector.listAudioProcesses()
        if args.contains("--json") {
            printJSON(procs.map { p -> [String: Any] in
                [
                    "pid": Int(p.pid),
                    "name": p.displayName,
                    "bundleID": (p.webAppBundleID ?? p.bundleID) ?? NSNull(),
                    "webApp": p.isWebApp,
                ]
            })
            return
        }
        print("=== Audio Producing Processes ===\n")
        if procs.isEmpty { print("No processes reporting audio output right now."); return }
        for p in procs {
            // For a Safari web-app helper, show the clean app name ("YouTube") and the
            // stable web-app bundle id rather than the bare "YouTube Graphics and Media"
            // / com.apple.WebKit.GPU the OS reports.
            let label = p.isWebApp ? "\(p.displayName)  [Safari web app]" : p.displayName
            print("- \(label) (pid: \(p.pid), bundle: \(p.webAppBundleID ?? p.bundleID ?? "unknown"))")
        }
    }

    // MARK: - meter

    static func runMeter(args: [String]) {
        var target: String?
        var i = 0
        while i < args.count {
            if (args[i] == "--app" || args[i] == "-a"), i + 1 < args.count { target = args[i + 1]; i += 2; continue }
            if (args[i] == "--pid" || args[i] == "-p"), i + 1 < args.count { target = "pid:\(args[i + 1])"; i += 2; continue }
            i += 1
        }
        guard let target else {
            print("Usage: audio-router meter --app <name>  |  --pid <pid>")
            return
        }

        let procs = ProcessDetector.listAudioProcesses()
        let match: AudioProcessInfo?
        if target.hasPrefix("pid:"), let pid = pid_t(target.dropFirst(4)) {
            match = procs.first { $0.pid == pid }
                ?? ProcessDetector.processObject(forPID: pid).map { AudioProcessInfo(processObjectID: $0, pid: pid, name: "pid-\(pid)", bundleID: nil) }
        } else {
            let lower = target.lowercased()
            match = procs.first { $0.name.lowercased().contains(lower) || ($0.bundleID?.lowercased().contains(lower) ?? false) }
        }
        guard let match else {
            print("No matching audio process for '\(target)'. Run `audio-router processes` while the app plays audio.")
            return
        }

        _ = Permissions.requestScreenAndSystemAudioRecording() // prompt once up front
        let processObjects = ProcessDetector.processObject(forPID: match.pid).map { [$0] } ?? []
        let engine = RouteEngine(processObjectIDs: processObjects,
                                 bundleIDs: match.bundleID.map { [$0] } ?? [],
                                 name: "meter-\(match.pid)",
                                 mode: .meter)
        do {
            try engine.start()
        } catch {
            print("Failed to start meter: \(error)")
            if Permissions.isTapCreationNoPermissionError(error) {
                print("Permission not active yet for this process. Quit and re-run, ideally via the bundled .app.")
            }
            return
        }

        print("Metering \(match.name) (Ctrl-C to stop)…\n")
        let timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { _ in
            let level = engine.currentLevel
            let db = level > 0 ? 20 * log10(level) : -96
            let bars = String(repeating: "█", count: max(0, min(40, Int((db + 60) / 2))))
            print(String(format: "RMS: %6.1f dB  %@", db, bars))
        }
        RunLoop.current.add(timer, forMode: .common)
        RunLoop.current.run()
    }

    // MARK: - route

    /// Bundle ids of the menu-bar app — `com.jkjoplin…` is the current id (Info.plist and
    /// `BundleBuilder`'s fallback minimal plist both use it); the legacy `com.example…` /
    /// `com.local…` ids are retained so the running-app detector still sees an old installed
    /// build. The app and a concurrently-running `route` CLI both read-modify-write
    /// `routes.json` unaware of each other (duplicate taps, last-writer-wins config), so the
    /// config-mutating CLI path warns when the app is up. It does not block —
    /// a power user may want both anyway.
    private static let appBundleIDs = ["com.jkjoplin.audio-router", "com.example.audio-router", "com.local.audio-router"]

    private static func isAppRunning() -> Bool {
        let selfPID = ProcessInfo.processInfo.processIdentifier
        return appBundleIDs.contains { id in
            NSRunningApplication.runningApplications(withBundleIdentifier: id)
                .contains { $0.processIdentifier != selfPID }
        }
    }

    private static func warnIfAppRunning() {
        guard isAppRunning() else { return }
        print("⚠️  audio-router.app is running — CLI routes will conflict with it "
            + "(duplicate taps, last-writer-wins config). Quit the app first or use the app UI.")
    }

    /// Guards the offline config-writing fallbacks: a dead socket is NOT proof the app is
    /// down (it binds late in bootstrap, and a bind can fail) — a stale whole-file write
    /// under a live app is a lost-update race, so refuse instead of racing.
    private static func refuseOfflineWriteIfAppRunning(json: Bool) {
        guard isAppRunning() else { return }
        let msg = "audio-router.app appears to be running but its control socket isn't answering — "
            + "retry in a moment, or quit the app before editing the config directly."
        if json { printJSON(["ok": false, "error": msg]) } else { print(msg) }
        exit(1)
    }

    static func runRoute(args: [String]) {
        var initialRoutes: [(app: String, device: String, secondary: String?, vol: Float)] = []
        var i = 0
        while i < args.count {
            if (args[i] == "--app" || args[i] == "-a"), i + 1 < args.count {
                let app = args[i + 1]; var device = ""; var secondary: String? = nil
                var vol: Float = 1.0; var j = i + 2
                while j < args.count {
                    if (args[j] == "--to" || args[j] == "-t" || args[j] == "--device"), j + 1 < args.count { device = args[j + 1]; j += 2; continue }
                    // Second output device for a multi-output route (issue #27).
                    if (args[j] == "--and" || args[j] == "--also"), j + 1 < args.count { secondary = args[j + 1]; j += 2; continue }
                    if (args[j] == "--volume" || args[j] == "-v"), j + 1 < args.count { vol = Float(args[j + 1]) ?? 1.0; j += 2; continue }
                    break
                }
                if !device.isEmpty { initialRoutes.append((app, device, secondary, vol)) }
                i = j; continue
            }
            i += 1
        }

        // Prefer the running app: routing through its control channel scripts the one live
        // router instead of building a second, tap-duplicating one. This supersedes the
        // standalone-mode "app is running" warning — we do the safe remote thing instead.
        if ControlClient.isAvailable() {
            if initialRoutes.isEmpty {
                if let reply = ControlClient.send(cmd: "status"), reply.ok, let data = reply.data as? [String: Any] {
                    printStatusHuman(data)
                }
                print("audio-router.app is running — its routes are managed by the app. "
                    + "Use `status`, `set-volume`, `mute`, `route --app … --to …`, `remove`, or the menu bar.")
                return
            }
            for r in initialRoutes {
                var routeArgs: [String: Any] = ["app": r.app, "device": r.device, "volume": Double(r.vol)]
                if let secondary = r.secondary { routeArgs["secondary"] = secondary }
                let reply = ControlClient.send(cmd: "route", args: routeArgs)
                let target = r.secondary.map { "\(r.device) + \($0)" } ?? r.device
                switch reply {
                case .some(let reply) where reply.ok: print("Routed \(r.app) → \(target)")
                case .some(let reply):                print("Failed to route \(r.app): \(reply.error ?? "unknown error")")
                case .none:                           print("Failed to route \(r.app): the app stopped responding.")
                }
            }
            return
        }

        _ = Permissions.requestScreenAndSystemAudioRecording() // prompt once up front
        warnIfAppRunning()
        // `nonisolated(unsafe)`: after setup, every touch of `router` happens on the main
        // queue via `onMainSync` in the input loop below (issue #65), and the engine-health
        // rebuild path also runs on main — single-queue confinement the compiler can't see.
        nonisolated(unsafe) let router = AudioRouter()
        var toStart = AppConfig.load().routes
        for (app, dev, secondary, vol) in initialRoutes {
            let cfg = RouteConfig(appBundleID: app.contains(".") ? app : nil,
                                  appName: app.contains(".") ? nil : app, deviceUID: dev,
                                  secondaryDeviceUID: secondary, volume: vol)
            if let idx = toStart.firstIndex(where: { $0.appBundleID == cfg.appBundleID || $0.appName == cfg.appName }) {
                toStart[idx] = cfg
            } else {
                toStart.append(cfg)
            }
        }

        // Patient outer loop for TCC propagation, matching the engine's own retry.
        var started = false
        for attempt in 1...5 {
            do { try router.startInitialRoutes(from: toStart); started = true; break }
            catch {
                if Permissions.isTapCreationNoPermissionError(error), attempt < 5 {
                    print("Initial routes attempt \(attempt)/5: permission not active yet, waiting…")
                    _ = Permissions.requestScreenAndSystemAudioRecording()
                    Thread.sleep(forTimeInterval: 1.0)
                } else {
                    print("Failed to start routes: \(error)")
                    break
                }
            }
        }
        if !started { print("Could not start initial routes. Quit and relaunch (ideally via the bundled .app).") }

        print("""
        === audio-router controller running ===
          status                  (s)
          volume <app> 0.85       (v)   0–100%, or up to 200% once boosted
          boost <app> on|off            allow this app to exceed 100% (up to 200%)
          balance <app> -1..1           stereo balance (-1 left, 0 center, +1 right)
          eq <app> on|off [lo mid hi]   3-band EQ; band gains in dB (-12..12)
          mute <app>              (m)   silence the route (keeps its volume)
          unmute <app>            (u)
          add <app> <device> [0.9]
          remove <app>            (rm)
          quit                    (q / Ctrl-C)
        """)

        let inputQueue = DispatchQueue(label: "audio-router.input", qos: .userInitiated)
        inputQueue.async {
            while true {
                print("> ", terminator: ""); fflush(stdout)
                guard let line = readLine()?.trimmingCharacters(in: .whitespacesAndNewlines), !line.isEmpty else { continue }
                let parts = line.split(separator: " ").map(String.init)
                // Issue #65: the engine-health debounce dispatches route rebuilds onto the
                // main queue (serviced by the `RunLoop.current.run()` below), so ALL router
                // mutation/reads must be confined there too — otherwise this input thread
                // and a health rebuild race on the same `activeRoutes` dictionary.
                // Syncing onto main from this background thread is deadlock-free because
                // the main thread only runs a plain RunLoop and never syncs back onto the
                // input queue; keep that invariant. Blocking here also means the command
                // finishes (and prints its result) before the next prompt.
                onMainSync {
                // (switch body kept at its original indentation for a minimal diff)
                switch parts.first?.lowercased() ?? "" {
                case "status", "s": print(router.statusString())
                case "volume", "vol", "v":
                    if parts.count >= 3, let v = Float(parts[2]) { router.setVolume(for: parts[1], to: v) }
                    else { print("usage: volume <app> <0.0-1.0, or up to 2.0 when boosted via `boost <app> on`>") }
                case "boost", "b":
                    if parts.count >= 3, let on = ["on", "true", "1", "yes"].contains(parts[2].lowercased()) ? true
                        : (["off", "false", "0", "no"].contains(parts[2].lowercased()) ? false : nil) {
                        router.setBoostAllowed(for: parts[1], on)
                        print("\(parts[1]) boost \(on ? "enabled (up to 200%)" : "disabled (capped at 100%)")")
                    } else { print("usage: boost <app> on|off") }
                case "balance", "bal":
                    if parts.count >= 3, let v = Float(parts[2]), v >= -1, v <= 1 {
                        router.setBalance(for: parts[1], to: v)
                        print("\(parts[1]) balance \(String(format: "%+.2f", v))")
                    } else { print("usage: balance <app> <-1.0..1.0>") }
                case "eq":
                    if parts.count >= 3, let on = ["on", "true", "1", "yes"].contains(parts[2].lowercased()) ? true
                        : (["off", "false", "0", "no"].contains(parts[2].lowercased()) ? false : nil) {
                        // Keep the route's current band gains unless all three are supplied.
                        let cur = router.routes.first { $0.appIdentifier == parts[1].lowercased() }
                        let lo = parts.count > 3 ? (Float(parts[3]) ?? cur?.eqLow ?? 0) : cur?.eqLow ?? 0
                        let md = parts.count > 4 ? (Float(parts[4]) ?? cur?.eqMid ?? 0) : cur?.eqMid ?? 0
                        let hi = parts.count > 5 ? (Float(parts[5]) ?? cur?.eqHigh ?? 0) : cur?.eqHigh ?? 0
                        router.setEQ(for: parts[1], enabled: on, low: lo, mid: md, high: hi)
                        print("\(parts[1]) eq \(on ? "on" : "off") (low \(lo) mid \(md) high \(hi) dB)")
                    } else { print("usage: eq <app> on|off [low mid high]") }
                case "mute", "m":
                    if parts.count >= 2 { router.setMuted(for: parts[1], to: true); print("Muted \(parts[1])") }
                    else { print("usage: mute <app>") }
                case "unmute", "u":
                    if parts.count >= 2 { router.setMuted(for: parts[1], to: false); print("Unmuted \(parts[1])") }
                    else { print("usage: unmute <app>") }
                case "add", "a":
                    if parts.count >= 3 {
                        let v: Float = parts.count > 3 ? (Float(parts[3]) ?? 1.0) : 1.0
                        do { try router.addRoute(appIdentifier: parts[1], deviceUIDOrName: parts[2], volume: v); print("Added \(parts[1])") }
                        catch { print("Failed to add: \(error)") }
                    } else { print("usage: add <app> <device-uid-or-name> [volume]") }
                case "remove", "rm", "stop":
                    if parts.count >= 2 { router.removeRoute(for: parts[1]); print("Removed \(parts[1])") }
                    else { print("usage: remove <app>") }
                case "quit", "exit", "q": router.stopAll(); exit(0)
                default: print("Commands: status, volume, boost, balance, eq, mute, unmute, add, remove, quit")
                }
                }   // onMainSync
            }
        }
        RunLoop.current.run()
    }

    /// Synchronously runs `body` on the main queue WITHOUT adopting MainActor isolation.
    /// A closure literal passed straight to `DispatchQueue.main.sync` is inferred
    /// `@MainActor` in Swift 6, and `AudioRouter` is deliberately not `@MainActor` (the
    /// CLI mutates it — see CLAUDE.md), so the indirection keeps the closure nonisolated
    /// while still confining execution to the main queue (issue #65). Safe because `sync`
    /// blocks the caller: the closure never runs concurrently with the calling thread.
    private static func onMainSync(_ body: () -> Void) {
        DispatchQueue.main.sync(execute: body)
    }

    // MARK: - Control-channel verbs (script the running app)

    /// `stats`: the running app's self-metrics (30 s sampling cadence). Socket-only —
    /// there's no meaningful offline fallback for a live resource footprint.
    static func runStats(args: [String]) {
        let json = args.contains("--json")
        guard let reply = ControlClient.send(cmd: "stats") else {
            reportFailure("audio-router.app is not running — stats measure the live app.", json: json)
            exit(1)
        }
        guard reply.ok, let data = reply.data as? [String: Any] else {
            reportFailure(reply.error ?? "stats failed", json: json); exit(1)
        }
        if json { printJSON(data); return }
        if data["available"] as? Bool != true {
            print(data["note"] as? String ?? "No sample yet — try again in ~30 s.")
            return
        }
        let mem = data["memory"] as? String ?? "?"
        let cpu = data["cpuPercent"] as? Double ?? 0
        let wakeups = data["idleWakeups"] as? UInt64 ?? (data["idleWakeups"] as? Int).map(UInt64.init) ?? 0
        let active = data["activeRoutes"] as? Int ?? 0
        let parked = data["parkedRoutes"] as? Int ?? 0
        print("Memory: \(mem)   CPU: \(String(format: "%.1f", cpu))%   Idle wakeups: \(wakeups)/sample")
        print("Routes: \(active) active" + (parked > 0 ? " (\(parked) idle-parked)" : ""))
        if let at = data["sampledAt"] as? String { print("Sampled: \(at)") }
    }

    /// `status`: the live routes + devices from the running app, or — if the app is down —
    /// the persisted config, so the command is always useful. `--json` in both paths.
    static func runStatus(args: [String]) {
        let json = args.contains("--json")
        if let reply = ControlClient.send(cmd: "status") {
            guard reply.ok, let data = reply.data as? [String: Any] else {
                reportFailure(reply.error ?? "status failed", json: json); exit(1)
            }
            if json { printJSON(data) } else { printStatusHuman(data) }
            return
        }
        // App not running: report the on-disk config so scripts still see the routes.
        let cfg = AppConfig.load()
        if json {
            printJSON(configStatusPayload(cfg))
        } else {
            print("audio-router.app is not running — showing the saved config (\(cfg.routes.count) route(s)):")
            if cfg.routes.isEmpty { print("  (none)") }
            let availableUIDs = Set(DeviceManager.listOutputDevices().map { $0.uid })
            let defaultUID = DeviceManager.defaultOutputDeviceUID()
            for r in cfg.routes {
                let devName = r.deviceName ?? r.deviceUID
                var dev = RouteConfig.isSystemDefault(r.deviceUID) ? "System Default (\(devName))" : devName
                // Resolve the sentinel so a follow-default route whose current default IS the
                // configured secondary doesn't print a "+ X" the app would actually suppress
                // (the collision builds single-output).
                let resolvedPrimary = RouteConfig.isSystemDefault(r.deviceUID) ? defaultUID : r.deviceUID
                if let sec = r.secondaryDeviceUID, sec != resolvedPrimary {
                    dev += " + \(r.secondaryDeviceName ?? sec)"
                    if !availableUIDs.contains(sec) { dev += " (disconnected)" }
                }
                let bal = abs(r.balance) > 0.001 ? String(format: "  [balance %+.2f]", r.balance) : ""
                print(String(format: "  • %@ → %@  vol %.2f%@%@%@%@",
                             r.appName ?? r.appIdentifier, dev, r.volume,
                             r.muted ? "  [muted]" : "", r.allowBoost ? "  [boost]" : "",
                             bal, r.eqEnabled ? "  [EQ]" : ""))
            }
        }
    }

    /// Reject a bad invocation. With `--json`, scripts must still get parsable stdout on
    /// the failure path, not bare usage prose.
    private static func usageError(_ usage: String, json: Bool) -> Never {
        if json { printJSON(["ok": false, "error": usage]) } else { print("usage: \(usage)") }
        exit(2)
    }

    static func runSetVolume(args: [String]) {
        let json = args.contains("--json")
        let pos = positional(args)
        guard pos.count >= 2, let value = Double(pos[1]) else {
            usageError("audio-router set-volume <app> <percent 0-200, or a 0-2.0 fraction>", json: json)
        }
        // Accept both "85" (percent) and "0.85"/"1.5" (fraction): anything above 2.0 is
        // read as a percentage. The server clamps to the route's ceiling and returns it.
        let volume = value > 2.0 ? value / 100.0 : value
        remoteMutation(cmd: "set-volume", args: ["app": pos[0], "volume": volume], json: json)
    }

    static func runMute(args: [String]) {
        let json = args.contains("--json")
        let pos = positional(args)
        guard pos.count >= 2, let on = parseOnOff(pos[1]) else {
            usageError("audio-router mute <app> on|off", json: json)
        }
        remoteMutation(cmd: "mute", args: ["app": pos[0], "on": on], json: json)
    }

    static func runBoost(args: [String]) {
        let json = args.contains("--json")
        let pos = positional(args)
        guard pos.count >= 2, let on = parseOnOff(pos[1]) else {
            usageError("audio-router boost <app> on|off", json: json)
        }
        remoteMutation(cmd: "boost", args: ["app": pos[0], "on": on], json: json)
    }

    static func runBalance(args: [String]) {
        let json = args.contains("--json")
        let pos = positional(args)
        guard pos.count >= 2, let value = Double(pos[1]), value >= -1, value <= 1 else {
            usageError("audio-router balance <app> <-1.0 (left) .. 0 (center) .. 1.0 (right)>", json: json)
        }
        remoteMutation(cmd: "set-balance", args: ["app": pos[0], "balance": value], json: json)
    }

    static func runEQ(args: [String]) {
        let json = args.contains("--json")
        let pos = positional(args)
        guard pos.count >= 2, let on = parseOnOff(pos[1]) else {
            usageError("audio-router eq <app> on|off [low mid high]  (band gains in dB, -12..12)", json: json)
        }
        // Optional band gains: pass only those the caller supplied so the server keeps the rest.
        var cmdArgs: [String: Any] = ["app": pos[0], "enabled": on]
        let bands = ["low", "mid", "high"]
        for (i, key) in bands.enumerated() where pos.count >= i + 3 {
            guard let g = Double(pos[i + 2]) else {
                usageError("audio-router eq <app> on|off [low mid high]  (band gains in dB, -12..12)", json: json)
            }
            cmdArgs[key] = g
        }
        remoteMutation(cmd: "set-eq", args: cmdArgs, json: json)
    }

    /// `record <app> on|off`: start/stop recording a live route to a `.caf`. Live-only (the
    /// recording captures the running engine's audio), so it goes straight through the socket
    /// and errors if the app is down.
    static func runRecord(args: [String]) {
        let json = args.contains("--json")
        let pos = positional(args)
        guard pos.count >= 2, let on = parseOnOff(pos[1]) else {
            usageError("audio-router record <app> on|off", json: json)
        }
        remoteMutation(cmd: "record", args: ["app": pos[0], "on": on], json: json)
    }

    static func runPauseAll(args: [String]) {
        remoteMutation(cmd: "pause-all", args: [:], json: args.contains("--json"))
    }
    static func runResumeAll(args: [String]) {
        remoteMutation(cmd: "resume-all", args: [:], json: args.contains("--json"))
    }

    // MARK: - profiles (named route-set snapshots)

    /// `profile list|save|apply|delete <name>`. Socket-first like the other verbs; the
    /// offline fallback edits the config file directly for list/save/delete (a snapshot is
    /// just the saved routes), while apply needs the running app (it mutates live routes),
    /// so it exits 1 when the app is down.
    static func runProfile(args: [String]) {
        let json = args.contains("--json")
        let pos = positional(args)
        guard let sub = pos.first?.lowercased() else {
            usageError("audio-router profile list|save|apply|delete <name>", json: json)
        }
        // Remaining positionals form the name (joined so an unquoted multi-word name works).
        let name = pos.dropFirst().joined(separator: " ")
        switch sub {
        case "list", "ls":
            runProfileList(json: json)
        case "save":
            guard !name.isEmpty else { usageError("audio-router profile save <name>", json: json) }
            runProfileSave(name: name, json: json)
        case "apply", "switch", "use":
            guard !name.isEmpty else { usageError("audio-router profile apply <name>", json: json) }
            remoteMutation(cmd: "profile-apply", args: ["name": name], json: json)
        case "delete", "rm", "remove":
            guard !name.isEmpty else { usageError("audio-router profile delete <name>", json: json) }
            runProfileDelete(name: name, json: json)
        default:
            usageError("audio-router profile list|save|apply|delete <name>", json: json)
        }
    }

    private static func runProfileList(json: Bool) {
        if let reply = ControlClient.send(cmd: "profile-list") {
            guard reply.ok, let data = reply.data as? [String: Any] else {
                reportFailure(reply.error ?? "profile list failed", json: json); exit(1)
            }
            printProfileList(names: data["profiles"] as? [String] ?? [],
                             active: data["active"] as? String, json: json)
            return
        }
        // App down: read the saved config.
        let cfg = AppConfig.load()
        printProfileList(names: cfg.profileNames, active: cfg.activeProfile, json: json)
    }

    private static func printProfileList(names: [String], active: String?, json: Bool) {
        if json {
            printJSON(["ok": true, "data": ["profiles": names, "active": active.map { $0 as Any } ?? NSNull()]])
            return
        }
        if names.isEmpty { print("No saved profiles."); return }
        print("Saved profiles:")
        for n in names {
            let mark = (active?.lowercased() == n.lowercased()) ? "* " : "  "
            print("  \(mark)\(n)")
        }
    }

    private static func runProfileSave(name: String, json: Bool) {
        if let reply = ControlClient.send(cmd: "profile-save", args: ["name": name]) {
            emit(reply, json: json); return
        }
        // App down: snapshot the on-disk routes into the profile directly.
        refuseOfflineWriteIfAppRunning(json: json)
        var cfg = AppConfig.load()
        guard let saved = cfg.saveProfile(named: name) else {
            usageError("profile name can't be empty", json: json)
        }
        cfg.save()
        if json {
            printJSON(["ok": true, "data": ["saved": saved, "routes": cfg.routes.count]])
        } else {
            print("Saved profile '\(saved)' (\(cfg.routes.count) route(s)) to the config.")
        }
    }

    private static func runProfileDelete(name: String, json: Bool) {
        if let reply = ControlClient.send(cmd: "profile-delete", args: ["name": name]) {
            emit(reply, json: json); return
        }
        // App down: delete from the config directly.
        refuseOfflineWriteIfAppRunning(json: json)
        var cfg = AppConfig.load()
        guard cfg.deleteProfile(named: name) else {
            if json { printJSON(["ok": false, "error": "No profile named '\(name)'"]) }
            else { print("No profile named '\(name)'.") }
            exit(1)
        }
        cfg.save()
        if json { printJSON(["ok": true, "data": ["deleted": name]]) }
        else { print("Deleted profile '\(name)'.") }
    }

    /// `remove`: drop a route from the live app if it's up, otherwise from the on-disk
    /// config (so a route can be removed even with the app closed).
    static func runRemove(args: [String]) {
        let json = args.contains("--json")
        let pos = positional(args)
        guard let app = pos.first else { usageError("audio-router remove <app>", json: json) }
        if let reply = ControlClient.send(cmd: "remove", args: ["app": app]) {
            emit(reply, json: json)
            return
        }
        // App not running: edit the config directly.
        refuseOfflineWriteIfAppRunning(json: json)
        var cfg = AppConfig.load()
        let before = cfg.routes.count
        cfg.removeRoute(forAppIdentifier: app)
        let removed = before - cfg.routes.count
        if removed > 0 { cfg.save() }   // don't churn the file (lastUpdated) on a no-op
        if json {
            printJSON(["ok": true, "data": ["removed": removed, "source": "config"]])
        } else {
            print(removed > 0 ? "Removed \(removed) route(s) for '\(app)' from the saved config."
                              : "No saved route matching '\(app)'.")
        }
    }

    // MARK: - Control-channel plumbing

    /// A mutation that only makes sense against live audio: send it, print the result, and
    /// exit non-zero if the app isn't running (there's nothing to act on) or it errored.
    private static func remoteMutation(cmd: String, args: [String: Any], json: Bool) {
        guard let reply = ControlClient.send(cmd: cmd, args: args) else {
            if json { printJSON(["ok": false, "error": "app not running"]) }
            else { print("audio-router.app is not running — this controls the live app. Start it first.") }
            exit(1)
        }
        emit(reply, json: json)
    }

    /// Print a control-channel reply (human or JSON) and exit non-zero on failure.
    private static func emit(_ reply: ControlClient.Reply, json: Bool) {
        if json {
            var obj: [String: Any] = ["ok": reply.ok]
            if let d = reply.data { obj["data"] = d }
            if let e = reply.error { obj["error"] = e }
            printJSON(obj)
        } else if reply.ok {
            print(describe(reply.data))
        } else {
            print("Error: \(reply.error ?? "unknown error")")
        }
        if !reply.ok { exit(1) }
    }

    private static func reportFailure(_ message: String, json: Bool) {
        if json { printJSON(["ok": false, "error": message]) } else { print("Error: \(message)") }
    }

    /// A compact one-line summary of a mutation's `data` dict for humans.
    private static func describe(_ data: Any?) -> String {
        guard let dict = data as? [String: Any] else { return "OK" }
        let parts = dict.sorted { $0.key < $1.key }.map { "\($0.key)=\(unwrap($0.value))" }
        return "OK  " + parts.joined(separator: "  ")
    }

    private static func unwrap(_ v: Any) -> String {
        if v is NSNull { return "-" }
        if let d = v as? Double { return String(format: "%g", d) }
        return "\(v)"
    }

    /// Render the app's `status` payload as human-readable lines.
    private static func printStatusHuman(_ data: [String: Any]) {
        let version = data["version"] as? String ?? "?"
        let routes = data["routes"] as? [[String: Any]] ?? []
        let suspended = data["suspended"] as? [[String: Any]] ?? []
        print("audio-router \(version) — \(routes.count) active route(s)"
            + ((data["focusPaused"] as? Bool == true) ? "  [pause-all in effect]" : ""))
        if routes.isEmpty { print("  (no active routes)") }
        for r in routes {
            let name = r["name"] as? String ?? r["app"] as? String ?? "?"
            let devName = r["deviceName"] as? String ?? "?"
            var dev = (r["followsDefault"] as? Bool == true) ? "System Default (\(devName))" : devName
            if let sec = r["secondaryDeviceName"] as? String {
                dev += " + \(sec)"
                if r["secondaryConnected"] as? Bool == false { dev += " (disconnected)" }
            }
            let vol = r["volume"] as? Double ?? 0
            var tags = ""
            if r["muted"] as? Bool == true { tags += "  [muted]" }
            if r["ducked"] as? Bool == true { tags += "  [ducked]" }
            if r["boost"] as? Bool == true { tags += "  [boost]" }
            if let bal = r["balance"] as? Double, abs(bal) > 0.001 {
                tags += String(format: "  [balance %+.2f]", bal)
            }
            if r["eq"] as? Bool == true { tags += "  [EQ]" }
            if r["recording"] as? Bool == true { tags += "  [REC]" }
            print(String(format: "  • %@ → %@  vol %.2f%@", name, dev, vol, tags))
        }
        for s in suspended {
            let name = s["name"] as? String ?? "?"
            let dev = s["deviceName"] as? String ?? "?"
            print("  • \(name) → \(dev)  [suspended: device disconnected]")
        }
    }

    /// The `status --json` shape when the app is down: mirror the live payload's keys from
    /// the persisted config so a script sees the same fields either way.
    private static func configStatusPayload(_ cfg: AppConfig) -> [String: Any] {
        let availableUIDs = Set(DeviceManager.listOutputDevices().map { $0.uid })
        let defaultUID = DeviceManager.defaultOutputDeviceUID()
        let routes = cfg.routes.map { r -> [String: Any] in
            // Mirror the app's behavior: a secondary that currently RESOLVES TO THE PRIMARY
            // (follow-default landed on it) is not attached — the app builds single-output
            // for that collision — so report it as not connected, matching the live payload.
            let resolvedPrimary = RouteConfig.isSystemDefault(r.deviceUID) ? defaultUID : r.deviceUID
            return [
                "app": r.restoreIdentifier,
                "name": r.appName ?? r.appIdentifier,
                "bundleID": r.appBundleID ?? NSNull(),
                "deviceUID": r.deviceUID,
                "deviceName": r.deviceName ?? r.deviceUID,
                "secondaryDeviceName": r.secondaryDeviceName ?? r.secondaryDeviceUID ?? NSNull(),
                "secondaryConnected": r.secondaryDeviceUID.map {
                    availableUIDs.contains($0) && $0 != resolvedPrimary
                } ?? false,
                "followsDefault": RouteConfig.isSystemDefault(r.deviceUID),
                "volume": Double(r.volume),
                "muted": r.muted,
                "boost": r.allowBoost,
                "balance": Double(r.balance),
                "eq": r.eqEnabled,
                "eqLow": Double(r.eqLow),
                "eqMid": Double(r.eqMid),
                "eqHigh": Double(r.eqHigh),
            ]
        }
        return ["version": "offline", "running": false, "routes": routes]
    }

    // MARK: - Small arg/JSON helpers

    /// Positional (non-flag) args, dropping anything starting with `--`.
    private static func positional(_ args: [String]) -> [String] { args.filter { !$0.hasPrefix("--") } }

    private static func parseOnOff(_ s: String) -> Bool? {
        let l = s.lowercased()
        if ["on", "true", "1", "yes"].contains(l) { return true }
        if ["off", "false", "0", "no"].contains(l) { return false }
        return nil
    }

    /// Pretty-print any JSON-legal value to stdout (used by every `--json` path).
    private static func printJSON(_ obj: Any) {
        if let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
           let s = String(data: data, encoding: .utf8) {
            print(s)
        } else {
            print("{}")
        }
    }

    // MARK: - icon / preview (asset generation)

    /// Renders the brand artwork into `Resources/AppIcon.icns` for the bundle.
    static func generateIcon() {
        MainActor.assumeIsolated {
            _ = NSApplication.shared   // ImageRenderer wants an app object available
            let out = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent("Resources/AppIcon.icns")
            do {
                try BrandAssets.generateICNS(to: out)
                print("✅ Wrote \(out.path)")
            } catch {
                print("Icon generation failed: \(error)")
            }
        }
    }

    /// Renders a gallery of brand views to `.build/preview/` for visual review.
    static func generatePreviews() {
        MainActor.assumeIsolated {
            _ = NSApplication.shared
            let dir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent(".build/preview")
            do {
                try BrandAssets.writePreviews(to: dir)
                print("✅ Previews in \(dir.path)")
            } catch {
                print("Preview generation failed: \(error)")
            }
        }
    }
}
