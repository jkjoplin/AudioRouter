import Foundation

/// Simple persistent config for personal routes.
/// Stored as JSON, keyed by app bundle ID (preferred) or name.
struct RouteConfig: Codable, Equatable {
    var appBundleID: String?
    var appName: String?          // fallback / display
    /// The lowercased identifier the route was originally created with (e.g. a
    /// free-text CLI name like "safari"). Preserved so a route addressed by that
    /// name keeps the same `activeRoutes` key after a restart instead of being
    /// re-keyed to the resolved bundle ID. `nil` for legacy configs or when the
    /// creation identifier already equals the bundle ID.
    var lookupKey: String? = nil
    var deviceUID: String
    /// Last-known human-readable name of the target device, captured at route
    /// creation. Lets a suspended route (its device disconnected) still show a
    /// meaningful device name in the UI, since a vanished device can't be looked up
    /// by UID. Optional/lenient for legacy configs.
    var deviceName: String? = nil
    /// Optional SECOND output device for a multi-output route ("Spotify to both the speakers
    /// and AirPods", issue #27). When set, the route's engine renders onto this device too,
    /// drift-compensated against the primary. `nil` for an ordinary single-output route.
    /// Never the follow-default sentinel — the secondary must be a concrete device.
    var secondaryDeviceUID: String? = nil
    /// Last-known human-readable name of the secondary device (like `deviceName`), so a route
    /// whose secondary disconnected can still label the pair. Optional/lenient.
    var secondaryDeviceName: String? = nil
    var volume: Float = 1.0
    /// Per-app opt-in to exceed 100%. When `false` (the default) this app's gain is
    /// capped at 1.0; ticking the route's "Allow 200%" checkbox raises the ceiling
    /// to 2.0. Kept per-route so boosting one loud app doesn't unlock the rest.
    var allowBoost: Bool = false
    /// Whether this route is muted (engine gain forced to 0) independent of `volume`,
    /// so unmuting restores the exact slider value. Persisted so a deliberately-muted
    /// app stays muted across restarts (the row shows a muted glyph, so it doesn't
    /// read as broken). Transient "pause all"/auto-pause-on-call mutes are applied
    /// with `persist: false` and so are NOT written here.
    var muted: Bool = false
    /// Stereo balance, −1 (full left) … 0 (center) … +1 (full right). Persisted so a
    /// panned route restores where the user left it. Legacy files default to 0 (center).
    var balance: Float = 0
    /// Whether the 3-band EQ is engaged. When `false` the bands are bypassed entirely
    /// regardless of the stored gains. Legacy files default to off.
    var eqEnabled: Bool = false
    /// EQ band gains in dB (−12…+12): low shelf (250 Hz), mid peak (1 kHz), high shelf
    /// (4 kHz). Kept even while `eqEnabled` is false so toggling the EQ back on restores
    /// the curve. Legacy files default to flat (0 dB).
    var eqLow: Float = 0
    var eqMid: Float = 0
    var eqHigh: Float = 0

    /// Human friendly identifier for matching user input
    var appIdentifier: String {
        appBundleID ?? appName ?? "unknown"
    }

    /// The identifier to feed back into `AudioRouter.addRoute` so the live route's
    /// key matches the one the route was created under. Prefers the preserved
    /// `lookupKey`, falling back to the bundle-ID/name `appIdentifier`.
    var restoreIdentifier: String {
        lookupKey ?? appIdentifier
    }
}

extension RouteConfig {
    /// Sentinel `deviceUID` marking a route that tracks the system default output
    /// device instead of a fixed one ("keep this app wherever my sound goes"). It is
    /// never a real device UID, so it is resolved to the *current* default at build
    /// time and re-resolved whenever the default changes. Persisted verbatim (just a
    /// string, so the lenient decoder is unaffected) — never the resolved UID, or the
    /// route would stop following after one restart.
    static let systemDefaultUID = "system-default"

