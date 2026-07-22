import Foundation

/// A command failure carrying a human-readable message that goes straight into the
/// response's `error` field. `LocalizedError` so in-process callers (App Intents, the
/// URL scheme) surface the same message the socket puts in `error`.
struct ControlError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// Executes a control-channel request against the *live* app state. Every entry point is
/// `@MainActor` because all mutating `AppStore`/`AudioRouter` APIs are main-thread in UI
/// mode; `ControlServer` reads/parses the request off-main and hops here to run it.
///
/// App matching reuses the same identifier semantics `addRoute`/`setVolume` use — the
/// caller passes a free string (bundle id, display name, or the lookup key) and this
/// resolves it to the route's `activeRoutes` key.
@MainActor
enum ControlCommands {
    /// Runs one command and returns the encoded response line (never throws — a thrown
    /// `ControlError`/`Error` becomes an `ok: false` response).
    static func execute(cmd: String, args: [String: Any], store: AppStore) -> Data {
        do {
            let data = try run(cmd: cmd, args: args, store: store)
            return ControlProtocol.encodeResponse(ok: true, data: data)
        } catch let error as ControlError {
            return ControlProtocol.encodeResponse(ok: false, error: error.message)
        } catch {
            return ControlProtocol.encodeResponse(ok: false, error: (error as NSError).localizedDescription)
        }
    }

    /// Run one command and return its raw data payload, throwing `ControlError` on
    /// failure. The in-process entry point for callers that want the value and a typed
    /// error rather than the encoded socket line — App Intents and the `audiorouter://`
    /// URL scheme both dispatch here so their behavior matches the CLI/socket exactly.
    static func perform(cmd: String, args: [String: Any], store: AppStore) throws -> Any? {
        try run(cmd: cmd, args: args, store: store)
    }

    /// A one-line, human-readable summary of the current routes for `GetRoutesStatusIntent`
    /// (Siri/Shortcuts speaks/returns it). Kept here so it reads the same live state the
    /// rest of the verb surface does.
    static func routesSummary(store: AppStore) -> String {
        let routes = store.router.routes.sorted { $0.displayName < $1.displayName }
        guard !routes.isEmpty else {
            return store.router.suspendedRoutes.isEmpty
                ? "No active routes."
                : "No active routes (some are waiting for their output device)."
        }
        let parts = routes.map { r -> String in
            let pct = Int((r.volume * 100).rounded())
            let state = r.isMuted ? "muted" : "\(pct)%"
            return "\(r.displayName) → \(r.deviceLabel) (\(state))"
        }
        let focus: String
        if store.isFocusPaused {
            focus = store.focusAction == .duck
                ? " All routes are ducked."
                : " All routes are paused."
        } else {
            focus = ""
        }
        return parts.joined(separator: "; ") + "." + focus
    }

