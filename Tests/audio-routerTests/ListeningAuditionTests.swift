import XCTest
import AVFoundation
import CoreAudio
@testable import audio_router

final class ListeningAuditionTests: XCTestCase {
    func testToneUsesSelectedFormatAndHasBoundedFadedSamples() throws {
        for rate in [44_100.0, 48_000.0] {
            for channels: AVAudioChannelCount in [1, 2] {
                let buffer = try XCTUnwrap(OutputAudition.toneBuffer(sampleRate: rate, channels: channels))
                XCTAssertEqual(buffer.format.sampleRate, rate)
                XCTAssertEqual(buffer.format.channelCount, channels)
                XCTAssertEqual(Int(buffer.frameLength), Int(rate * 0.35))
                let samples = try XCTUnwrap(buffer.floatChannelData)
                for channel in 0..<Int(channels) {
                    let values = Array(UnsafeBufferPointer(start: samples[channel], count: Int(buffer.frameLength)))
                    XCTAssertEqual(values.first, 0)
                    XCTAssertEqual(values.last, 0)
                    XCTAssertTrue(values.allSatisfy { $0.isFinite && abs($0) <= 0.02501 })
                    XCTAssertGreaterThan(values.map { abs($0) }.max() ?? 0, 0.024)
                }
            }
        }
    }

    func testUnavailableFormatsCannotAllocateAnAudition() {
        for rate in [0, -1, Double.nan, Double.infinity, 1_000_000] {
            XCTAssertNil(OutputAudition.toneBuffer(sampleRate: rate, channels: 2))
        }
        XCTAssertNil(OutputAudition.toneBuffer(sampleRate: 48_000, channels: 0))
        XCTAssertNil(OutputAudition.toneBuffer(sampleRate: 48_000, channels: 32))
    }

    func testStoppedDeviceFailureNamesTheOutputAndProvidesAnAction() {
        let error = NSError(domain: "com.apple.coreaudio.avfaudio", code: Int(kAudioHardwareNotRunningError))
        let message = OutputAudition.failureMessage(error, deviceName: "ASUS VG27W")
        XCTAssertTrue(message.contains("ASUS VG27W"))
        XCTAssertTrue(message.contains("macOS couldn't start"))
        XCTAssertTrue(message.contains("Existing routes were not changed"))
        XCTAssertFalse(message.contains("1937010544"))
    }
}
