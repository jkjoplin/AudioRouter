import Foundation

enum OutputRole: String, Codable, CaseIterable, Identifiable, Sendable {
    case unassigned, speakers, headphones, builtIn, display, interface, excluded
    var id: String { rawValue }
    var title: String {
        switch self {
        case .unassigned: "Identify this output"
        case .speakers: "Music speakers"
        case .headphones: "Headphones"
        case .builtIn: "Built-in speakers"
        case .display: "Display speakers"
        case .interface: "Audio interface"
        case .excluded: "Exclude from automation"
        }
    }
}

struct OutputPreference: Codable, Equatable, Identifiable, Sendable {
    var id: String // Core Audio UID; never the ephemeral AudioObjectID or display name.
    var name: String
    var role: OutputRole = .unassigned
    var approved = false
    var priority = 0
}

enum ListeningKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case unknown, music, speech, mixed
    var id: String { rawValue }
    var title: String { switch self {
        case .unknown: "Listening…"
        case .music: "Music"
        case .speech: "Spoken audio"
        case .mixed: "Mixed audio"
    } }
}

enum SourcePurpose: String, Codable, CaseIterable, Identifiable, Sendable {
    case music, calls, mixed, ignore
    var id: String { rawValue }
    var title: String { switch self {
        case .music: "Music / media"
        case .calls: "Calls"
        case .mixed: "Decide from activity"
        case .ignore: "Leave alone"
    } }
}

struct ListeningProfile: Codable, Equatable, Identifiable, Sendable {
    var id = UUID().uuidString
    var name = "New profile"
    var musicOutput: OutputRole = .speakers
    var speechOutput: OutputRole = .builtIn
    var callOutput: OutputRole = .headphones
    var callFallback: OutputRole = .builtIn
    static let desk = ListeningProfile(id: "desk", name: "Desk")
}

struct RememberedOutput: Codable, Equatable, Identifiable, Sendable {
    var id = UUID().uuidString
    var sourceID: String
    var sourceName: String
    var kind: ListeningKind
    var profileID: String
    var deviceUID: String
    var deviceName: String
}

/// A separate, versioned document. Existing route snapshots and hotkeys are untouched.
struct ListeningConfiguration: Codable, Equatable, Sendable {
    var version = 1
    var enabled = false
    var analyzeAudio = true
    var automaticSavedChoices = false
    var manageCalls = true
    var automaticScore = 0.9
    var suggestionScore = 0.6
    var stableSeconds = 3.0
    var activeProfileID = "desk"
    var profiles: [ListeningProfile] = [.desk]
    var devices: [OutputPreference] = []
    var purposes: [String: SourcePurpose] = [:]
    var trustedVoiceSources: Set<String> = []
    var rules: [RememberedOutput] = []
    var providers = ListeningProviderSettings()
    var profile: ListeningProfile { profiles.first { $0.id == activeProfileID } ?? .desk }

    init() {}
    enum CodingKeys: String, CodingKey {
        case version, enabled, analyzeAudio, automaticSavedChoices, manageCalls, automaticScore,
             suggestionScore, stableSeconds, activeProfileID, profiles, devices, purposes,
             trustedVoiceSources, rules, providers
    }
    init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        guard version == 1 else { throw DecodingError.dataCorruptedError(forKey: .version, in: c,
            debugDescription: "This listening configuration was created by a newer app.") }
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        analyzeAudio = try c.decodeIfPresent(Bool.self, forKey: .analyzeAudio) ?? true
        automaticSavedChoices = try c.decodeIfPresent(Bool.self, forKey: .automaticSavedChoices) ?? false
        manageCalls = try c.decodeIfPresent(Bool.self, forKey: .manageCalls) ?? true
        automaticScore = min(0.99, max(0.7, try c.decodeIfPresent(Double.self, forKey: .automaticScore) ?? 0.9))
        suggestionScore = min(automaticScore, max(0.4, try c.decodeIfPresent(Double.self, forKey: .suggestionScore) ?? 0.6))
        stableSeconds = min(15, max(3, try c.decodeIfPresent(Double.self, forKey: .stableSeconds) ?? 3))
        activeProfileID = try c.decodeIfPresent(String.self, forKey: .activeProfileID) ?? "desk"
        profiles = try c.decodeIfPresent([ListeningProfile].self, forKey: .profiles) ?? [.desk]
        devices = try c.decodeIfPresent([OutputPreference].self, forKey: .devices) ?? []
        purposes = try c.decodeIfPresent([String: SourcePurpose].self, forKey: .purposes) ?? [:]
        trustedVoiceSources = try c.decodeIfPresent(Set<String>.self, forKey: .trustedVoiceSources) ?? []
        rules = try c.decodeIfPresent([RememberedOutput].self, forKey: .rules) ?? []
        providers = try c.decodeIfPresent(ListeningProviderSettings.self, forKey: .providers) ?? .init()
    }

    mutating func remember(source: ListeningSource, kind: ListeningKind, device: OutputPreference) {
        rules.removeAll { $0.sourceID == source.id && $0.kind == kind && $0.profileID == activeProfileID }
        rules.append(RememberedOutput(sourceID: source.id, sourceName: source.name, kind: kind,
                                      profileID: activeProfileID, deviceUID: device.id, deviceName: device.name))
    }
}