    /// Whether a user-supplied device string means "follow the system default output".
    /// Accepts the canonical sentinel plus the friendly literals a person or script
    /// might type from the CLI / URL scheme / App Intent.
    static func isSystemDefault(_ deviceUIDOrName: String) -> Bool {
        switch deviceUIDOrName.lowercased() {
        case systemDefaultUID, "default", "system default": return true
        default: return false
        }
    }
}

extension RouteConfig {
    /// Lenient decode so a `routes.json` written before `allowBoost` existed keeps
    /// loading — the synthesized decoder would throw `keyNotFound` on the missing
    /// key and that would wipe every route. Declared in an extension so the struct
    /// keeps its synthesized memberwise initializer.
    ///
    /// Migration: a legacy route saved above 100% predates the boost checkbox, so
    /// honor its prior intent by enabling boost rather than silently clamping it.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        appBundleID = try c.decodeIfPresent(String.self, forKey: .appBundleID)
        appName     = try c.decodeIfPresent(String.self, forKey: .appName)
        lookupKey   = try c.decodeIfPresent(String.self, forKey: .lookupKey)
        deviceUID   = try c.decodeIfPresent(String.self, forKey: .deviceUID) ?? ""
        deviceName  = try c.decodeIfPresent(String.self, forKey: .deviceName)
        secondaryDeviceUID  = try c.decodeIfPresent(String.self, forKey: .secondaryDeviceUID)
        secondaryDeviceName = try c.decodeIfPresent(String.self, forKey: .secondaryDeviceName)
        volume      = try c.decodeIfPresent(Float.self, forKey: .volume) ?? 1.0
        allowBoost  = try c.decodeIfPresent(Bool.self, forKey: .allowBoost) ?? (volume > 1.0)
        muted       = try c.decodeIfPresent(Bool.self, forKey: .muted) ?? false
        balance     = try c.decodeIfPresent(Float.self, forKey: .balance) ?? 0
        eqEnabled   = try c.decodeIfPresent(Bool.self, forKey: .eqEnabled) ?? false
        eqLow       = try c.decodeIfPresent(Float.self, forKey: .eqLow) ?? 0
        eqMid       = try c.decodeIfPresent(Float.self, forKey: .eqMid) ?? 0
        eqHigh      = try c.decodeIfPresent(Float.self, forKey: .eqHigh) ?? 0
    }
}

struct AudioRouterConfig: Codable {
    var routes: [RouteConfig] = []
    var lastUpdated: Date = Date()

    static let configURL: URL = {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = ProcessInfo.processInfo.environment["AUDIO_ROUTER_SUPPORT_DIR"].map {
            URL(fileURLWithPath: $0, isDirectory: true)
        } ?? appSupport.appendingPathComponent("audio-router", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("routes.json")
    }()

    static func load() -> AudioRouterConfig {
        guard let data = try? Data(contentsOf: configURL),
              let config = try? JSONDecoder().decode(AudioRouterConfig.self, from: data) else {
            return AudioRouterConfig()
        }
        return config
    }

    func save() {
        var copy = self
        copy.lastUpdated = Date()
        if let data = try? JSONEncoder().encode(copy) {
            try? data.write(to: Self.configURL, options: .atomic)
        }
    }

    mutating func addOrUpdate(route: RouteConfig) {
        if let idx = routes.firstIndex(where: { $0.appBundleID == route.appBundleID && route.appBundleID != nil }) {
            routes[idx] = route
        } else if let idx = routes.firstIndex(where: { $0.appName?.lowercased() == route.appName?.lowercased() }) {
            routes[idx] = route
        } else {
            routes.append(route)
        }
    }

    mutating func remove(forAppIdentifier identifier: String) {
        let lower = identifier.lowercased()
        routes.removeAll { r in
            (r.appBundleID?.lowercased().contains(lower) ?? false) ||
            (r.appName?.lowercased().contains(lower) ?? false)
        }
    }
}
