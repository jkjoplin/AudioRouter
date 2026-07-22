import CoreAudio
import Foundation

/// Thin, allocation-light helpers over the Core Audio HAL property API.
///
/// The HAL property calls are extremely boilerplate-heavy (build an
/// `AudioObjectPropertyAddress`, size it, read into a pointer, check `OSStatus`).
/// These wrappers collapse the common cases so the rest of the audio layer reads
/// like intent rather than C plumbing. They are NOT for use on the real-time IO
/// thread — they allocate and call into the HAL synchronously.
enum CA {
    static func address(_ selector: AudioObjectPropertySelector,
                        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    static func hasProperty(_ object: AudioObjectID, _ addr: AudioObjectPropertyAddress) -> Bool {
        var a = addr
        return AudioObjectHasProperty(object, &a)
    }

    static func isSettable(_ object: AudioObjectID, _ addr: AudioObjectPropertyAddress) -> Bool {
        var a = addr
        guard AudioObjectHasProperty(object, &a) else { return false }
        var settable: DarwinBoolean = false
        return AudioObjectIsPropertySettable(object, &a, &settable) == noErr && settable.boolValue
    }

    /// Read a fixed-size, trivially-copyable value (Float32, UInt32, ASBD, AudioObjectID, …).
    static func read<T>(_ object: AudioObjectID, _ addr: AudioObjectPropertyAddress, default fallback: T) -> T? {
        var a = addr
        var value = fallback
        var size = UInt32(MemoryLayout<T>.size)
        let status = AudioObjectGetPropertyData(object, &a, 0, nil, &size, &value)
        return status == noErr ? value : nil
    }

    /// Write a fixed-size, trivially-copyable value. Returns true on `noErr`.
    @discardableResult
    static func write<T>(_ object: AudioObjectID, _ addr: AudioObjectPropertyAddress, _ value: T) -> Bool {
        var a = addr
        var v = value
        return AudioObjectSetPropertyData(object, &a, 0, nil, UInt32(MemoryLayout<T>.size), &v) == noErr
    }

    /// Read a variable-length array property of a trivially-copyable element type
    /// (e.g. `kAudioDevicePropertyPreferredChannelsForStereo` → `[UInt32]`).
    static func readArray<T>(_ object: AudioObjectID, _ addr: AudioObjectPropertyAddress, of type: T.Type) -> [T] {
        var a = addr
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &a, 0, nil, &dataSize) == noErr, dataSize > 0 else { return [] }
        let count = Int(dataSize) / MemoryLayout<T>.stride
        return Array(unsafeUninitializedCapacity: count) { buffer, initialized in
            var size = dataSize
            let status = AudioObjectGetPropertyData(object, &a, 0, nil, &size, buffer.baseAddress!)
            initialized = (status == noErr) ? count : 0
        }
    }

    /// Read a CFString-typed property (UIDs, names) and bridge to String.
    static func readString(_ object: AudioObjectID, _ addr: AudioObjectPropertyAddress) -> String? {
        var a = addr
        var cf: CFString = "" as CFString
        var size = UInt32(MemoryLayout<CFString>.stride)
        let status = AudioObjectGetPropertyData(object, &a, 0, nil, &size, &cf)
        return status == noErr ? (cf as String) : nil
    }
}

extension ProcessDetector {
    /// Resolve a Unix pid to its HAL process object id using the documented
    /// `kAudioHardwarePropertyTranslatePIDToProcessObject` selector. This is more
    /// reliable than scanning the process-object list and works the moment the
    /// process exists (it does not require the process to be actively producing
    /// audio yet). Falls back to the list scan if translation fails.
    static func processObject(forPID pid: pid_t) -> AudioObjectID? {
        var addr = CA.address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var pidIn = pid
        var object = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafeMutablePointer(to: &pidIn) { pidPtr in
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr,
                                       UInt32(MemoryLayout<pid_t>.size), pidPtr, &size, &object)
        }
        if status == noErr, object != kAudioObjectUnknown { return object }
        return processObjectID(forPID: pid) // legacy list-scan fallback
    }
}
