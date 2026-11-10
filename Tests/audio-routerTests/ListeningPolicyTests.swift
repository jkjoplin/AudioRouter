import XCTest
@testable import audio_router

final class ListeningPolicyTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_000)
    var browser: ListeningSource { ListeningSource(id: "com.google.chrome", name: "Chrome", purpose: .mixed, runningOutput: true) }
    var config: ListeningConfiguration {
        var c = ListeningConfiguration()
        c.devices = [OutputPreference(id: "desk", name: "Speakers", role: .speakers, approved: true),
                     OutputPreference(id: "builtin", name: "Built-in", role: .builtIn, approved: true),
                     OutputPreference(id: "unknown", name: "USB sound card")]
        return c
    }
    func evidence(_ kind: ListeningKind = .speech, score: Double = 0.95,
                  age: Double = 0, stable: Double = 8) -> ListeningEvidence {
        ListeningEvidence(kind: kind, score: score, since: now.addingTimeInterval(-stable),
                          updated: now.addingTimeInterval(-age), label: kind.rawValue)
    }
    func decide(_ source: ListeningSource? = nil, _ e: ListeningEvidence? = nil,
                c: ListeningConfiguration? = nil, current: String = "desk", held: Bool = false,
                call: Bool = false, available: Set<String> = ["desk", "builtin", "unknown"]) -> ListeningDecision {
        ListeningPolicy.decide(source: source ?? browser, evidence: e, config: c ?? config,
            available: available, current: current, held: held, onCall: call, now: now)
    }
    func testFirstPreferenceAsksEvenAtHighScore() {
        let d = decide(nil, evidence())
        XCTAssertEqual(d.action, .suggest); XCTAssertEqual(d.targetUID, "builtin")
    }
    func testRememberedChoiceNeedsAutomaticOptIn() {
        var c = config
        c.remember(source: browser, kind: .speech, device: c.devices[1])
        XCTAssertEqual(decide(nil, evidence(), c: c).action, .suggest)
        c.automaticSavedChoices = true
        XCTAssertEqual(decide(nil, evidence(), c: c).action, .automatic)
    }
    func testMediumScoreStillAsksForRememberedChoice() {
        var c = config; c.automaticSavedChoices = true
        c.remember(source: browser, kind: .speech, device: c.devices[1])
        XCTAssertEqual(decide(nil, evidence(score: 0.78), c: c).action, .suggest)
    }
    func testChangingOrStaleEvidenceDoesNotMove() {
        XCTAssertEqual(decide(nil, evidence(stable: 1)).action, .keep)
        XCTAssertEqual(decide(nil, evidence(age: 8)).action, .keep)
        XCTAssertEqual(decide(nil, evidence(score: 0.3)).action, .keep)
    }
    func testConfidenceSpikeRestartsStabilityWindow() {
        let previous = evidence(score: 0.7, stable: 30)
        let high = ListeningEvidence.updating(previous, kind: .speech, score: 0.95,
            label: "speech", config: config, now: now)
        XCTAssertEqual(high.since, now)
        let next = ListeningEvidence.updating(high, kind: .speech, score: 0.94,
            label: "speech", config: config, now: now.addingTimeInterval(1))
        XCTAssertEqual(next.since, now)
    }
    func testMixedTabsNeverBecomeAutomaticFromHighScore() {
        var c = config; c.automaticSavedChoices = true
        c.remember(source: browser, kind: .mixed, device: c.devices[1])
        XCTAssertEqual(decide(nil, evidence(.mixed, score: 0.99), c: c).action, .keep)
    }
    func testManualHoldAndCallPriorityWin() {
        XCTAssertEqual(decide(nil, evidence(), held: true).action, .keep)
        XCTAssertEqual(decide(nil, evidence(), call: true).action, .keep)
    }
    func testBrowserInputAsksInsteadOfSilencingTheBrowser() {
        var source = browser; source.runningInput = true
        XCTAssertEqual(decide(source, evidence()).action, .callCandidate)
    }
    func testOpeningVoiceAppIsNotACall() {
        var source = browser; source.runningOutput = false
        XCTAssertEqual(decide(source).action, .keep)
        XCTAssertEqual(ListeningAppCatalog.purpose(id: "com.openai.codex", name: "ChatGPT"), .mixed)
    }
    func testKnownMusicUsesAppPurposeWithoutPretendingItIsClassification() {
        let source = ListeningSource(id: "com.apple.music", name: "Music", purpose: .music, runningOutput: true)
        let d = decide(source, current: "builtin")
        XCTAssertEqual(d.kind, .music); XCTAssertEqual(d.action, .suggest); XCTAssertEqual(d.targetUID, "desk")
    }
    func testUnavailableRememberedTargetDoesNotInventFallback() {
        var c = config; c.remember(source: browser, kind: .speech, device: c.devices[1])
        XCTAssertEqual(decide(nil, evidence(), c: c, available: ["desk"]).action, .keep)
    }
    func testExcludedAndUnapprovedDevicesCannotWin() {
        var c = config; c.devices[1].approved = false
        XCTAssertEqual(decide(nil, evidence(), c: c).action, .keep)
        c.devices[1].approved = true; c.devices[1].role = .excluded
        c.remember(source: browser, kind: .speech, device: c.devices[1])
        XCTAssertEqual(decide(nil, evidence(), c: c).action, .keep)
    }
    func testPreferencesAreSpecificToAppTypeAndProfile() {
        var c = config
        c.remember(source: browser, kind: .speech, device: c.devices[1])
        c.remember(source: browser, kind: .music, device: c.devices[0])
        XCTAssertEqual(c.rules.count, 2)
        c.activeProfileID = "other"
        c.remember(source: browser, kind: .speech, device: c.devices[0])
        XCTAssertEqual(c.rules.count, 3)
        c.remember(source: browser, kind: .speech, device: c.devices[1])
        XCTAssertEqual(c.rules.count, 3)
    }
    func testPriorityThenContinuityUsesStableUIDs() {
        let devices = [OutputPreference(id: "a", name: "Same name", role: .headphones, approved: true),
                       OutputPreference(id: "b", name: "Same name", role: .headphones, approved: true)]
        XCTAssertEqual(ListeningPolicy.preferred(role: .headphones, devices: devices,
            available: ["a", "b"], current: "b")?.id, "b")
        XCTAssertNil(ListeningPolicy.preferred(role: .headphones, devices: devices,
            available: [], current: "b"))
    }
    func testCallDetectionRequiresStableInputAndHasReleaseGrace() {
        var state = ListeningCallState()
        XCTAssertFalse(state.update(confirmed: false, likely: true, now: now))
        XCTAssertTrue(state.update(confirmed: false, likely: true, now: now.addingTimeInterval(3)))
        XCTAssertTrue(state.update(confirmed: false, likely: false, now: now.addingTimeInterval(8)))
        XCTAssertFalse(state.update(confirmed: false, likely: false, now: now.addingTimeInterval(16)))
    }
    func testOverlappingDirectCallSignalsKeepHolding() {
        var state = ListeningCallState()
        XCTAssertTrue(state.update(confirmed: true, likely: false, now: now))
        XCTAssertTrue(state.update(confirmed: true, likely: false, now: now.addingTimeInterval(100)))
        XCTAssertTrue(state.update(confirmed: false, likely: false, now: now.addingTimeInterval(105)))
        XCTAssertFalse(state.update(confirmed: false, likely: false, now: now.addingTimeInterval(113)))
    }
    func testNotificationBurstDoesNotLatchCall() {
        var state = ListeningCallState()
        XCTAssertFalse(state.update(confirmed: false, likely: true, now: now))
        XCTAssertFalse(state.update(confirmed: false, likely: false, now: now.addingTimeInterval(1)))
    }
    func testClassificationSeparatesMixedUnknownAndSpeech() {
        XCTAssertEqual(ListeningEvidence.categorize([("music", 0.8), ("speech", 0.7)]).0, .mixed)
        XCTAssertEqual(ListeningEvidence.categorize([("silence", 0.99)]).0, .unknown)
        XCTAssertEqual(ListeningEvidence.categorize([("human_speech", 0.9)]).0, .speech)
    }
    func testConfigurationRoundTripAndForwardVersionProtection() throws {
        var c = config; c.remember(source: browser, kind: .speech, device: c.devices[1])
        XCTAssertEqual(try JSONDecoder().decode(ListeningConfiguration.self, from: JSONEncoder().encode(c)), c)
        XCTAssertFalse(try JSONDecoder().decode(ListeningConfiguration.self, from: Data("{}".utf8)).enabled)
        XCTAssertThrowsError(try JSONDecoder().decode(ListeningConfiguration.self, from: Data("{\"version\":99}".utf8)))
    }
    func testUnreadableConfigurationIsNotSilentlyReplaced() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("listening.json"), bad = Data("broken".utf8)
        try bad.write(to: url)
        XCTAssertThrowsError(try ListeningConfigFile.load(from: url))
        XCTAssertEqual(try Data(contentsOf: url), bad)
    }
    func testCatalogRecognizesWebexAndKeepsChromeWebAppsMixed() {
        XCTAssertEqual(ListeningAppCatalog.purpose(id: "Cisco-Systems.Spark", name: "Webex"), .calls)
        XCTAssertEqual(ListeningAppCatalog.purpose(id: "com.apple.Safari.WebApp.123", name: "YT Music"), .music)
        XCTAssertEqual(ListeningAppCatalog.purpose(id: "com.google.Chrome.app.123", name: "YouTube"), .mixed)
        XCTAssertEqual(ProcessDetector.chromiumBrowserBundleID(forWebApp: "com.google.Chrome.app.123"), "com.google.Chrome")
        XCTAssertTrue(ProcessDetector.isChromiumBrowser("com.google.chrome"))
    }
    func testCallOutputRestoresOnlyItsOwnWrite() {
        var lease = ListeningOutputLease(current: "desk")
        XCTAssertNil(lease.restoreTarget(current: "desk", available: ["desk"]))
        lease.wrote("headphones")
        XCTAssertEqual(lease.restoreTarget(current: "headphones", available: ["desk", "headphones"]), "desk")
        XCTAssertNil(lease.restoreTarget(current: "other", available: ["desk", "headphones", "other"]))
    }
    func testManualCallOutputWinsEvenWithoutInitialWrite() {
        var lease = ListeningOutputLease(current: "headphones")
        lease.observe(current: "builtin", available: ["headphones", "builtin"])
        XCTAssertTrue(lease.overridden)
        XCTAssertNil(lease.restoreTarget(current: "builtin", available: ["headphones", "builtin"]))
    }
    func testUnplugPermitsFallbackWithoutFightingUserChoice() {
        var lease = ListeningOutputLease(current: "desk")
        lease.wrote("headphones")
        lease.observe(current: "builtin", available: ["desk", "builtin"])
        XCTAssertFalse(lease.overridden)
        lease.wrote("builtin")
        XCTAssertEqual(lease.restoreTarget(current: "builtin", available: ["desk", "builtin"]), "desk")
    }
    func testUnavailableOriginalDefaultIsNotRestored() {
        var lease = ListeningOutputLease(current: "unplugged")
        lease.wrote("builtin")
        XCTAssertNil(lease.restoreTarget(current: "builtin", available: ["builtin"]))
    }
    func testOpenInputSessionDoesNotRepeatDismissedCallPrompt() {
        var source = browser; source.runningInput = true; source.runningOutput = false
        XCTAssertFalse(ListeningPolicy.shouldReleaseHold(source: source, lastSeen: now,
            lastAudible: now.addingTimeInterval(-100), hasAnalysis: true, now: now))
    }
    func testDisappearedAppReleasesPlaybackHoldAfterGrace() {
        XCTAssertFalse(ListeningPolicy.shouldReleaseHold(source: nil, lastSeen: now.addingTimeInterval(-5),
            lastAudible: nil, hasAnalysis: false, now: now))
        XCTAssertTrue(ListeningPolicy.shouldReleaseHold(source: nil, lastSeen: now.addingTimeInterval(-25),
            lastAudible: nil, hasAnalysis: false, now: now))
    }
    func testSilenceNeedsMeasurementBeforeReleasingHold() {
        XCTAssertFalse(ListeningPolicy.shouldReleaseHold(source: browser, lastSeen: now,
            lastAudible: now.addingTimeInterval(-25), hasAnalysis: false, now: now))
        XCTAssertTrue(ListeningPolicy.shouldReleaseHold(source: browser, lastSeen: now,
            lastAudible: now.addingTimeInterval(-25), hasAnalysis: true, now: now))
    }
    func testRouterAndPreviewAreExcludedFromSourceActivity() {
        XCTAssertTrue(ListeningAppCatalog.isRouter("com.jkjoplin.audio-router"))
        XCTAssertTrue(ListeningAppCatalog.isRouter("com.jkjoplin.audio-router.listening-preview"))
        XCTAssertFalse(ListeningAppCatalog.isRouter("com.jkjoplin.audio-router-other"))
    }
}
