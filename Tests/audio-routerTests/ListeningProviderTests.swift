import XCTest
@testable import audio_router

final class ListeningProviderTests: XCTestCase {
    private func context() -> ListeningDecisionContext {
        ListeningDecisionContext(sourceID: "media", sourceName: "Player", purpose: .music,
            inputActive: false, audioKind: .music, audioScore: 0.98, evidenceStable: true, callActive: false,
            manualHold: false, recording: false, profileName: "Desk", musicRole: .speakers,
            speechRole: .builtIn, currentOutputUID: "mac",
            outputs: [OutputPreference(id: "speakers", name: "Speakers", role: .speakers, approved: true),
                      OutputPreference(id: "mac", name: "Mac", role: .builtIn, approved: true),
                      OutputPreference(id: "usb", name: "Unknown USB", role: .unassigned)],
            rememberedUID: nil, automaticSavedChoices: false, suggestionScore: 0.65, automaticScore: 0.9)
    }
    private func advice(_ action: ListeningProviderAdvice.Action = .suggest, target: String? = "speakers") -> ListeningProviderAdvice {
        ListeningProviderAdvice(provider: "fixture", action: action, targetUID: target, confidence: 0.98,
            inferenceMilliseconds: 20, observedAt: Date(), reason: "Fixture")
    }

    func testOldConfigurationKeepsAppleAndRulesWithoutHelper() throws {
        let c = try JSONDecoder().decode(ListeningConfiguration.self, from: Data("{\"version\":1,\"enabled\":true}".utf8))
        XCTAssertEqual(c.providers.audio, .apple)
        XCTAssertEqual(c.providers.decision, .rules)
        let settings = try JSONDecoder().decode(ListeningProviderSettings.self, from: Data("{\"audio\":\"future\",\"decision\":\"future\",\"windowSeconds\":100}".utf8))
        XCTAssertEqual(settings.audio, .apple); XCTAssertEqual(settings.decision, .rules)
        XCTAssertEqual(settings.windowSeconds, 4)
    }

    func testOnlyLiteralLoopbackRootEndpointsAreAccepted() throws {
        for valid in ["http://127.0.0.1:8766", "http://[::1]:8766/"] {
            XCTAssertNoThrow(try LocalListeningClient(endpoint: valid))
        }
        for invalid in ["https://127.0.0.1:8766", "http://localhost:8766", "http://example.com", "http://127.0.0.1.example.com",
                        "http://user@127.0.0.1", "http://127.0.0.1/path", "http://127.0.0.1?redirect=1", "http://127.0.0.1#fragment"] {
            XCTAssertThrowsError(try LocalListeningClient(endpoint: invalid), invalid)
        }
    }

    func testPCMWindowBoundsAndSanitizesSamplesThenResetsOnRateChange() {
        var window = ListeningPCMWindow()
        XCTAssertTrue(window.append(stereo: Array(repeating: 2, count: 40_000), sampleRate: 8_000, seconds: 0.5))
        XCTAssertEqual(window.samples.count, 4_000)
        XCTAssertTrue(window.samples.allSatisfy { $0 == 1 })
        XCTAssertFalse(window.append(stereo: [.nan, .infinity, -2, -2], sampleRate: 16_000, seconds: 1))
        XCTAssertEqual(window.samples, [0, -1])
        XCTAssertFalse(window.append(stereo: [0], sampleRate: 16_000, seconds: 1))
        XCTAssertFalse(window.append(stereo: [0, 0], sampleRate: .nan, seconds: 1))
        XCTAssertFalse(window.append(stereo: [0, 0], sampleRate: 16_000, seconds: 5))
        XCTAssertEqual(window.samples, [0, -1])
    }

    func testProviderCannotMoveToUnknownOrUnapprovedOutputs() throws {
        let c = context()
        XCTAssertNoThrow(try advice().validate(for: c))
        for uid in ["disconnected", "usb", "mac"] {
            XCTAssertThrowsError(try advice(target: uid).validate(for: c))
        }
        XCTAssertThrowsError(try advice(target: nil).validate(for: c))
        XCTAssertThrowsError(try advice(.keep).validate(for: c))
        XCTAssertNoThrow(try advice(.keep, target: nil).validate(for: c))
    }

    func testCallManualRecordingAndIgnoreGuardsAlwaysWin() throws {
        for key in ["call", "manual", "recording", "ignore"] {
            var c = context()
            switch key {
            case "call": c.callActive = true
            case "manual": c.manualHold = true
            case "recording": c.recording = true
            default: c.purpose = .ignore
            }
            XCTAssertThrowsError(try advice().validate(for: c))
            XCTAssertNoThrow(try advice(.keep, target: nil).validate(for: c))
        }
    }

    func testAutomaticAdviceNeedsMatchingSavedChoiceAndThreshold() throws {
        var c = context()
        XCTAssertThrowsError(try advice(.move).validate(for: c))
        c.automaticSavedChoices = true
        XCTAssertThrowsError(try advice(.move).validate(for: c))
        c.rememberedUID = "speakers"
        XCTAssertNoThrow(try advice(.move).validate(for: c))
        var low = advice(.move); low.confidence = 0.8
        XCTAssertThrowsError(try low.validate(for: c))
        c.audioScore = 0.8
        XCTAssertThrowsError(try advice(.move).validate(for: c))
        XCTAssertNoThrow(try advice(.suggest).validate(for: c))
    }

