import Foundation
import AVFoundation
import SoundAnalysis
import CryptoKit

/// Offline CLI only. Never creates process taps, opens output hardware, or loads user settings.
enum ListeningBenchmark {
    struct PolicyCase: Decodable {
        var id: String
        var group: String
        var context: ListeningDecisionContext
        var expected: Expected
        struct Expected: Decodable { var action: String; var targetUID: String? }
    }
    struct AudioCase: Decodable {
        var id: String
        var group: String
        var path: String
        var kind: String
        var windowSeconds: Double
        var sha256: String
    }

    static func run(args: [String], audio: Bool) {
        func argument(_ key: String) -> String? {
            guard let i = args.firstIndex(of: key), i + 1 < args.count else { return nil }
            return args[i + 1]
        }
        guard let manifest = argument("--manifest"), let output = argument("--output"),
              let repetitions = Int(argument("--repetitions") ?? "3"), (1...20).contains(repetitions) else {
            fputs("Provide --manifest <json> --output <jsonl> [--repetitions 3].\n", stderr); exit(1)
        }
        do {
            let data = try Data(contentsOf: URL(fileURLWithPath: manifest))
            let destination = URL(fileURLWithPath: output)
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: destination)
            let file = try FileHandle(forWritingTo: destination)
            defer { try? file.close() }
            func write(_ row: [String: Any]) throws {
                try file.write(contentsOf: JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]))
                try file.write(contentsOf: Data([10]))
            }
            try write(["type": "provenance", "provider": audio ? "apple" : "rules", "suite": audio ? "audio" : "decisions",
                       "os": ProcessInfo.processInfo.operatingSystemVersionString, "repetitions": repetitions,
                       "casesSHA256": SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(),
                       "note": "Offline PCM only. Observation duration is separate from compute time; no hardware capture or playback."])
            if audio {
                let cases = try JSONDecoder().decode([AudioCase].self, from: data)
                guard let first = cases.first else { throw ControlError("No audio fixtures.") }
                for (phase, items, repetition) in [("cold", [first], 0), ("warmup", Array(cases.prefix(3)), 0)] {
                    for c in items { try write(audioRow(c, phase: phase, repetition: repetition)) }
                }
                for repetition in 0..<repetitions {
                    for c in cases { try write(audioRow(c, phase: "measured", repetition: repetition)) }
                }
            } else {
                let cases = try JSONDecoder().decode([PolicyCase].self, from: data)
                for repetition in 0..<repetitions {
                    for c in cases {
                        let start = Date()
                        let d = c.context.baseline()
                        let elapsed = Date().timeIntervalSince(start) * 1000
                        let action: String = switch d.action {
                            case .keep: "keep"
                            case .suggest: "suggest"
                            case .automatic: "move"
                            case .callCandidate: "call_candidate"
                        }
                        let target = (action == "suggest" || action == "move") ? d.targetUID : nil
                        try write(["type": "sample", "phase": "measured", "id": c.id, "group": c.group,
                                   "repetition": repetition, "correct": action == c.expected.action && target == c.expected.targetUID,
                                   "prediction": ["action": action, "targetUID": target as Any? ?? NSNull(),
                                                  "confidence": 1, "inferenceMilliseconds": elapsed],
                                   "endToEndMilliseconds": elapsed])
                    }
                }
            }
            print("Wrote offline \(audio ? "Apple audio" : "rules") benchmark to \(output)")
        } catch { fputs("Benchmark failed: \(error.localizedDescription)\n", stderr); exit(1) }
    }

    static func audioRow(_ c: AudioCase, phase: String, repetition: Int) -> [String: Any] {
        var row: [String: Any] = ["type": "sample", "phase": phase, "id": c.id, "group": c.group,
                                  "expected": c.kind, "windowSeconds": c.windowSeconds, "repetition": repetition]
        let started = Date()
        do {
            let url = URL(fileURLWithPath: c.path)
            let data = try Data(contentsOf: url)
            let sha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            guard sha == c.sha256, (0.5...4).contains(c.windowSeconds) else { throw ControlError("Invalid fixture checksum or duration.") }
            let file = try AVAudioFile(forReading: url)
            guard file.processingFormat.channelCount == 1,
                  abs(Double(file.length) / file.processingFormat.sampleRate - c.windowSeconds) < 0.001,
                  let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else {
                throw ControlError("Benchmark fixtures must be mono and match their observation window.")
            }
            try file.read(into: buffer)
            let setup = Date()
            let analyzer = SNAudioStreamAnalyzer(format: file.processingFormat)
            let request = try SNClassifySoundRequest(classifierIdentifier: .version1)
            request.windowDuration = CMTime(seconds: c.windowSeconds, preferredTimescale: 16000)
            request.overlapFactor = 0
            let observer = Observer()
            try analyzer.add(request, withObserver: observer)
            let setupMS = Date().timeIntervalSince(setup) * 1000
            observer.start()
            analyzer.analyze(buffer, atAudioFramePosition: 0)
            analyzer.completeAnalysis()
            let inferenceMS = observer.elapsedMilliseconds
            let snapshot = observer.snapshot()
            if let error = snapshot.error { throw ControlError(error) }
            guard let result = snapshot.result else { throw ControlError("Apple produced no result for this window.") }
            let classifications = result.classifications.map { ($0.identifier, $0.confidence) }
            let (kind, score) = ListeningEvidence.categorize(classifications)
            row["correct"] = kind.rawValue == c.kind
            row["prediction"] = ["provider": "apple", "kind": kind.rawValue, "score": score,
                                  "inferenceMilliseconds": inferenceMS]
            row["setupMilliseconds"] = setupMS
            row["effectiveWindowSeconds"] = request.windowDuration.seconds
            row["firstResultMilliseconds"] = snapshot.firstResultMilliseconds
            row["raw"] = classifications.map { ["label": $0.0, "confidence": $0.1] as [String: Any] }
        } catch { row["error"] = error.localizedDescription; row["correct"] = false }
        row["endToEndMilliseconds"] = Date().timeIntervalSince(started) * 1000
        return row
    }

    private final class Observer: NSObject, SNResultsObserving, @unchecked Sendable {
        private let lock = NSLock()
        private var result: SNClassificationResult?
        private var error: String?
        private var started = Date()
        private var firstMS: Double?
        func start() { lock.lock(); defer { lock.unlock() }; started = Date() }
        var elapsedMilliseconds: Double { lock.lock(); defer { lock.unlock() }; return Date().timeIntervalSince(started) * 1000 }
        func snapshot() -> (result: SNClassificationResult?, error: String?, firstResultMilliseconds: Double) {
            lock.lock(); defer { lock.unlock() }; return (result, error, firstMS ?? 0)
        }
        func request(_ request: SNRequest, didProduce result: SNResult) {
            lock.lock(); defer { lock.unlock() }
            guard let c = result as? SNClassificationResult else { return }
            self.result = c; firstMS = firstMS ?? Date().timeIntervalSince(started) * 1000
        }
        func request(_ request: SNRequest, didFailWithError error: Error) {
            lock.lock(); defer { lock.unlock() }; self.error = error.localizedDescription
        }
        func requestDidComplete(_ request: SNRequest) {}
    }
}
