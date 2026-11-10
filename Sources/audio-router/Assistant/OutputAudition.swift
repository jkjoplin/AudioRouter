import AVFoundation
import AudioToolbox
import Atomics

/// Explicit, device-specific audition. A stalled driver must never block call
/// detection or the UI, change the default device, or retry on a different output.
@MainActor
final class OutputAudition {
    private let worker = OutputAuditionWorker()

    func play(on device: AudioDeviceInfo, completion: @escaping @MainActor @Sendable (String?) -> Void) {
        worker.play(deviceID: device.id, name: device.name, available: device.isAlive) { message in
            Task { @MainActor in completion(message) }
        }
    }
    func stop() { worker.stop() }

    nonisolated static func failureMessage(_ error: Error, deviceName: String) -> String {
        let error = error as NSError
        if error.code == Int(kAudioHardwareNotRunningError) {
            return "Test sound couldn't start on \(deviceName). macOS couldn't start that output. Try again when the call ends, or test another device. Existing routes were not changed."
        }
        return "Test sound failed on \(deviceName): \(error.localizedDescription) Existing routes were not changed."
    }

    /// Prepared off the render callback; supports mono outputs as well as stereo.
    nonisolated static func toneBuffer(sampleRate: Double, channels: AVAudioChannelCount) -> AVAudioPCMBuffer? {
        guard sampleRate.isFinite, (8_000...384_000).contains(sampleRate), (1...2).contains(channels),
              let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: channels),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(sampleRate * 0.35)),
              let samples = buffer.floatChannelData else { return nil }
        buffer.frameLength = buffer.frameCapacity
        for f in 0..<Int(buffer.frameLength) {
            let envelope = min(1.0, min(Double(f), Double(Int(buffer.frameLength) - 1 - f)) / (sampleRate * 0.025))
            let sample = Float(sin(2 * Double.pi * 440 * Double(f) / sampleRate) * 0.025 * envelope)
            for channel in 0..<Int(channels) { samples[channel][f] = sample }
        }
        return buffer
    }
}

/// All engine access stays on one utility queue. The atomic generation cancels a
/// startup already blocked inside a driver before it can play a stale test tone.
private final class OutputAuditionWorker: @unchecked Sendable {
    private let queue = DispatchQueue(label: "audio-router.output-audition", qos: .utility)
    private let generation = ManagedAtomic<UInt64>(0)
    private var engine: AVAudioEngine?

    func play(deviceID: AudioDeviceID, name: String, available: Bool,
              completion: @escaping @Sendable (String?) -> Void) {
        let token = generation.wrappingIncrementThenLoad(ordering: .acquiringAndReleasing)
        queue.async { [self] in
            guard generation.load(ordering: .acquiring) == token else { return }
            engine?.stop(); engine = nil
            let candidate = AVAudioEngine()
            var retained = false
            defer { if !retained { candidate.stop() } }
            do {
                guard available else { throw ControlError("This output is disconnected.") }
                let output = candidate.outputNode
                guard let unit = output.audioUnit else { throw ControlError("Audio output is unavailable.") }
                var id = deviceID
                let status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice,
                    kAudioUnitScope_Global, 0, &id, UInt32(MemoryLayout.size(ofValue: id)))
                guard status == noErr else {
                    throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
                }
                // Read the live hardware format after selecting the target. The
                // enumeration snapshot/default output can use a different sample rate.
                let hardware = output.outputFormat(forBus: 0)
                guard let buffer = OutputAudition.toneBuffer(sampleRate: hardware.sampleRate,
                    channels: min(2, hardware.channelCount)) else {
                    throw ControlError("This output has no usable audio format.")
                }
                let player = AVAudioPlayerNode()
                candidate.attach(player)
                candidate.connect(player, to: candidate.mainMixerNode, format: buffer.format)
                candidate.connect(candidate.mainMixerNode, to: output, format: buffer.format)
                guard generation.load(ordering: .acquiring) == token else { return }
                try candidate.start()
                guard generation.load(ordering: .acquiring) == token else { return }
                player.scheduleBuffer(buffer)
                player.play()
                engine = candidate; retained = true
                completion(nil)
                queue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                    guard let self, self.generation.load(ordering: .acquiring) == token else { return }
                    self.engine?.stop(); self.engine = nil
                }
            } catch {
                guard generation.load(ordering: .acquiring) == token else { return }
                completion(OutputAudition.failureMessage(error, deviceName: name))
            }
        }
    }

    func stop() {
        generation.wrappingIncrement(ordering: .acquiringAndReleasing)
        queue.async { [self] in engine?.stop(); engine = nil }
    }
}