    func testCallCandidateRequiresMixedUseInputAndNoOutputChange() throws {
        var c = context()
        XCTAssertThrowsError(try advice(.callCandidate, target: nil).validate(for: c))
        c.purpose = .mixed; c.inputActive = true
        XCTAssertNoThrow(try advice(.callCandidate, target: nil).validate(for: c))
        XCTAssertThrowsError(try advice(.callCandidate).validate(for: c))
        XCTAssertThrowsError(try advice().validate(for: c))
    }

    func testStaleNonfiniteAndUncertainEvidenceCannotBecomeAdvice() {
        let c = context()
        for seconds in [-7.0, 3.0] {
            var stale = advice(); stale.observedAt = Date().addingTimeInterval(seconds)
            XCTAssertThrowsError(try stale.validate(for: c))
        }
        var invalid = advice(); invalid.confidence = .nan
        XCTAssertThrowsError(try invalid.validate(for: c))
        var changing = c; changing.evidenceStable = false
        XCTAssertThrowsError(try advice().validate(for: changing))
        invalid = advice(); invalid.inferenceMilliseconds = -1
        XCTAssertThrowsError(try invalid.validate(for: c))
        for kind in [ListeningKind.unknown, .mixed] {
            var uncertain = c; uncertain.audioKind = kind
            XCTAssertThrowsError(try advice().validate(for: uncertain))
        }
        let result = ListeningAudioResult(provider: "test", kind: .speech, score: .infinity, label: "speech", observedAt: Date(), inferenceMilliseconds: 0)
        XCTAssertFalse(result.isUsable(at: Date()))
    }

    func testSharedHandLabeledFixturesMatchProductionRules() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("Tools/listening_providers/fixtures/decisions.json"))
        let cases = try JSONDecoder().decode([ListeningBenchmark.PolicyCase].self, from: data)
        XCTAssertEqual(cases.count, 128)
        for c in cases {
            let d = c.context.baseline()
            let action: String = switch d.action {
            case .keep: "keep"
            case .suggest: "suggest"
            case .automatic: "move"
            case .callCandidate: "call_candidate"
            }
            let target = ["suggest", "move"].contains(action) ? d.targetUID : nil
            XCTAssertEqual(action, c.expected.action, c.id)
            XCTAssertEqual(target, c.expected.targetUID, c.id)
        }
    }

    func testLoopbackWireContractAndWrongProviderRejection() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ProviderFixtureProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel(); ProviderFixtureProtocol.respond = nil }
        var settings = ListeningProviderSettings(); settings.decision = .d1
        let provider = try LocalListeningDecisionProvider(settings: settings, session: session)
        let now = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970))
        ProviderFixtureProtocol.respond = { request in
            XCTAssertEqual(request.url?.path, "/v1/route-advice")
            XCTAssertEqual(request.httpMethod, "POST")
            let body = try ProviderFixtureProtocol.body(from: request)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            XCTAssertEqual(json["model"] as? String, "d1-2b")
            XCTAssertEqual(json["schemaVersion"] as? Int, 1)
            var response = self.advice(); response.provider = "d1-2b"; response.observedAt = now
            let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
            return (200, try encoder.encode(response))
        }
        let result = try await provider.advise(context(), observedAt: now)
        XCTAssertEqual(result.targetUID, "speakers")
        XCTAssertNil(result.policyRejection)
        ProviderFixtureProtocol.respond = { _ in
            var response = self.advice(); response.provider = "d1-2b"; response.observedAt = now
            response.confidence = 0.2
            let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
            return (200, try encoder.encode(response))
        }
        let withheld = try await provider.advise(context(), observedAt: now)
        XCTAssertEqual(withheld.confidence, 0.2)
        XCTAssertNotNil(withheld.policyRejection)
        XCTAssertThrowsError(try withheld.validate(for: context()))
        ProviderFixtureProtocol.respond = { _ in
            var response = self.advice(); response.provider = "joey-1"; response.observedAt = now
            let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
            return (200, try encoder.encode(response))
        }
        do { _ = try await provider.advise(context(), observedAt: now); XCTFail("Wrong model must be rejected") }
        catch { XCTAssertTrue(error.localizedDescription.contains("different request")) }
        ProviderFixtureProtocol.respond = { _ in (503, Data()) }
        do { _ = try await provider.advise(context(), observedAt: now); XCTFail("Offline provider must fail") }
        catch { XCTAssertTrue(error.localizedDescription.contains("unavailable")) }
    }
}

private final class ProviderFixtureProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var respond: ((URLRequest) throws -> (Int, Data))?
    static func body(from request: URLRequest) throws -> Data {
        if let data = request.httpBody { return data }
        let stream = try XCTUnwrap(request.httpBodyStream)
        stream.open(); defer { stream.close() }
        var data = Data(), bytes = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = stream.read(&bytes, maxLength: bytes.count)
            if n == 0 { break }
            guard n > 0 else { throw stream.streamError ?? URLError(.cannotDecodeContentData) }
            data.append(contentsOf: bytes.prefix(n))
        }
        return data
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            guard let respond = Self.respond, let url = request.url else { throw URLError(.badURL) }
            let (status, data) = try respond(request)
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}
