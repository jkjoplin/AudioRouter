import Foundation
import SoundAnalysis
import AVFoundation

/// Serial, bounded, local classification. Never reads microphone samples or writes audio
/// to disk. Queued work owns copied samples, not a pointer into a route's render state.
final class ListeningAnalyzer: NSObject, SNResultsObserving, ListeningAudioProvider, @unchecked Sendable {
    private let queue = DispatchQueue(label: "audio-router.sound-analysis", qos: .utility)
    private let slot = DispatchSemaphore(value: 1)
    private var analyzer: SNAudioStreamAnalyzer?
    private var rate = 0.0
    private var framePosition: AVAudioFramePosition = 0
    private let result: @Sendable (ListeningAudioResult) -> Void
    private let failure: @Sendable (String) -> Void
    private let windowSeconds: Double
    private var audioOrigin: Date?
    private var requestID: ObjectIdentifier?
    private var submittedAt = Date.distantPast
    private var startedAt = Date.distantPast
    private var stopped = false

    convenience init(result: @escaping @Sendable (ListeningKind, Double, String) -> Void,
                     failure: @escaping @Sendable (String) -> Void) {
        self.init(windowSeconds: 2, callback: { result($0.kind, $0.score, $0.label) }, failure: failure)
    }

    init(windowSeconds: Double = 2, callback: @escaping @Sendable (ListeningAudioResult) -> Void,
         failure: @escaping @Sendable (String) -> Void) {
        self.windowSeconds = windowSeconds; self.result = callback; self.failure = failure
    }

    func submit(stereo: [Float], sampleRate: Double, observedAt: Date = Date()) {
        guard !stereo.isEmpty, sampleRate.isFinite, (8_000...384_000).contains(sampleRate),
              stereo.count % 2 == 0,
              slot.wait(timeout: .now()) == .success else { return }
        queue.async { [self] in
            defer { slot.signal() }
            guard !stopped else { return }
            do {
                guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1) else { return }
                let frames = stereo.count / 2
                let duration = Double(frames) / sampleRate
                let expectedEnd = audioOrigin?.addingTimeInterval(Double(framePosition) / sampleRate + duration)
                let discontinuity = expectedEnd.map { abs(observedAt.timeIntervalSince($0)) > 0.5 } ?? false
                if analyzer == nil || rate != sampleRate || discontinuity {
                    analyzer?.removeAllRequests()
                    analyzer = SNAudioStreamAnalyzer(format: format)
                    let request = try SNClassifySoundRequest(classifierIdentifier: .version1)
                    request.windowDuration = CMTime(seconds: windowSeconds, preferredTimescale: 48_000)
                    request.overlapFactor = 0.5
                    try analyzer?.add(request, withObserver: self)
                    rate = sampleRate; framePosition = 0
                    requestID = ObjectIdentifier(request)
                    audioOrigin = observedAt.addingTimeInterval(-duration)
                }
                let n = stereo.count / 2
                guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n)),
                      let samples = buffer.floatChannelData?[0] else { return }
                buffer.frameLength = AVAudioFrameCount(n)
                for i in 0..<n { samples[i] = (stereo[i * 2] + stereo[i * 2 + 1]) * 0.5 }
                submittedAt = observedAt; startedAt = Date()
                analyzer?.analyze(buffer, atAudioFramePosition: framePosition)
                framePosition += AVAudioFramePosition(n)
            } catch { analyzer = nil; requestID = nil; failure(error.localizedDescription) }
        }
    }
    func stop() {
        queue.async { [self] in
            stopped = true
            analyzer?.removeAllRequests()
            analyzer = nil; requestID = nil
        }
    }
    func request(_ request: SNRequest, didProduce result: SNResult) {
        guard let result = result as? SNClassificationResult else { return }
        let values = result.classifications.map { ($0.identifier, $0.confidence) }
        let (kind, score) = ListeningEvidence.categorize(values)
        let label = result.classifications.first?.identifier ?? "unknown"
        let end = result.timeRange.end.seconds
        let id = ObjectIdentifier(request)
        queue.async { [self] in
            guard requestID == id, let audioOrigin else { return }
            self.result(ListeningAudioResult(provider: "apple", kind: kind, score: score, label: label,
                observedAt: min(submittedAt, audioOrigin.addingTimeInterval(end)),
                inferenceMilliseconds: max(0, Date().timeIntervalSince(startedAt) * 1000)))
        }
    }
    func request(_ request: SNRequest, didFailWithError error: Error) {
        let id = ObjectIdentifier(request), message = error.localizedDescription
        queue.async { [self] in
            guard !stopped, requestID == id else { return }
            failure(message)
        }
    }
    func requestDidComplete(_ request: SNRequest) {}
}
