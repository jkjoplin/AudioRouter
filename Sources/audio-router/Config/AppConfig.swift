import Foundation
import os

/// Versioned, persisted application configuration: the per-app routes plus the
/// volume-key hotkey bindings. Stored in the same `routes.json` the prototype used,
/// with a legacy fallback so an existing install keeps its routes.
///
/// This is the single on-disk shape. `AudioRouterConfig` (in RouteConfig.swift) is
/// retained only as the legacy decoder for that fallback path.
struct AppConfig: Codable {
    private static let logger = Logger(subsystem: "audio-router", category: "AppConfig")

    var version: Int = 1
    var routes: [RouteConfig] = []
    var hotkeyBindings: [HotkeyBinding] = []
    var lastUpdated: Date = .distantPast
    /// Named snapshots of the full route set ("work", "meeting", "night"), keyed by the
    /// user-facing name (whitespace-trimmed, case preserved). Lookups normalize case so
    /// "Work" and "work" are the same profile. Optional/lenient so older files decode and
    /// installs without profiles keep an absent key rather than an empty object.
    var profiles: [String: [RouteConfig]]? = nil
    /// Advisory label naming the last-applied profile — purely informational. The routes
    /// themselves are the source of truth; any manual route change clears this back to nil
    /// (the live set no longer matches the named snapshot). Optional/lenient.
    var activeProfile: String? = nil

    init(version: Int = 1, routes: [RouteConfig] = [], hotkeyBindings: [HotkeyBinding] = [],
         lastUpdated: Date = .distantPast, profiles: [String: [RouteConfig]]? = nil,
         activeProfile: String? = nil) {
        self.version = version
        self.routes = routes
        self.hotkeyBindings = hotkeyBindings
        self.lastUpdated = lastUpdated
        self.profiles = profiles
        self.activeProfile = activeProfile
    }

