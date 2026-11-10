import Foundation
import Observation
import AppKit

@MainActor
@Observable
final class ListeningAssistant {
    private(set) var configuration = ListeningConfiguration()
    private(set) var sources: [ListeningSource] = []
    private(set) var evidence: [String: ListeningEvidence] = [:]
    private(set) var decisions: [ListeningDecision] = []
    private(set) var history: [String] = []
    private(set) var error: String?
    private(set) var onCall = false
    private(set) var callDetail = "No conversation detected"
    private(set) var pending: ListeningDecision?
    private(set) var canUndo = false
    private(set) var testingOutputUID: String?
    private(set) var providerAudioResults: [String: ListeningAudioResult] = [:]
    private(set) var providerAdvice: [String: ListeningProviderAdvice] = [:]
    private(set) var providerStatus: [String: String] = [:]
    var manualCall = false
    @ObservationIgnored private weak var store: AppStore?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var callState = ListeningCallState()
    @ObservationIgnored private var callSources: Set<String> = []
    @ObservationIgnored private var held: Set<String> = []
    @ObservationIgnored private var lastAudible: [String: Date] = [:]
    @ObservationIgnored private var lastSeenActive: [String: Date] = [:]
    @ObservationIgnored private var readySince: [String: Date] = [:]
    @ObservationIgnored private var analyzers: [String: any ListeningAudioProvider] = [:]
    @ObservationIgnored private var analyzerTokens: [String: UUID] = [:]
    @ObservationIgnored private var analyzerEngines: [String: ObjectIdentifier] = [:]
    @ObservationIgnored private var observers: [String: RouteEngine] = [:]
    @ObservationIgnored private var observedProcesses: [String: Set<UInt32>] = [:]
    @ObservationIgnored private var failedAnalysis: [String: Date] = [:]
    @ObservationIgnored private var failedObservation: [String: Date] = [:]
    @ObservationIgnored private var paused: [String: Int] = [:]
    @ObservationIgnored private var pauseAttempted: Set<String> = []
    @ObservationIgnored private var failedSilencing: [String: Date] = [:]
    @ObservationIgnored private var failedCallOutput: (uid: String, date: Date)?
    @ObservationIgnored private var temporaryMediaRoutes: [String: Int] = [:]
    @ObservationIgnored private var outputLease: ListeningOutputLease?
    @ObservationIgnored private var callOverrideUID: String?
    @ObservationIgnored private var confirmedSessionSource: String?
    @ObservationIgnored private var lastRevision = 0
    @ObservationIgnored private var pendingSince: Date?
    @ObservationIgnored private var unreadableConfig = false
    @ObservationIgnored private var undo: (source: String, snapshot: RouteConfig?, revision: Int)?
    @ObservationIgnored private let panel = ListeningSuggestionPanel()
    @ObservationIgnored private let audition = OutputAudition()
    @ObservationIgnored private var auditionToken = UUID()
    @ObservationIgnored private var adviceTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var adviceContexts: [String: Data] = [:]
    @ObservationIgnored private var adviceAttempted: [String: Date] = [:]

    init(store: AppStore) {
        self.store = store
        do { configuration = try ListeningConfigFile.load() }
        catch { self.error = "Listening settings couldn't be loaded: \(error.localizedDescription)"; unreadableConfig = true }
    }

    func start() {
        refresh()
        guard configuration.enabled, timer == nil else { return }
        lastRevision = store?.router.manualRevision ?? 0
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        tick()
    }

