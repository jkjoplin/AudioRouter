import CoreAudio
import AudioToolbox
import Foundation

/// How a given output device exposes a settable volume, in preference order.
enum DeviceVolumeControl {
    case virtualMain    // kAudioHardwareServiceDeviceProperty_VirtualMainVolume (HAL-synthesized master)
    case hardwareMaster // kAudioDevicePropertyVolumeScalar on the master element
    case perChannel     // kAudioDevicePropertyVolumeScalar per stereo channel
    case none           // no settable hardware volume → caller uses software gain
}

/// Reads/writes the hardware volume and mute of a specific output `AudioDeviceID`.
///
/// Strategy (from Apple QA1016 + SimplyCoreAudio): prefer the HAL's synthesized
/// "virtual main volume", fall back to the master `VolumeScalar`, then to writing
/// each preferred-stereo channel. Devices that expose no settable volume at all
/// (many USB DACs, aggregate/multi-output devices) report `.none`; the caller is
/// expected to fall back to scaling the route's software gain instead.
enum DeviceVolume {
    private static func main(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        CA.address(selector, scope: kAudioObjectPropertyScopeOutput, element: kAudioObjectPropertyElementMain)
    }
    private static func channel(_ selector: AudioObjectPropertySelector, _ ch: UInt32) -> AudioObjectPropertyAddress {
        CA.address(selector, scope: kAudioObjectPropertyScopeOutput, element: ch)
    }

    /// The two channel numbers used for the per-channel fallback (defaults to 1,2).
    static func preferredStereoChannels(_ device: AudioDeviceID) -> [UInt32] {
        let chans = CA.readArray(device, main(kAudioDevicePropertyPreferredChannelsForStereo), of: UInt32.self)
        return chans.count == 2 ? chans : [1, 2]
    }

    static func control(_ device: AudioDeviceID) -> DeviceVolumeControl {
        if CA.isSettable(device, main(kAudioHardwareServiceDeviceProperty_VirtualMainVolume)) { return .virtualMain }
        if CA.isSettable(device, main(kAudioDevicePropertyVolumeScalar)) { return .hardwareMaster }
        if preferredStereoChannels(device).contains(where: {
            CA.isSettable(device, channel(kAudioDevicePropertyVolumeScalar, $0))
        }) { return .perChannel }
        return .none
    }

    /// Current hardware volume 0.0...1.0, or nil if the device exposes none.
    static func volume(_ device: AudioDeviceID) -> Float? {
        if let v: Float = CA.read(device, main(kAudioHardwareServiceDeviceProperty_VirtualMainVolume), default: Float(0)) { return v }
        if let v: Float = CA.read(device, main(kAudioDevicePropertyVolumeScalar), default: Float(0)) { return v }
        let vals = preferredStereoChannels(device).compactMap {
            CA.read(device, channel(kAudioDevicePropertyVolumeScalar, $0), default: Float(0))
        }
        return vals.isEmpty ? nil : vals.reduce(0, +) / Float(vals.count)
    }

    /// Writes the hardware volume. Returns true if a hardware control accepted the
    /// write; false means the device has no settable volume and the caller should
    /// apply the software-gain fallback.
    @discardableResult
    static func setVolume(_ device: AudioDeviceID, _ scalar: Float) -> Bool {
        let v = max(0, min(1, scalar))
        switch control(device) {
        case .virtualMain:
            return CA.write(device, main(kAudioHardwareServiceDeviceProperty_VirtualMainVolume), v)
        case .hardwareMaster:
            return CA.write(device, main(kAudioDevicePropertyVolumeScalar), v)
        case .perChannel:
            // Success means EVERY settable channel took the write: any-channel semantics
            // would report success on a half-failed stereo write, leaving the device
            // imbalanced while the caller records the requested value as applied. A full
            // failure lets callers fall back to the software multiplier instead.
            var wroteAny = false
            var allSucceeded = true
            for ch in preferredStereoChannels(device) where CA.isSettable(device, channel(kAudioDevicePropertyVolumeScalar, ch)) {
                wroteAny = true
                allSucceeded = CA.write(device, channel(kAudioDevicePropertyVolumeScalar, ch), v) && allSucceeded
            }
            return wroteAny && allSucceeded
        case .none:
            return false
        }
    }

    static func isMuted(_ device: AudioDeviceID) -> Bool {
        if let m: UInt32 = CA.read(device, main(kAudioDevicePropertyMute), default: UInt32(0)) { return m != 0 }
        for ch in preferredStereoChannels(device) {
            if let m: UInt32 = CA.read(device, channel(kAudioDevicePropertyMute, ch), default: UInt32(0)), m != 0 { return true }
        }
        return false
    }

    @discardableResult
    static func setMuted(_ device: AudioDeviceID, _ muted: Bool) -> Bool {
        let v: UInt32 = muted ? 1 : 0
        if CA.isSettable(device, main(kAudioDevicePropertyMute)) {
            return CA.write(device, main(kAudioDevicePropertyMute), v)
        }
        var ok = false
        for ch in preferredStereoChannels(device) where CA.isSettable(device, channel(kAudioDevicePropertyMute, ch)) {
            ok = CA.write(device, channel(kAudioDevicePropertyMute, ch), v) || ok
        }
        return ok
    }

    /// Native macOS volume-key step is 1/16; Option+Shift gives a 1/64 fine step.
    static let step: Float = 1.0 / 16.0
    static let fineStep: Float = 1.0 / 64.0
}