    // Lenient decode: missing keys fall back to defaults so the format can gain
    // fields over time (and legacy files decode directly) without losing data.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        routes = try c.decodeIfPresent([RouteConfig].self, forKey: .routes) ?? []
        hotkeyBindings = try c.decodeIfPresent([HotkeyBinding].self, forKey: .hotkeyBindings) ?? []
        lastUpdated = try c.decodeIfPresent(Date.self, forKey: .lastUpdated) ?? .distantPast
        profiles = try c.decodeIfPresent([String: [RouteConfig]].self, forKey: .profiles)
        activeProfile = try c.decodeIfPresent(String.self, forKey: .activeProfile)
    }

    static var url: URL { AudioRouterConfig.configURL }

    static func load() -> AppConfig {
        if let data = try? Data(contentsOf: url),
           let cfg = try? JSONDecoder().decode(AppConfig.self, from: data) {
            return cfg
        }
        // Legacy fallback: the old file was { routes, lastUpdated } with no version
        // or hotkeyBindings. Decode it so existing routes survive the upgrade.
        let legacy = AudioRouterConfig.load()
        return AppConfig(version: 1, routes: legacy.routes, hotkeyBindings: [])
    }

    func save() {
        var copy = self
        copy.lastUpdated = Date()
        if let data = try? JSONEncoder().encode(copy) {
            try? data.write(to: Self.url, options: .atomic)
        }
    }

    /// Read-modify-write only the routes, preserving on-disk hotkey bindings.
    /// (Routes and bindings are edited by different owners; this prevents one from
    /// clobbering the other when both persist to the same file.)
    static func updatingRoutes(_ routes: [RouteConfig]) {
        var current = load()
        current.routes = routes
        current.save()
    }

    /// Read-modify-write only the hotkey bindings, preserving on-disk routes.
    static func updatingBindings(_ bindings: [HotkeyBinding]) {
        var current = load()
        current.hotkeyBindings = bindings
        current.save()
    }

    /// Read-modify-write only the profiles (and the active-profile label), preserving
    /// on-disk routes and bindings. Profiles have a different owner than routes/bindings,
    /// so this sibling of `updatingRoutes`/`updatingBindings` keeps a profile write from
    /// clobbering a route or binding written by the other owner. The closure mutates a
    /// freshly-loaded copy so it always sees current on-disk state.
    static func updatingProfiles(_ mutate: (inout AppConfig) -> Void) {
        var current = load()
        mutate(&current)
        current.save()
    }

    // MARK: - Profiles (named route-set snapshots)

    /// Trim surrounding whitespace and reject an empty name. Returns the trimmed name, or
    /// nil if nothing is left — the single validation point for every profile operation.
    static func normalizeProfileName(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Saved profile names, sorted case-insensitively for a stable UI/CLI listing.
    var profileNames: [String] {
        (profiles ?? [:]).keys.sorted { $0.lowercased() < $1.lowercased() }
    }

    /// The routes stored under a profile, matched case-insensitively. Nil if the name is
    /// empty or no such profile exists.
    func profile(named raw: String) -> [RouteConfig]? {
        guard let name = Self.normalizeProfileName(raw), let dict = profiles else { return nil }
        if let exact = dict[name] { return exact }
        return dict.first { $0.key.lowercased() == name.lowercased() }?.value
    }

    /// The stored (case-preserved) key for a profile matched case-insensitively — so the
    /// active-profile label can echo the name as it was saved, not as it was typed.
    func profileKey(named raw: String) -> String? {
        guard let name = Self.normalizeProfileName(raw), let dict = profiles else { return nil }
        if dict[name] != nil { return name }
        return dict.keys.first { $0.lowercased() == name.lowercased() }
    }

    /// Snapshot the *current* routes under `name` (overwriting an existing profile of the
    /// same name, case-insensitively — so "Work" and "work" can't both exist). Pass
    /// `routes:` to store a caller-adjusted set (e.g. live values overlaid on the persisted
    /// rows). Returns the trimmed name that was stored, or nil if the name was empty.
    @discardableResult
    mutating func saveProfile(named raw: String, routes snapshot: [RouteConfig]? = nil) -> String? {
        guard let name = Self.normalizeProfileName(raw) else { return nil }
        var dict = profiles ?? [:]
        for key in dict.keys where key.lowercased() == name.lowercased() { dict[key] = nil }
        dict[name] = snapshot ?? routes
        profiles = dict
        return name
    }

    /// Rename a profile from `oldRaw` to `newRaw` (both trimmed; the source matched
    /// case-insensitively). Unlike `saveProfile` (an explicit overwrite), a rename **refuses**
    /// to collide with a *different* existing profile — that would silently destroy the other
    /// snapshot — and returns nil instead. A pure case change of the same profile ("Work" →
    /// "work") is allowed. If the renamed profile was the active one, the advisory label
    /// **follows** it to the new name (active status is retained, not cleared — the live routes
    /// still match the same snapshot, only its name changed). Returns the stored new name, or
    /// nil if either name is empty, no profile matches `oldRaw`, or the new name collides.
    @discardableResult
    mutating func renameProfile(from oldRaw: String, to newRaw: String) -> String? {
        guard let oldName = Self.normalizeProfileName(oldRaw), let newName = Self.normalizeProfileName(newRaw) else {
            Self.logger.notice("Profile rename refused: empty name (from \"\(oldRaw, privacy: .public)\" to \"\(newRaw, privacy: .public)\")")
            return nil
        }
        guard var dict = profiles,
              let sourceKey = dict.keys.first(where: { $0.lowercased() == oldName.lowercased() })
        else {
            Self.logger.notice("Profile rename refused: no profile named \"\(oldName, privacy: .public)\"")
            return nil
        }
        // Reject a clash with a *different* profile; a case-only change of the source is fine.
        if let clash = dict.keys.first(where: { $0.lowercased() == newName.lowercased() }),
           clash.lowercased() != sourceKey.lowercased() {
            Self.logger.notice("Profile rename refused: \"\(newName, privacy: .public)\" already in use (renaming \"\(oldName, privacy: .public)\")")
            return nil
        }
        let snapshot = dict[sourceKey]
        dict[sourceKey] = nil
        dict[newName] = snapshot
        profiles = dict
        if let active = activeProfile, active.lowercased() == oldName.lowercased() {
            activeProfile = newName
        }
        return newName
    }

    /// Delete a profile by name (case-insensitive). Also clears the active-profile label if
    /// it named the deleted profile, so status stays honest. Returns whether one was removed.
    @discardableResult
    mutating func deleteProfile(named raw: String) -> Bool {
        guard let name = Self.normalizeProfileName(raw), var dict = profiles else { return false }
        var removed = false
        for key in dict.keys where key.lowercased() == name.lowercased() { dict[key] = nil; removed = true }
        profiles = dict.isEmpty ? nil : dict
        if let active = activeProfile, active.lowercased() == name.lowercased() { activeProfile = nil }
        return removed
    }

    // MARK: - Route mutations (mirrors the old AudioRouterConfig helpers)

    mutating func addOrUpdate(route: RouteConfig) {
        if let idx = routes.firstIndex(where: { $0.appBundleID == route.appBundleID && route.appBundleID != nil }) {
            routes[idx] = route
        } else if let idx = routes.firstIndex(where: { $0.appName?.lowercased() == route.appName?.lowercased() && route.appName != nil }) {
            routes[idx] = route
        } else {
            routes.append(route)
        }
    }

    mutating func removeRoute(forAppIdentifier identifier: String) {
        let lower = identifier.lowercased()
        // Exact match on the stable lookup key, bundle ID, or name wins; substring
        // is only a fallback for free-text CLI names, so "safari" can't take
        // "Safari Technology Preview" down with it.
        let isExact: (RouteConfig) -> Bool = { r in
            r.lookupKey?.lowercased() == lower ||
            r.appBundleID?.lowercased() == lower ||
            r.appName?.lowercased() == lower
        }
        if routes.contains(where: isExact) {
            routes.removeAll(where: isExact)
            return
        }
        routes.removeAll { r in
            (r.appBundleID?.lowercased().contains(lower) ?? false) ||
            (r.appName?.lowercased().contains(lower) ?? false)
        }
    }

    // MARK: - Hotkey binding mutations

    mutating func addOrUpdateBinding(_ binding: HotkeyBinding) {
        if let idx = hotkeyBindings.firstIndex(where: { $0.id == binding.id }) {
            hotkeyBindings[idx] = binding
        } else if let idx = hotkeyBindings.firstIndex(where: { $0.modifier == binding.modifier }) {
            // One device per modifier: replace the existing mapping for that key.
            hotkeyBindings[idx] = binding
        } else {
            hotkeyBindings.append(binding)
        }
    }

    mutating func removeBinding(_ id: UUID) {
        hotkeyBindings.removeAll { $0.id == id }
    }
}