    private static func run(cmd: String, args: [String: Any], store: AppStore) throws -> Any? {
        let router = store.router
        switch cmd {
        case "status":
            return statusPayload(store: store)

        case "stats":
            // Self-metrics: the latest 30 s diagnostics sample (memory/CPU/battery
            // proxies). Populated by AppStore's fallback tick; a just-launched app
            // may not have a sample yet.
            guard let d = store.latestDiagnostics else {
                return ["available": false, "note": "no sample yet — first tick lands ~30 s after launch"]
            }
            return [
                "available": true,
                "memoryBytes": d.physFootprintBytes,
                "memory": d.formattedFootprint,
                "cpuPercent": d.cpuPercentSinceLast,
                "idleWakeups": d.idleWakeupsSinceLast,
                "thermalState": d.thermalState,
                "activeRoutes": d.activeRouteCount,
                "parkedRoutes": d.parkedRouteCount,
                "sampledAt": ISO8601DateFormatter().string(from: d.timestamp),
            ]

        case "devices":
            return deviceList()

        case "processes":
            return processList()

        case "set-volume":
            let key = try requireActive(router, string(args, "app"))
            let volume = try requireDouble(args, "volume")
            router.setVolume(for: key, to: Float(volume))
            let clamped = router.routes.first { $0.appIdentifier == key }?.volume ?? Float(volume)
            return ["app": key, "volume": Double(clamped)]

        case "mute":
            let key = try requireActive(router, string(args, "app"))
            let on = try requireBool(args, "on")
            router.setMuted(for: key, to: on, persist: true)
            return ["app": key, "muted": on]

        case "boost":
            let key = try requireActive(router, string(args, "app"))
            let on = try requireBool(args, "on")
            router.setBoostAllowed(for: key, on)
            return ["app": key, "boost": on]

        case "set-balance":
            let key = try requireActive(router, string(args, "app"))
            let balance = try requireDouble(args, "balance")
            router.setBalance(for: key, to: Float(balance))
            let clamped = router.routes.first { $0.appIdentifier == key }?.balance ?? Float(balance)
            return ["app": key, "balance": Double(clamped)]

        case "set-eq":
            let key = try requireActive(router, string(args, "app"))
            let on = try requireBool(args, "enabled")
            // Omitted band gains keep the route's current value, so `eq <app> off` (or a
            // partial update) doesn't silently flatten the stored curve.
            let cur = router.routes.first { $0.appIdentifier == key }
            let low = (args["low"] as? NSNumber)?.floatValue ?? cur?.eqLow ?? 0
            let mid = (args["mid"] as? NSNumber)?.floatValue ?? cur?.eqMid ?? 0
            let high = (args["high"] as? NSNumber)?.floatValue ?? cur?.eqHigh ?? 0
            router.setEQ(for: key, enabled: on, low: low, mid: mid, high: high)
            let r = router.routes.first { $0.appIdentifier == key }
            return ["app": key, "enabled": on,
                    "low": Double(r?.eqLow ?? low), "mid": Double(r?.eqMid ?? mid),
                    "high": Double(r?.eqHigh ?? high)]

        case "record":
            let key = try requireActive(router, string(args, "app"))
            let on = try requireBool(args, "on")
            if on {
                let url = try router.startRecording(for: key)
                return ["app": key, "recording": true, "file": url.path]
            } else {
                let url = router.stopRecording(for: key)
                let file: Any = url?.path ?? NSNull()
                return ["app": key, "recording": false, "file": file]
            }

        case "route":
            let app = try string(args, "app")
            let device = try string(args, "device")
            // Optional second output device (multi-output route). An empty/absent value routes
            // to the single primary device, as before.
            let secondary = (args["secondary"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let volume = (args["volume"] as? NSNumber)?.floatValue ?? 1.0
            let key = try router.addRoute(appIdentifier: app, deviceUIDOrName: device,
                                          secondaryDeviceUIDOrName: secondary, volume: volume)
            let route = router.routes.first { $0.appIdentifier == key }
            var result: [String: Any] = ["app": key, "volume": Double(route?.volume ?? volume)]
            if let secName = route?.secondaryDevice?.name { result["secondary"] = secName }
            return result

        case "remove":
            let app = try string(args, "app")
            if let live = router.routes.first(where: { matches($0, app) }) {
                router.removeRoute(for: live.appIdentifier)
                return ["removed": live.appIdentifier, "kind": "live"]
            }
            if let suspended = router.suspendedRoutes.first(where: { matchesSuspended($0, app) }) {
                router.removeSuspendedRoute(id: suspended.id)
                return ["removed": suspended.id, "kind": "suspended"]
            }
            throw ControlError("No route matching '\(app)'")

        case "profile-list":
            return ["profiles": router.profileNames, "active": router.activeProfileName.map { $0 as Any } ?? NSNull()]

        case "profile-save":
            let name = try string(args, "name")
            guard let saved = router.saveProfile(named: name) else {
                throw ControlError("Profile name can't be empty")
            }
            return ["saved": saved, "routes": router.profileRouteCount(named: saved) ?? 0]

        case "profile-apply":
            let name = try string(args, "name")
            let failed = try router.applyProfile(named: name)
            guard failed.isEmpty else {
                throw ControlError("Profile '\(name)' applied, but these routes failed to build: "
                    + failed.joined(separator: ", "))
            }
            return ["applied": router.activeProfileName ?? name]

        case "profile-delete":
            let name = try string(args, "name")
            guard router.deleteProfile(named: name) else {
                throw ControlError("No profile named '\(name)'")
            }
            return ["deleted": name]

        case "pause-all":
            store.pauseAllRoutes()
            return ["paused": store.isFocusPaused, "action": store.focusAction.rawValue]

        case "resume-all":
            store.resumeAllRoutes()
            return ["paused": store.isFocusPaused, "action": store.focusAction.rawValue]

        default:
            throw ControlError("Unknown command '\(cmd)'")
        }
    }

    // MARK: - Payloads

    private static func statusPayload(store: AppStore) -> [String: Any] {
        let router = store.router
        let routes = router.routes
            .sorted { $0.appIdentifier < $1.appIdentifier }
            .map { r -> [String: Any] in
                [
                    "app": r.appIdentifier,
                    "name": r.displayName,
                    "bundleID": r.bundleID ?? NSNull(),
                    "deviceUID": r.persistDeviceUID,
                    "deviceName": r.targetDevice.name,
                    // The secondary INTENT (present even when the device is disconnected), plus a
                    // flag for whether it's currently attached — so a script sees a persisted
                    // second output that's merely unplugged rather than it vanishing from status.
                    "secondaryDeviceName": r.secondaryIntentName ?? r.secondaryIntentUID ?? NSNull(),
                    "secondaryConnected": r.secondaryDevice != nil,
                    "followsDefault": r.followsSystemDefault,
                    "volume": Double(r.volume),
                    "muted": r.isMuted,
                    "ducked": r.isDucked,
                    "boost": r.allowBoost,
                    "balance": Double(r.balance),
                    "eq": r.eqEnabled,
                    "eqLow": Double(r.eqLow),
                    "eqMid": Double(r.eqMid),
                    "eqHigh": Double(r.eqHigh),
                    "level": Double(r.engine.currentLevel),
                    "recording": router.isRecording(r.appIdentifier),
                ]
            }
        let suspended = router.suspendedRoutes.map { s -> [String: Any] in
            ["app": s.id, "name": s.displayName, "bundleID": s.bundleID ?? NSNull(), "deviceName": s.deviceName]
        }
        return [
            "version": appVersion(),
            "focusPaused": store.isFocusPaused,
            "routes": routes,
            "suspended": suspended,
            "devices": deviceList(),
        ]
    }

    private static func deviceList() -> [[String: Any]] {
        DeviceManager.listOutputDevices().map { d in
            var dict: [String: Any] = [
                "uid": d.uid,
                "name": d.name,
                "channels": d.channels,
                "sampleRate": d.nominalSampleRate,
                "transport": d.transportType,
            ]
            if let vol = DeviceVolume.volume(d.id) { dict["volume"] = Double(vol) }
            return dict
        }
    }

    private static func processList() -> [[String: Any]] {
        ProcessDetector.listAudioProcesses().map { p in
            [
                "pid": Int(p.pid),
                "name": p.displayName,
                "bundleID": (p.webAppBundleID ?? p.bundleID) ?? NSNull(),
                "webApp": p.isWebApp,
            ]
        }
    }

    static func appVersion() -> String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
    }

    // MARK: - App matching

    /// Loose match of a live route against a user-supplied identifier: the route's
    /// `activeRoutes` key, its bundle id, or its display name — exact first, then a
    /// substring so `spotify` finds `com.spotify.client`.
    private static func matches(_ route: AudioRouter.ActiveRoute, _ app: String) -> Bool {
        let a = app.lowercased()
        if route.appIdentifier.lowercased() == a { return true }
        if route.bundleID?.lowercased() == a { return true }
        if route.displayName.lowercased() == a { return true }
        if route.bundleID?.lowercased().contains(a) == true { return true }
        return route.displayName.lowercased().contains(a)
    }

    private static func matchesSuspended(_ route: AudioRouter.SuspendedRoute, _ app: String) -> Bool {
        let a = app.lowercased()
        return route.id.lowercased() == a
            || route.bundleID?.lowercased() == a
            || route.displayName.lowercased() == a
            || route.bundleID?.lowercased().contains(a) == true
            || route.displayName.lowercased().contains(a)
    }

    /// Resolve a user string to a live route's `activeRoutes` key, or throw.
    private static func requireActive(_ router: AudioRouter, _ app: String) throws -> String {
        guard let route = router.routes.first(where: { matches($0, app) }) else {
            throw ControlError("No active route for '\(app)'")
        }
        return route.appIdentifier
    }

    // MARK: - Arg extraction

    private static func string(_ args: [String: Any], _ key: String) throws -> String {
        guard let v = args[key] as? String, !v.isEmpty else { throw ControlError("Missing '\(key)'") }
        return v
    }

    private static func requireDouble(_ args: [String: Any], _ key: String) throws -> Double {
        guard let n = args[key] as? NSNumber else { throw ControlError("Missing numeric '\(key)'") }
        return n.doubleValue
    }

    private static func requireBool(_ args: [String: Any], _ key: String) throws -> Bool {
        if let b = args[key] as? Bool { return b }
        if let n = args[key] as? NSNumber { return n.boolValue }
        throw ControlError("Missing boolean '\(key)'")
    }
}