enum ListeningConfigFile {
    static var url: URL {
        AudioRouterConfig.configURL.deletingLastPathComponent().appendingPathComponent("listening.json")
    }
    static func load(from url: URL = url) throws -> ListeningConfiguration {
        guard FileManager.default.fileExists(atPath: url.path) else { return .init() }
        return try JSONDecoder().decode(ListeningConfiguration.self, from: Data(contentsOf: url))
    }
    static func save(_ config: ListeningConfiguration, to url: URL = url) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(config).write(to: url, options: .atomic)
    }
}

struct ListeningSource: Identifiable, Equatable, Sendable {
    var id: String
    var name: String
    var purpose: SourcePurpose
    var runningInput = false
    var runningOutput = false
    var processObjects: [UInt32] = []
    var processIDs: [Int32] = []
}

enum ListeningAppCatalog {
    static func isRouter(_ id: String) -> Bool {
        ["com.jkjoplin.audio-router", "com.example.audio-router", "com.local.audio-router"].contains {
            id.lowercased() == $0 || id.lowercased().hasPrefix($0 + ".")
        }
    }
    static func purpose(id: String, name: String) -> SourcePurpose {
        let id = id.lowercased()
        if ["com.apple.music", "com.spotify.client", "rocks.spotifast.spotifast", "org.videolan.vlc"]
            .contains(id) { return .music }
        if id.hasPrefix("com.apple.safari.webapp."),
           ["youtube", "yt music", "youtube music"].contains(name.lowercased()) { return .music }
        if ["com.gather.gatherv2", "com.hnc.discord", "us.zoom.xos", "cisco-systems.spark",
            "com.cisco.webexmeetingsapp", "com.webex.meetingmanager", "com.tinyspeck.slackmacgap",
            "com.microsoft.teams2", "com.microsoft.teams", "com.apple.facetime"].contains(where: {
                id == $0 || id.hasPrefix($0 + ".")
            }) { return .calls }
        // Browsers and agent apps stay mixed: merely opening one is never a call signal.
        return .mixed
    }
}

struct ListeningEvidence: Equatable, Sendable {
    var kind: ListeningKind
    var score: Double
    var since: Date
    var updated: Date
    var label: String
    func isFresh(at date: Date) -> Bool { date.timeIntervalSince(updated) <= 5 }
    static func updating(_ previous: ListeningEvidence?, kind: ListeningKind, score: Double,
                         label: String, config: ListeningConfiguration, now: Date) -> ListeningEvidence {
        func band(_ value: Double) -> Int {
            value >= config.automaticScore ? 2 : value >= config.suggestionScore ? 1 : 0
        }
        let stable = previous.map { $0.kind == kind && $0.isFresh(at: now) && band($0.score) == band(score) } ?? false
        return ListeningEvidence(kind: kind, score: score, since: stable ? previous!.since : now,
                                 updated: now, label: label)
    }
    static func categorize(_ scores: [(String, Double)]) -> (ListeningKind, Double) {
        let music = scores.filter { $0.0.contains("music") || $0.0.contains("singing") }.map(\.1).max() ?? 0
        let speech = scores.filter { $0.0.contains("speech") || $0.0.contains("conversation")
            || $0.0.contains("talking") || $0.0.contains("narration") }.map(\.1).max() ?? 0
        if music >= 0.4 && speech >= 0.4 { return (.mixed, max(music, speech)) }
        if max(music, speech) < 0.4 { return (.unknown, max(music, speech)) }
        return music > speech ? (.music, music) : (.speech, speech)
    }
}

struct ListeningDecision: Identifiable, Equatable, Sendable {
    enum Action: String, Sendable { case keep, suggest, automatic, callCandidate }
    var id: String { sourceID }
    var sourceID: String
    var sourceName: String
    var kind: ListeningKind
    var score: Double
    var targetUID: String?
    var action: Action
    var reason: String
    var isPreview = false
}

