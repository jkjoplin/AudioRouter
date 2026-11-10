import XCTest
@testable import audio_router

final class ListeningAudioTests: XCTestCase {
    func testLocalClassifierProcessesSyntheticAudioWithoutHardware() {
        let result = expectation(description: "Local Sound Analysis result")
        result.assertForOverFulfill = false
        let analyzer = ListeningAnalyzer(result: { _, score, label in
            XCTAssertTrue(score.isFinite && (0...1).contains(score))
            XCTAssertFalse(label.isEmpty)
            result.fulfill()
        }, failure: { message in
            XCTFail("Local classification failed: \(message)")
            result.fulfill()
        })
        // This verifies model execution, not classification accuracy or physical routing.
        let rate = 16_000.0
        let samples = (0..<48_000).flatMap { i -> [Float] in
            let value = Float(sin(Double(i) * 2 * .pi * 440 / rate) * 0.02)
            return [value, value]
        }
        analyzer.submit(stereo: samples, sampleRate: rate)
        wait(for: [result], timeout: 20)
        analyzer.stop()
    }

    func testAnalysisAndRecordingHaveIndependentConsumers() {
        let analysis = RouteRecordingRing.allocate(minimumFrames: 4)
        let recording = RouteRecordingRing.allocate(minimumFrames: 4)
        defer { analysis.deallocate(); recording.deallocate() }
        let source: [Float] = [0.1, 0.2, 0.3, 0.4]
        source.withUnsafeBufferPointer { samples in
            analysis.write(src: samples.baseAddress!, inChannels: 2, frameCount: 2, eqScratch: nil, planarStride: 0)
            recording.write(src: samples.baseAddress!, inChannels: 2, frameCount: 2, eqScratch: nil, planarStride: 0)
        }
        var received = [Float](repeating: 0, count: 4)
        let count = received.withUnsafeMutableBufferPointer { analysis.read(into: $0.baseAddress!, maxFrames: 2) }
        XCTAssertEqual(count, 2); XCTAssertEqual(received, source)
        XCTAssertEqual(analysis.availableFrames(), 0)
        XCTAssertEqual(recording.availableFrames(), 2)
    }

    func testAnalysisOverflowDropsWithoutOverwritingUnreadFrames() {
        let ring = RouteRecordingRing.allocate(minimumFrames: 2)
        defer { ring.deallocate() }
        let source: [Float] = [0.1, 0.2, 0.3, 0.4]
        source.withUnsafeBufferPointer { p in
            ring.write(src: p.baseAddress!, inChannels: 2, frameCount: 2, eqScratch: nil, planarStride: 0)
            ring.write(src: p.baseAddress!, inChannels: 2, frameCount: 2, eqScratch: nil, planarStride: 0)
        }
        XCTAssertEqual(ring.availableFrames(), 2)
        XCTAssertEqual(ring.droppedFrames(), 2)
    }
    func testRestartDiscardsOldSamplesWithoutResettingProducer() {
        let ring = RouteRecordingRing.allocate(minimumFrames: 2)
        defer { ring.deallocate() }
        let old: [Float] = [0.1, 0.1, 0.2, 0.2], fresh: [Float] = [0.3, 0.3, 0.4, 0.4]
        old.withUnsafeBufferPointer { ring.write(src: $0.baseAddress!, inChannels: 2, frameCount: 2, eqScratch: nil, planarStride: 0) }
        ring.discardAvailable()
        fresh.withUnsafeBufferPointer { ring.write(src: $0.baseAddress!, inChannels: 2, frameCount: 2, eqScratch: nil, planarStride: 0) }
        var received = [Float](repeating: 0, count: 4)
        received.withUnsafeMutableBufferPointer { _ = ring.read(into: $0.baseAddress!, maxFrames: 2) }
        XCTAssertEqual(received, fresh)
        XCTAssertEqual(ring.droppedFrames(), 0)
    }
}
