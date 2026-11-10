import Foundation

enum ListeningAudioProviderID: String, Codable, CaseIterable, Identifiable, Sendable {
    case apple, d1Omni = "d1-omni-2b"
    var id: String { rawValue }
    var title: String { self == .apple ? "Apple Sound Analysis" : "Local d1-Omni-2B" }
}

enum ListeningDecisionProviderID: String, Codable, CaseIterable, Identifiable, Sendable {
    case rules, d1 = "d1-2b", joey = "joey-1", clef = "clef-flash"
    var id: String { rawValue }
    var title: String { switch self {
        case .rules: "Built-in rules"
        case .d1: "Local d1-2B"
        case .joey: "Local joey-1"
        case .clef: "Local Clef-flash"
    } }
}

struct ListeningProviderSettings: Codable, Equatable, Sendable {
    var audio: ListeningAudioProviderID = .apple
    var decision: ListeningDecisionProviderID = .rules
    var endpoint = "http://127.0.0.1:8766"
    var windowSeconds = 2.0
    init() {}
    private enum CodingKeys: String, CodingKey { case audio, decision, endpoint, windowSeconds }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        audio = ListeningAudioProviderID(rawValue: try c.decodeIfPresent(String.self, forKey: .audio) ?? "") ?? .apple
        decision = ListeningDecisionProviderID(rawValue: try c.decodeIfPresent(String.self, forKey: .decision) ?? "") ?? .rules
        endpoint = try c.decodeIfPresent(String.self, forKey: .endpoint) ?? "http://127.0.0.1:8766"
        windowSeconds = min(4, max(0.5, try c.decodeIfPresent(Double.self, forKey: .windowSeconds) ?? 2))
    }
}

/// PCM is copied before entering a provider. Implementations must bound queued work.
protocol ListeningAudioProvider: AnyObject, Sendable {
    func submit(stereo: [Float], sampleRate: Double, observedAt: Date)
    func stop()
}

struct ListeningAudioResult: Codable, Equatable, Sendable {
    var provider: String
    var kind: ListeningKind
    var score: Double
    var label: String
    var observedAt: Date
    var inferenceMilliseconds: Double
    func isUsable(at now: Date) -> Bool {
        score.isFinite && (0...1).contains(score) && inferenceMilliseconds.isFinite
            && inferenceMilliseconds >= 0 && now.timeIntervalSince(observedAt) >= -1
            && now.timeIntervalSince(observedAt) <= 5
    }
}

/// This value-only contract can be consumed by any platform backend or local model.
struct ListeningDecisionContext: Codable, Equatable, Sendable {
    var sourceID: String
    var sourceName: String
    var purpose: SourcePurpose
    var inputActive: Bool
    var audioKind: ListeningKind
    var audioScore: Double
    var evidenceStable: Bool
    var callActive: Bool
    var manualHold: Bool
    var recording: Bool
    var profileName: String
    var musicRole: OutputRole
    var speechRole: OutputRole
    var currentOutputUID: String?
    var outputs: [OutputPreference]
    var rememberedUID: String?
    var automaticSavedChoices: Bool
    var suggestionScore: Double
    var automaticScore: Double

    func baseline(at now: Date = Date()) -> ListeningDecision {
        var c = ListeningConfiguration()
        c.devices = outputs
        c.profiles = [ListeningProfile(id: "benchmark", name: profileName, musicOutput: musicRole, speechOutput: speechRole)]
        c.activeProfileID = "benchmark"
        c.automaticSavedChoices = automaticSavedChoices
        c.suggestionScore = suggestionScore; c.automaticScore = automaticScore
        if let rememberedUID {
            c.rules = [RememberedOutput(sourceID: sourceID, sourceName: sourceName, kind: audioKind,
                profileID: "benchmark", deviceUID: rememberedUID, deviceName: rememberedUID)]
        }
        let source = ListeningSource(id: sourceID, name: sourceName, purpose: purpose,
                                     runningInput: inputActive, runningOutput: true)
        let evidence = ListeningEvidence(kind: audioKind, score: audioScore,
            since: evidenceStable ? now.addingTimeInterval(-30) : now, updated: now, label: audioKind.rawValue)
        var decision = ListeningPolicy.decide(source: source, evidence: evidence, config: c,
            available: Set(outputs.map(\.id)), current: currentOutputUID, held: manualHold,
            onCall: callActive, now: now)
        if recording { decision.action = .keep; decision.reason = "Recording is active; keep its output stable." }
        return decision
    }

    /// Stable bytes also serve as the revision for rejecting stale asynchronous advice.
    var fingerprint: Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(self)) ?? Data()
    }
}