/// Pure decision functions: no device writes, model calls, persistence, or timers.
enum ListeningPolicy {
    static func shouldReleaseHold(source: ListeningSource?, lastSeen: Date?, lastAudible: Date?,
                                  hasAnalysis: Bool, now: Date) -> Bool {
        if source?.runningInput == true { return false }
        if source == nil { return now.timeIntervalSince(lastSeen ?? now) > 20 }
        return hasAnalysis && now.timeIntervalSince(lastAudible ?? now) > 20
    }
    static func preferred(role: OutputRole, devices: [OutputPreference], available: Set<String>,
                          current: String?) -> OutputPreference? {
        guard role != .unassigned && role != .excluded else { return nil }
        return devices.filter { $0.approved && $0.role == role && available.contains($0.id) }.sorted {
            if $0.priority != $1.priority { return $0.priority < $1.priority }
            if ($0.id == current) != ($1.id == current) { return $0.id == current }
            return $0.id < $1.id
        }.first
    }

    static func decide(source: ListeningSource, evidence: ListeningEvidence?, config: ListeningConfiguration,
                       available: Set<String>, current: String?, held: Bool, onCall: Bool,
                       now: Date) -> ListeningDecision {
        var d = ListeningDecision(sourceID: source.id, sourceName: source.name, kind: .unknown,
                                  score: 0, action: .keep, reason: "Waiting for stable audio.")
        guard source.purpose != .ignore else { d.reason = "You asked to leave this app alone."; return d }
        guard !held else { d.reason = "Your manual choice holds for this playback."; return d }
        guard !onCall else { d.reason = "Call priority is holding the mix."; return d }
        if source.runningInput, source.purpose == .mixed {
            d.action = .callCandidate
            d.reason = "This app has active audio input. Treat it as a call? Input activity alone is not proof."
            return d
        }
        guard source.purpose != .calls else { d.reason = "Call output follows the call policy."; return d }
        if let e = evidence, e.isFresh(at: now) {
            d.kind = e.kind; d.score = e.score
            guard e.kind != .mixed, e.kind != .unknown else {
                d.reason = "Mixed or unidentified audio; keep the current output."; return d
            }
            guard e.score >= config.suggestionScore, now.timeIntervalSince(e.since) >= config.stableSeconds else {
                d.reason = "The audio classification is still uncertain or changing."; return d
            }
        } else if source.purpose == .music {
            d.kind = .music; d.score = 1 // Explicit app purpose, not classifier confidence.
        } else { return d }
        let rule = config.rules.last { $0.sourceID == source.id && $0.kind == d.kind && $0.profileID == config.activeProfileID }
        let target: OutputPreference?
        if let rule {
            target = config.devices.first { $0.id == rule.deviceUID && $0.approved
                && $0.role != .excluded && $0.role != .unassigned && available.contains($0.id) }
            if target == nil { d.reason = "Your remembered output is unavailable or excluded. Keep the current output."; return d }
        } else {
            target = preferred(role: d.kind == .music ? config.profile.musicOutput : config.profile.speechOutput,
                               devices: config.devices, available: available, current: current)
        }
        guard let target else { d.reason = "No approved output fits this profile. Identify outputs in Devices."; return d }
        d.targetUID = target.id
        guard target.id != current else { d.reason = "Already on the preferred output."; return d }
        d.action = rule != nil && config.automaticSavedChoices && d.score >= config.automaticScore ? .automatic : .suggest
        d.reason = rule != nil ? "Your saved app + audio type + profile choice matches." : "A profile preference fits. Review this first choice."
        return d
    }
}

/// Input activity may persist during mute. Never use voice amplitude to end a call.
struct ListeningCallState {
    private(set) var active = false
    private var candidateSince: Date?
    private var lastPositive: Date?
    mutating func update(confirmed: Bool, likely: Bool, now: Date) -> Bool {
        if confirmed { active = true; lastPositive = now; candidateSince = nil }
        else if likely {
            candidateSince = candidateSince ?? now
            if now.timeIntervalSince(candidateSince!) >= 2 { active = true; lastPositive = now }
        } else {
            candidateSince = nil
            if active, let lastPositive, now.timeIntervalSince(lastPositive) >= 12 { active = false }
        }
        return active
    }
}

/// Restores only a system-output change this call session still owns. A change made
/// while the old device is present is treated as a user override, including when the
/// call initially needed no output write. Unplugging a device permits fallback again.
struct ListeningOutputLease {
    let original: String?
    private(set) var expected: String?
    private(set) var lastWritten: String?
    private(set) var overridden = false
    init(current: String?) { original = current; expected = current }
    mutating func observe(current: String?, available: Set<String>) {
        if let expected, current != expected {
            overridden = available.contains(expected)
        }
        expected = current
    }
    mutating func wrote(_ uid: String) { expected = uid; lastWritten = uid }
    func restoreTarget(current: String?, available: Set<String>) -> String? {
        guard !overridden, let lastWritten, current == lastWritten,
              let original, available.contains(original) else { return nil }
        return original
    }
}