    func update(_ body: (inout ListeningConfiguration) -> Void) {
        guard !unreadableConfig else { error = "The settings file is unreadable. Show it in Finder and repair or move it before saving."; return }
        var next = configuration
        body(&next)
        if ProcessInfo.processInfo.environment["AUDIO_ROUTER_PREVIEW"] == "1" { next.enabled = false }
        next.automaticScore = min(0.99, max(0.7, next.automaticScore))
        next.suggestionScore = min(next.automaticScore, max(0.4, next.suggestionScore))
        next.stableSeconds = min(15, max(3, next.stableSeconds))
        next.providers.windowSeconds = min(4, max(0.5, next.providers.windowSeconds))
        if next.providers.audio != .apple || next.providers.decision != .rules {
            do { _ = try LocalListeningClient(endpoint: next.providers.endpoint) }
            catch { self.error = error.localizedDescription; return }
        }
        let providersChanged = next.providers != configuration.providers
        do {
            try ListeningConfigFile.save(next)
            if next.automaticScore != configuration.automaticScore || next.suggestionScore != configuration.suggestionScore {
                evidence.removeAll()
            }
            configuration = next
        }
        catch { self.error = "Couldn't save listening settings: \(error.localizedDescription)"; return }
        if providersChanged { stopAnalyzing(); stopAdvice(); failedAnalysis.removeAll(); providerStatus.removeAll() }
        store?.listeningSettingsDidChange()
        if next.enabled { if timer == nil { start() } } else { stop() }
        if !next.analyzeAudio { stopAnalyzing() }
        if !next.manageCalls { releaseCall() }
        if next.enabled { tick() }
    }

    func refresh() {
        guard let store else { return }
        store.refreshDevices()
        sources = ProcessDetector.listeningSources(purposes: configuration.purposes)
    }