struct ListeningProviderAdvice: Codable, Equatable, Sendable {
    enum Action: String, Codable, Sendable { case keep, suggest, move, callCandidate = "call_candidate" }
    var provider: String
    var action: Action
    var targetUID: String?
    var confidence: Double
    var inferenceMilliseconds: Double
    var observedAt: Date
    var reason: String
    var policyRejection: String? = nil

    func validateObservation(at now: Date = Date()) throws {
        guard confidence.isFinite, (0...1).contains(confidence), inferenceMilliseconds.isFinite,
              inferenceMilliseconds >= 0, (-1...5).contains(now.timeIntervalSince(observedAt)) else {
            throw ControlError("The provider returned stale or invalid advice.")
        }
    }

    func validate(for context: ListeningDecisionContext, at now: Date = Date()) throws {
        try validateObservation(at: now)
        if let targetUID, targetUID != context.currentOutputUID {
            guard context.outputs.contains(where: { $0.id == targetUID && $0.approved
                && $0.role != .excluded && $0.role != .unassigned }) else {
                throw ControlError("The provider selected an unavailable or unapproved output.")
            }
        }
        // Advice never overrides these invariants, even in shadow comparisons.
        if context.manualHold || context.recording || context.callActive || context.purpose == .ignore {
            guard action == .keep else { throw ControlError("The provider proposed changing an output held by policy.") }
        }
        switch action {
        case .keep:
            guard targetUID == nil || targetUID == context.currentOutputUID else {
                throw ControlError("Keeping an output cannot select a different device.")
            }
        case .suggest, .move:
            guard let targetUID, targetUID != context.currentOutputUID,
                  context.outputs.contains(where: { $0.id == targetUID && $0.approved
                      && $0.role != .excluded && $0.role != .unassigned }),
                  context.evidenceStable,
                  !(context.inputActive && context.purpose == .mixed),
                  context.purpose != .calls, context.audioKind != .unknown, context.audioKind != .mixed else {
                throw ControlError("This recommendation conflicts with your output preferences or audio activity.")
            }
            guard context.audioScore >= context.suggestionScore else {
                throw ControlError("The audio score is below your suggestion threshold.")
            }
            guard confidence >= context.suggestionScore else {
                throw ControlError("The model score is below your suggestion threshold.")
            }
        case .callCandidate:
            guard context.purpose == .mixed, context.inputActive, targetUID == nil else {
                throw ControlError("A call question requires input activity from a mixed-use app and cannot move audio.")
            }
        }
        if action == .move {
            guard context.automaticSavedChoices, targetUID == context.rememberedUID,
                  targetUID != nil else {
                throw ControlError("Automatic movement is not authorized by a matching remembered choice.")
            }
            guard confidence >= context.automaticScore else {
                throw ControlError("The model score is below your automatic threshold.")
            }
            guard context.audioScore >= context.automaticScore else {
                throw ControlError("Automatic movement requires audio evidence above your threshold.")
            }
        }
    }
}

protocol ListeningDecisionProvider: Sendable {
    func advise(_ context: ListeningDecisionContext, observedAt: Date) async throws -> ListeningProviderAdvice
}

struct ListeningRulesProvider: ListeningDecisionProvider {
    func advise(_ context: ListeningDecisionContext, observedAt: Date) async throws -> ListeningProviderAdvice {
        let d = context.baseline(at: observedAt)
        let action: ListeningProviderAdvice.Action = switch d.action {
            case .keep: .keep
            case .suggest: .suggest
            case .automatic: .move
            case .callCandidate: .callCandidate
        }
        return ListeningProviderAdvice(provider: "rules", action: action,
            targetUID: d.action == .keep ? context.currentOutputUID : d.targetUID,
            confidence: 1, inferenceMilliseconds: 0, observedAt: observedAt, reason: d.reason)
    }
}

enum ListeningProviderFactory {
    static func audio(settings: ListeningProviderSettings,
                      result: @escaping @Sendable (ListeningAudioResult) -> Void,
                      failure: @escaping @Sendable (String) -> Void) throws -> any ListeningAudioProvider {
        switch settings.audio {
        case .apple: ListeningAnalyzer(windowSeconds: settings.windowSeconds, callback: result, failure: failure)
        case .d1Omni: try LocalListeningAudioProvider(settings: settings, result: result, failure: failure)
        }
    }
    static func decision(settings: ListeningProviderSettings) throws -> any ListeningDecisionProvider {
        if settings.decision == .rules { return ListeningRulesProvider() }
        return try LocalListeningDecisionProvider(settings: settings)
    }
}
