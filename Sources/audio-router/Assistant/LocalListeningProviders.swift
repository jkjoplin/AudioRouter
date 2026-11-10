import Foundation

private final class NoProviderRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// Local-only transport. The helper cannot redirect captured samples to a remote host.
struct LocalListeningClient: Sendable {
    let endpoint: URL
    let session: URLSession

    init(endpoint: String, session: URLSession? = nil) throws {
        guard let url = URL(string: endpoint), url.scheme == "http",
              ["127.0.0.1", "[::1]", "::1"].contains(url.host ?? ""),
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.path.isEmpty || url.path == "/" else {
            throw ControlError("Use a local provider address such as http://127.0.0.1:8766.")
        }
        self.endpoint = url
        if let session { self.session = session }
        else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 3
            config.timeoutIntervalForResource = 4
            config.connectionProxyDictionary = [:]
            config.httpCookieStorage = nil; config.urlCredentialStorage = nil
            self.session = URLSession(configuration: config, delegate: NoProviderRedirects(), delegateQueue: nil)
        }
    }

    func post<Request: Encodable & Sendable, Response: Decodable & Sendable>(_ path: String, body: Request) async throws -> Response {
        var request = URLRequest(url: endpoint.appendingPathComponent(path))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        request.httpBody = try encoder.encode(body)
        guard (request.httpBody?.count ?? 0) <= 16 * 1_024 * 1_024 else { throw ControlError("Provider request is too large.") }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw ControlError("The local provider is unavailable or still loading. Start the provider helper and check its model status.")
        }
        guard data.count <= 1_048_576 else { throw ControlError("Provider response is too large.") }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(Response.self, from: data)
    }
}

struct LocalListeningDecisionProvider: ListeningDecisionProvider {
    private let client: LocalListeningClient
    private let model: ListeningDecisionProviderID
    init(settings: ListeningProviderSettings, session: URLSession? = nil) throws {
        client = try LocalListeningClient(endpoint: settings.endpoint, session: session)
        model = settings.decision
    }
    private struct Request: Encodable, Sendable {
        var schemaVersion = 1
        var model: String
        var context: ListeningDecisionContext
        var observedAt: Date
    }
    func advise(_ context: ListeningDecisionContext, observedAt: Date) async throws -> ListeningProviderAdvice {
        var result: ListeningProviderAdvice = try await client.post("v1/route-advice", body: Request(
            model: model.rawValue, context: context, observedAt: observedAt))
        guard result.provider == model.rawValue, abs(result.observedAt.timeIntervalSince(observedAt)) < 1 else {
            throw ControlError("The local provider returned advice for a different request.")
        }
        try result.validateObservation()
        // Shadow comparisons retain a valid model response even when policy withholds
        // it. No routing path consumes this advice; eligibility stays explicit.
        result.policyRejection = nil
        do { try result.validate(for: context) }
        catch { result.policyRejection = error.localizedDescription }
        return result
    }
}

/// A bounded mono window. Only the ingestion queue reads or changes this value.
struct ListeningPCMWindow {
    private(set) var samples: [Float] = []
    private(set) var sampleRate = 0.0
    mutating func append(stereo: [Float], sampleRate: Double, seconds: Double) -> Bool {
        guard sampleRate.isFinite, (8_000...384_000).contains(sampleRate),
              seconds.isFinite, (0.5...4).contains(seconds), stereo.count % 2 == 0 else { return false }
        if self.sampleRate != sampleRate { samples.removeAll(keepingCapacity: true); self.sampleRate = sampleRate }
        let limit = Int(sampleRate * seconds)
        // A long producer batch need not create a second unbounded copy.
        let start = max(0, stereo.count / 2 - limit)
        for i in start..<(stereo.count / 2) {
            let value = (stereo[i * 2] + stereo[i * 2 + 1]) * 0.5
            samples.append(value.isFinite ? max(-1, min(1, value)) : 0)
        }
        if samples.count > limit { samples.removeFirst(samples.count - limit) }
        return samples.count >= limit
    }
}

final class LocalListeningAudioProvider: ListeningAudioProvider, @unchecked Sendable {
    private let queue = DispatchQueue(label: "audio-router.local-audio-provider", qos: .utility)
    private let slot = DispatchSemaphore(value: 1)
    private let client: LocalListeningClient
    private let seconds: Double
    private let result: @Sendable (ListeningAudioResult) -> Void
    private let failure: @Sendable (String) -> Void
    private var window = ListeningPCMWindow()
    private var task: Task<Void, Never>?
    private var stopped = false
    private var busy = false
    private var lastObservation: Date?
    private var epoch = UUID()

    init(settings: ListeningProviderSettings, result: @escaping @Sendable (ListeningAudioResult) -> Void,
         failure: @escaping @Sendable (String) -> Void) throws {
        client = try LocalListeningClient(endpoint: settings.endpoint)
        seconds = settings.windowSeconds; self.result = result; self.failure = failure
    }
    private struct Request: Encodable, Sendable {
        var schemaVersion = 1
        var model = "d1-omni-2b"
        var observedAt: Date
        var sampleRate: Double
        var channels = 1
        var encoding = "f32le"
        var audio: String
    }
    func submit(stereo: [Float], sampleRate: Double, observedAt: Date) {
        guard !stereo.isEmpty, slot.wait(timeout: .now()) == .success else { return }
        queue.async { [self] in
            defer { slot.signal() }
            guard !stopped, sampleRate.isFinite, (8_000...384_000).contains(sampleRate), stereo.count % 2 == 0 else { return }
            let duration = Double(stereo.count / 2) / sampleRate
            let discontinuity = lastObservation.map { abs(observedAt.timeIntervalSince($0) - duration) > 0.5 } ?? false
            if discontinuity || (window.sampleRate != 0 && window.sampleRate != sampleRate) {
                epoch = UUID(); task?.cancel(); task = nil; busy = false; window = .init()
            }
            lastObservation = observedAt
            guard window.append(stereo: stereo, sampleRate: sampleRate, seconds: seconds), !busy else { return }
            let littleEndian = window.samples.map { $0.bitPattern.littleEndian }
            let data = littleEndian.withUnsafeBytes { Data($0) }
            let request = Request(observedAt: observedAt, sampleRate: sampleRate, audio: data.base64EncodedString())
            busy = true
            let requestEpoch = epoch
            task = Task { [weak self, client] in
                do {
                    let response: ListeningAudioResult = try await client.post("v1/audio-classify", body: request)
                    guard !Task.isCancelled else { return }
                    self?.queue.async { [weak self] in
                        guard let self, !self.stopped, self.epoch == requestEpoch else { return }
                        self.busy = false
                        guard response.provider == "d1-omni-2b", response.isUsable(at: Date()),
                              abs(response.observedAt.timeIntervalSince(observedAt)) < 1 else {
                            self.failure("The audio provider returned stale or invalid evidence."); return
                        }
                        self.result(response)
                    }
                } catch {
                    let message = error.localizedDescription
                    self?.queue.async { [weak self] in
                        guard let self, !self.stopped, self.epoch == requestEpoch else { return }
                        self.busy = false; self.failure(message)
                    }
                }
            }
        }
    }
    func stop() {
        queue.async { [self] in stopped = true; task?.cancel(); task = nil; window = .init() }
    }
}