    var outputs: [OutputPreference] {
        guard let store else { return configuration.devices }
        var list = configuration.devices
        for device in store.devices where !list.contains(where: { $0.id == device.uid }) {
            // Only a concrete built-in speaker gets a safe automatic fallback by default.
            let builtin = device.outputRoleHint == .builtIn
            list.append(OutputPreference(id: device.uid, name: device.name,
                role: builtin ? .builtIn : .unassigned, approved: builtin))
        }
        return list.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    var availableOutputs: [OutputPreference] {
        let available = Set(store?.devices.filter(\.isAlive).map(\.uid) ?? [])
        return outputs.filter { available.contains($0.id) && $0.role != .excluded }
    }

    func setOutput(_ output: OutputPreference) {
        update { c in
            c.devices.removeAll { $0.id == output.id }; c.devices.append(output)
        }
    }

    func testOutput(uid: String) {
        guard let device = store?.devices.first(where: { $0.uid == uid }) else { return }
        let token = UUID()
        auditionToken = token; testingOutputUID = uid
        audition.play(on: device) { [weak self] message in
            guard let self, self.auditionToken == token else { return }
            self.testingOutputUID = nil
            if let message { self.error = message }
        }
    }

    func showConfig() { NSWorkspace.shared.selectFile(ListeningConfigFile.url.path, inFileViewerRootedAtPath: "") }
    func clearError() { if !unreadableConfig { error = nil } }
    func previewSuggestion() {
        closeSuggestion()
        panel.show(assistant: self, decision: ListeningDecision(sourceID: "preview.sample", sourceName: "Example browser",
            kind: .speech, score: 0.78, targetUID: availableOutputs.first { $0.role == .builtIn }?.id,
            action: .suggest, reason: "Preview only: this is a spoken-audio suggestion. No audio has been analyzed or moved.", isPreview: true))
    }
    func allowSuggestionsAgain() { held.removeAll(); lastAudible.removeAll(); closeSuggestion(); tick() }
    func manualPlaybackChange() { paused.removeAll(); held.formUnion(sources.map(\.id)); lastRevision = store?.router.manualRevision ?? 0 }
    func protectsCallSource(_ id: String) -> Bool {
        configuration.enabled && onCall && callSources.contains { id.lowercased() == $0 || id.lowercased().hasPrefix($0 + ".") }
    }

    func stop() {
        timer?.invalidate(); timer = nil
        closeSuggestion(); stopAnalyzing(); audition.stop(); releaseCall()
        stopAdvice()
        auditionToken = UUID(); testingOutputUID = nil
        held.removeAll(); evidence.removeAll(); decisions.removeAll()
        callState = ListeningCallState(); onCall = false
        manualCall = false
    }

    private func stopAnalyzing() {
        for analyzer in analyzers.values { analyzer.stop() }
        analyzerTokens.removeAll(); analyzers.removeAll(); analyzerEngines.removeAll()
        for engine in observers.values { engine.stop() }
        observers.removeAll()
        observedProcesses.removeAll()
        for route in store?.router.routes ?? [] { _ = route.engine.analysisSamples(enabled: false) }
        evidence.removeAll()
        providerAudioResults.removeAll()
    }

    func tick() {
        guard configuration.enabled, let store else { return }
        let now = Date()
        // Device-list listeners do the fast refresh; this also catches stale state after wake.
        if Int(now.timeIntervalSince1970) % 5 == 0 { store.refreshDevices() }
        sources = ProcessDetector.listeningSources(purposes: configuration.purposes)
        let available = Set(store.devices.filter(\.isAlive).map(\.uid))
        readySince = readySince.filter { available.contains($0.key) }
        for uid in available where readySince[uid] == nil { readySince[uid] = now }
        if lastRevision != store.router.manualRevision {
            held.formUnion(sources.map(\.id))
            paused.removeAll() // A manual playback/route change owns subsequent restoration.
            undo = nil; canUndo = false
            lastRevision = store.router.manualRevision
            closeSuggestion()
        }
        for source in sources {
            if lastAudible[source.id] == nil { lastAudible[source.id] = now }
            lastSeenActive[source.id] = now
        }
        let directDiscord = store.connectDiscord && store.discord.isConnected && store.discord.occupancy >= 2
        let directGather = store.connectGather && store.gather.isConnected && store.gather.occupancy >= 2
        let likelySources = sources.filter { source in
            guard source.runningInput, source.purpose != .ignore else { return false }
            if source.id == "com.gather.gatherv2" { return false } // Gather holds input all day.
            if source.id == "com.hnc.discord", store.discord.isConnected { return false }
            return source.purpose == .calls || configuration.trustedVoiceSources.contains(source.id)
        }
        let sessionConfirmed = sources.contains { $0.id == confirmedSessionSource && $0.runningInput }
        if !sessionConfirmed { confirmedSessionSource = nil }
        let wasCall = onCall
        onCall = callState.update(confirmed: manualCall || sessionConfirmed || directDiscord || directGather,
                                 likely: !likelySources.isEmpty, now: now)
        if onCall {
            callSources.formUnion(sources.filter { $0.runningInput && $0.purpose != .ignore }.map(\.id))
            if directDiscord { callSources.insert("com.hnc.discord") }
            if directGather { callSources.insert("com.gather.gatherv2") }
            callDetail = manualCall ? "Manual call mode" : directGather ? "Gather conversation" : directDiscord ? "Discord conversation"
                : likelySources.first.map { "\($0.name) has active audio input" } ?? "Waiting briefly for call signals to settle"
            closeSuggestion()
            if configuration.manageCalls { prioritizeCall(now: now, available: available) }
        } else {
            callDetail = "No conversation detected"
            if wasCall {
                releaseCall()
                for id in held { lastAudible[id] = now }
            }
        }
        if configuration.analyzeAudio, store.permissions.audioCapture { analyze(now: now) }
        if !onCall {
            for id in Array(held) where ListeningPolicy.shouldReleaseHold(
                source: sources.first { $0.id == id }, lastSeen: lastSeenActive[id],
                lastAudible: lastAudible[id], hasAnalysis: analyzers[id] != nil, now: now) {
                held.remove(id)
            }
        }
        var config = configuration
        config.devices = outputs
        decisions = sources.map { source in
            let route = route(for: source.id)
            var d = ListeningPolicy.decide(source: source, evidence: evidence[source.id], config: config,
                available: available, current: route?.targetDevice.uid ?? DeviceManager.defaultOutputDeviceUID(),
                held: held.contains(source.id), onCall: onCall, now: now)
            if route.map({ store.router.isRecording($0.appIdentifier) }) == true {
                d.action = .keep; d.reason = "Recording is active; keep its output stable."
            }
            return d
        }
        updateShadowAdvice(now: now)
        for d in decisions where d.action == .automatic { move(d, deviceUID: d.targetUID, kind: d.kind, remember: false) }
        if let pending, now.timeIntervalSince(pendingSince ?? now) >= 20 {
            dismiss(sourceID: pending.sourceID)
        }
        if let pending, !decisions.contains(where: { $0.sourceID == pending.sourceID && $0.action == pending.action && $0.kind == pending.kind && $0.targetUID == pending.targetUID }) {
            closeSuggestion()
        }
        if pending == nil, !onCall, let next = decisions.first(where: { $0.action == .suggest || $0.action == .callCandidate }) {
            pending = next; pendingSince = now; panel.show(assistant: self, decision: next)
        }
    }

    private func route(for sourceID: String) -> AudioRouter.ActiveRoute? {
        store?.router.routes.first { $0.appIdentifier.lowercased() == sourceID
            || ($0.bundleID ?? "").lowercased() == sourceID }
    }

    private func analyze(now: Date) {
        guard let store else { return }
        // Bound aggregate/model cost. Known call apps don't need content analysis.
        let candidates = Array(sources.filter { $0.runningOutput && $0.purpose != .calls
            && $0.purpose != .ignore && !callSources.contains($0.id) }.prefix(3))
        let wanted = Set(candidates.map(\.id))
        for id in Array(observers.keys) where !wanted.contains(id) || route(for: id) != nil {
            observers.removeValue(forKey: id)?.stop()
        }
        for id in Array(analyzers.keys) where !wanted.contains(id) {
            analyzers.removeValue(forKey: id)?.stop(); analyzerTokens.removeValue(forKey: id)
            analyzerEngines.removeValue(forKey: id); evidence.removeValue(forKey: id)
        }
        for source in candidates {
            if observers[source.id] != nil, observedProcesses[source.id] != Set(source.processObjects) {
                observers.removeValue(forKey: source.id)?.stop()
            }
            let engine: RouteEngine
            if let routed = route(for: source.id) { engine = routed.engine }
            else if let existing = observers[source.id], existing.isRunning { engine = existing }
            else {
                guard now.timeIntervalSince(failedObservation[source.id] ?? .distantPast) > 15 else { continue }
                let observer = RouteEngine(processObjectIDs: source.processObjects, name: "listen-\(source.id)", mode: .meter)
                do {
                    try observer.start(); observers[source.id] = observer; engine = observer
                    observedProcesses[source.id] = Set(source.processObjects)
                    observer.onNeedsRestart = { [weak self, weak observer] in
                        guard let self, let observer, self.observers[source.id] === observer else { return }
                        self.observers.removeValue(forKey: source.id)?.stop()
                    }
                }
                catch { failedObservation[source.id] = now; self.error = "Couldn't analyze \(source.name): \(error.localizedDescription)"; continue }
            }
            let identity = ObjectIdentifier(engine)
            if analyzerEngines[source.id] != identity {
                guard now.timeIntervalSince(failedAnalysis[source.id] ?? .distantPast) > 30 else {
                    _ = engine.analysisSamples(enabled: false); continue
                }
                analyzers[source.id]?.stop()
                let token = UUID(), id = source.id
                analyzerTokens[id] = token; analyzerEngines[id] = identity; evidence.removeValue(forKey: id)
                do { analyzers[id] = try ListeningProviderFactory.audio(settings: configuration.providers, result: { [weak self] result in
                    Task { @MainActor in
                        guard let self, self.analyzerTokens[id] == token, self.configuration.enabled,
                              result.isUsable(at: Date()),
                              result.observedAt >= (self.providerAudioResults[id]?.observedAt ?? .distantPast) else { return }
                        self.providerAudioResults[id] = result
                        self.providerStatus["audio"] = "\(result.provider) · \(Int(result.inferenceMilliseconds)) ms"
                        self.evidence[id] = ListeningEvidence.updating(self.evidence[id], kind: result.kind,
                            score: result.score, label: result.label, config: self.configuration, now: result.observedAt)
                    }
                }, failure: { [weak self] message in
                    Task { @MainActor in
                        guard let self, self.analyzerTokens[id] == token else { return }
                        self.evidence.removeValue(forKey: id)
                        self.providerAudioResults.removeValue(forKey: id)
                        self.failedAnalysis[id] = Date()
                        self.analyzerTokens.removeValue(forKey: id)
                        self.analyzerEngines.removeValue(forKey: id)
                        self.analyzers.removeValue(forKey: id)?.stop()
                        self.providerStatus["audio"] = message
                        self.error = "Audio analysis: \(message)"
                    }
                }) } catch {
                    analyzerTokens.removeValue(forKey: id); analyzerEngines.removeValue(forKey: id)
                    failedAnalysis[id] = now; self.error = error.localizedDescription
                    continue
                }
            }
            let samples = engine.analysisSamples(enabled: true)
            if samples.contains(where: { abs($0) > 0.0001 }) { lastAudible[source.id] = now }
            analyzers[source.id]?.submit(stereo: samples, sampleRate: engine.renderSampleRate, observedAt: now)
        }
        // Disarm the independent ring when the source falls outside the bounded set.
        for route in store.router.routes where !wanted.contains((route.bundleID ?? route.appIdentifier).lowercased()) {
            _ = route.engine.analysisSamples(enabled: false)
        }
    }

    private func stopAdvice() {
        for task in adviceTasks.values { task.cancel() }
        adviceTasks.removeAll(); adviceContexts.removeAll(); adviceAttempted.removeAll()
        providerAdvice.removeAll()
    }

    /// Model recommendations are observable comparisons only. The existing routing
    /// policy is the sole owner of decisions applied to hardware in this iteration.
    private func updateShadowAdvice(now: Date) {
        guard configuration.providers.decision != .rules, !onCall, let store else { stopAdvice(); return }
        let candidates = Array(sources.filter { $0.purpose != .ignore }.prefix(3))
        let wanted = Set(candidates.map(\.id))
        for id in Array(adviceContexts.keys) where !wanted.contains(id) {
            adviceTasks.removeValue(forKey: id)?.cancel(); adviceContexts.removeValue(forKey: id)
            adviceAttempted.removeValue(forKey: id); providerAdvice.removeValue(forKey: id)
        }
        for source in candidates {
            let e = evidence[source.id]
            let kind = e?.kind ?? (source.purpose == .music ? .music : .unknown)
            let context = ListeningDecisionContext(sourceID: source.id, sourceName: source.name,
                purpose: source.purpose, inputActive: source.runningInput, audioKind: kind,
                audioScore: e?.score ?? (source.purpose == .music ? 1 : 0),
                evidenceStable: e.map { $0.isFresh(at: now) && now.timeIntervalSince($0.since) >= configuration.stableSeconds }
                    ?? (source.purpose == .music), callActive: onCall,
                manualHold: held.contains(source.id), recording: route(for: source.id).map { store.router.isRecording($0.appIdentifier) } ?? false,
                profileName: configuration.profile.name, musicRole: configuration.profile.musicOutput,
                speechRole: configuration.profile.speechOutput,
                currentOutputUID: route(for: source.id)?.targetDevice.uid ?? DeviceManager.defaultOutputDeviceUID(),
                outputs: availableOutputs, rememberedUID: configuration.rules.last {
                    $0.sourceID == source.id && $0.kind == kind && $0.profileID == configuration.activeProfileID
                }?.deviceUID, automaticSavedChoices: configuration.automaticSavedChoices,
                suggestionScore: configuration.suggestionScore, automaticScore: configuration.automaticScore)
            let fingerprint = context.fingerprint
            if adviceContexts[source.id] != fingerprint {
                adviceTasks.removeValue(forKey: source.id)?.cancel()
                providerAdvice.removeValue(forKey: source.id); adviceAttempted.removeValue(forKey: source.id)
                adviceContexts[source.id] = fingerprint
            }
            guard adviceTasks[source.id] == nil, adviceTasks.count < 2,
                  now.timeIntervalSince(adviceAttempted[source.id] ?? .distantPast) >= 30 else { continue }
            adviceAttempted[source.id] = now
            let settings = configuration.providers, id = source.id
            adviceTasks[id] = Task { [weak self] in
                do {
                    let provider = try ListeningProviderFactory.decision(settings: settings)
                    let result = try await provider.advise(context, observedAt: now)
                    guard !Task.isCancelled, let self, self.configuration.providers == settings,
                          self.adviceContexts[id] == fingerprint else { return }
                    self.providerAdvice[id] = result
                    self.providerStatus["decision"] = "\(result.provider) · \(Int(result.inferenceMilliseconds)) ms · shadow mode"
                    self.adviceTasks[id] = nil
                } catch {
                    guard !Task.isCancelled, let self, self.adviceContexts[id] == fingerprint else { return }
                    self.providerStatus["decision"] = error.localizedDescription
                    self.adviceTasks[id] = nil
                }
            }
        }
    }

    private func prioritizeCall(now: Date, available: Set<String>) {
        guard let store else { return }
        let router = store.router
        if outputLease == nil { outputLease = ListeningOutputLease(current: DeviceManager.defaultOutputDeviceUID()) }
        let protected = callSources.union(sources.filter { $0.purpose == .calls }.map(\.id))
        router.setListeningCallBypasses(protected)
        let competing = sources.filter { !protected.contains($0.id) && $0.purpose != .ignore }
        var muted = Set(router.routes.filter {
            !protected.contains(($0.bundleID ?? $0.appIdentifier).lowercased())
                && configuration.purposes[($0.bundleID ?? $0.appIdentifier).lowercased()] != .ignore
        }.map(\.appIdentifier))
        muted.formUnion(competing.map(\.id))
        router.setAssistantSilenced(muted)
        for source in competing where !pauseAttempted.contains(source.id) {
            guard now.timeIntervalSince(failedSilencing[source.id] ?? .distantPast) >= 15 else { continue }
            // A media classification (or explicit media purpose) is needed for a new mute route.
            let e = evidence[source.id]
            guard source.purpose == .music || (e?.kind == .music && e?.isFresh(at: now) == true
                && (e?.score ?? 0) >= configuration.suggestionScore) else { continue }
            pauseAttempted.insert(source.id)
            var transportPaused = false
            if MediaControl.canControlPlayback(bundleID: source.id), MediaControl.isPlaying(bundleID: source.id) == true {
                MediaControl.pause(bundleID: source.id)
                if MediaControl.isPlaying(bundleID: source.id) == false {
                    paused[source.id] = router.manualRevision; transportPaused = true
                }
            }
            if !transportPaused, source.runningOutput, route(for: source.id) == nil,
                      let uid = DeviceManager.defaultOutputDeviceUID() {
                do {
                    observers.removeValue(forKey: source.id)?.stop()
                    _ = try router.applyListeningOutput(sourceID: source.id, deviceUID: uid)
                    temporaryMediaRoutes[source.id] = router.manualRevision
                } catch {
                    pauseAttempted.remove(source.id); failedSilencing[source.id] = now
                    self.error = "Couldn't silence \(source.name): \(error.localizedDescription)"
                }
            }
        }
        let current = DeviceManager.defaultOutputDeviceUID()
        outputLease?.observe(current: current, available: available)
        guard outputLease?.overridden != true else { return }
        let defaults = Set(store.devices.filter { $0.isAlive && $0.canBecomeDefaultOutput }.map(\.uid))
        let target = outputs.first { $0.id == callOverrideUID && defaults.contains($0.id) && $0.role != .excluded }
            ?? ListeningPolicy.preferred(role: configuration.profile.callOutput, devices: outputs,
            available: defaults, current: current)
            ?? ListeningPolicy.preferred(role: configuration.profile.callFallback, devices: outputs,
                available: defaults, current: current)
        guard let target, target.id != current else { return }
        if let failure = failedCallOutput, failure.uid == target.id, now.timeIntervalSince(failure.date) < 10 { return }
        if target.role != .builtIn, now.timeIntervalSince(readySince[target.id] ?? now) < 2 { return }
        do {
            try DeviceManager.setDefaultOutput(uid: target.id); outputLease?.wrote(target.id)
            failedCallOutput = nil; record("Call output → \(target.name)")
        } catch { failedCallOutput = (target.id, now); self.error = error.localizedDescription }
    }

    private func releaseCall() {
        guard let store else { return }
        store.router.setAssistantSilenced([])
        store.router.setListeningCallBypasses([])
        for (id, revision) in paused where revision == store.router.manualRevision {
            if MediaControl.isPlaying(bundleID: id) == false { MediaControl.play(bundleID: id) }
        }
        for (id, revision) in temporaryMediaRoutes {
            // Do not remove a route the user edited during the call.
            if revision == store.router.manualRevision {
                do { try store.router.restoreListeningOutput(sourceID: id, snapshot: nil) }
                catch { self.error = "Temporary route retained: \(error.localizedDescription)" }
            }
        }
        let available = Set(store.devices.filter(\.isAlive).map(\.uid))
        if let restore = outputLease?.restoreTarget(current: DeviceManager.defaultOutputDeviceUID(), available: available) {
            do { try DeviceManager.setDefaultOutput(uid: restore) } catch { self.error = error.localizedDescription }
        }
        outputLease = nil; callOverrideUID = nil
        confirmedSessionSource = nil
        paused.removeAll(); pauseAttempted.removeAll(); temporaryMediaRoutes.removeAll(); callSources.removeAll()
        failedSilencing.removeAll(); failedCallOutput = nil
    }

    func dismiss(sourceID: String) { held.insert(sourceID); closeSuggestion(); record("Kept current output for this playback.") }

    func confirmCall(sourceID: String, remember: Bool, deviceUID: String? = nil) {
        callOverrideUID = deviceUID
        confirmedSessionSource = sourceID
        if remember { update { $0.trustedVoiceSources.insert(sourceID) } }
        closeSuggestion(); tick()
    }

    func move(_ decision: ListeningDecision, deviceUID: String?, kind: ListeningKind, remember: Bool) {
        guard let store, configuration.enabled, !onCall, let deviceUID,
              let source = sources.first(where: { $0.id == decision.sourceID }),
              let output = outputs.first(where: { $0.id == deviceUID }), output.role != .excluded,
              store.devices.contains(where: { $0.uid == deviceUID && $0.isAlive }) else { return }
        let snapshot = store.router.configuration(for: source.id)
        do {
            observers.removeValue(forKey: source.id)?.stop()
            _ = try store.router.applyListeningOutput(sourceID: source.id, deviceUID: deviceUID)
            held.insert(source.id)
            lastRevision = store.router.manualRevision
            undo = (source.id, snapshot, lastRevision); canUndo = true
            if remember {
                update { c in
                    var approved = output; approved.approved = true
                    c.devices.removeAll { $0.id == approved.id }; c.devices.append(approved)
                    c.remember(source: source, kind: kind, device: approved)
                }
            }
            closeSuggestion(); record("\(source.name) → \(output.name)\(remember ? " · remembered" : " · this playback")")
        } catch { self.error = error.localizedDescription; held.insert(source.id); closeSuggestion() }
    }

    func undoMove() {
        guard let store, let undo, undo.revision == store.router.manualRevision else { canUndo = false; return }
        do {
            try store.router.restoreListeningOutput(sourceID: undo.source, snapshot: undo.snapshot)
            held.insert(undo.source); self.undo = nil; canUndo = false
            record("Restored the previous output. The remembered rule is still editable.")
        } catch { self.error = error.localizedDescription }
    }

    /// Installs demo state for `audio-router ui-snapshot` (preview process only). Bypasses
    /// `update` so nothing is saved and no timer, capture, or panel starts.
    func installPreview(configuration: ListeningConfiguration, sources: [ListeningSource],
                        evidence: [String: ListeningEvidence], decisions: [ListeningDecision],
                        history: [String], onCall: Bool, callDetail: String,
                        advice: [String: ListeningProviderAdvice] = [:]) {
        guard ProcessInfo.processInfo.environment["AUDIO_ROUTER_PREVIEW"] == "1" else { return }
        self.configuration = configuration
        self.sources = sources
        self.evidence = evidence
        self.decisions = decisions
        self.history = history
        self.onCall = onCall
        self.callDetail = callDetail
        self.providerAdvice = advice
    }

    private func closeSuggestion() { pending = nil; pendingSince = nil; panel.hide() }
    private func record(_ text: String) { history.insert(text, at: 0); history = Array(history.prefix(30)) }
}
