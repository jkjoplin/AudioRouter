import CoreAudio
import Foundation

/// Lightweight representation of a Core Audio device for the prototype.
struct AudioDeviceInfo: Equatable {
    let id: AudioDeviceID
    let name: String
    let uid: String
    let channels: Int
    let nominalSampleRate: Double
    let transportType: String
    /// Whether the device exposes a settable hardware volume (any of `DeviceVolume`'s
    /// control strategies). Drives the Routes-pane device header: a settable device shows a
    /// hardware-volume slider, an unsettable one (many USB DACs, aggregates) shows the
    /// per-device software multiplier instead. Read once per enumeration, so it rides the
    /// existing device-snapshot refresh rather than a new poll.
    var isVolumeSettable: Bool = false
    /// Current hardware volume 0...1, or nil when the device exposes none. Snapshotted at
    /// enumeration; a header drag updates it optimistically so the slider tracks without
    /// waiting for the next refresh.
    var hardwareVolume: Float? = nil
    var outputRoleHint: OutputRole = .unassigned
    var isAlive: Bool = true
    var canBecomeDefaultOutput: Bool = true

    /// True for the private aggregate devices audio-router creates for routing.
    var isAudioRouterAggregate: Bool {
        uid.hasPrefix(DeviceManager.aggregateUIDPrefix) || name.hasPrefix(DeviceManager.aggregateNamePrefix)
    }
}

/// Manages enumeration of audio devices using the Core Audio HAL.
/// Focused on output devices for routing prototype.
enum DeviceManager {

    /// Returns all devices that have at least one output stream (i.e. can be used as playback targets).
    static func listOutputDevices() -> [AudioDeviceInfo] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        var dataSize: UInt32 = 0
        var status = AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize
        )
        guard status == noErr, dataSize > 0 else {
            return []
        }

        let deviceCount = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: deviceCount)

        status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize,
            &deviceIDs
        )
        guard status == noErr else { return [] }

        return deviceIDs.compactMap { deviceID in
            guard hasOutputCapability(deviceID), let info = makeDeviceInfo(for: deviceID) else { return nil }
            // A private aggregate is hidden from other processes and the system UI,
            // but the process that created it (us) still sees it via the device list.
            // Hide audio-router's own routing aggregates so they don't appear as
            // selectable outputs (which would also let a route target itself).
            if info.isAudioRouterAggregate { return nil }
            return info
        }
    }

    /// UID/name namespace used by `RouteEngine` for its private aggregates.
    static let aggregateUIDPrefix = "audio-router."
    static let aggregateNamePrefix = "audio-router-"

    /// Finds a device by its UID (the stable identifier we should persist in configs).
    static func findDevice(uid: String) -> AudioDeviceInfo? {
        return listOutputDevices().first { $0.uid == uid }
    }

    /// UID of the current system default output device — what the OS plays to when
    /// nothing overrides it. Used to resolve a "follow system default" route
    /// (`RouteConfig.systemDefaultUID`) to a concrete device at build time. Nil if the
    /// default can't be read.
    static func defaultOutputDeviceUID() -> String? {
        guard let deviceID = CA.read(AudioObjectID(kAudioObjectSystemObject),
                                     CA.address(kAudioHardwarePropertyDefaultOutputDevice),
                                     default: AudioObjectID(kAudioObjectUnknown)),
              deviceID != AudioObjectID(kAudioObjectUnknown) else { return nil }
        return CA.readString(deviceID, CA.address(kAudioDevicePropertyDeviceUID))
    }

    // MARK: - Private helpers

    private static func hasOutputCapability(_ deviceID: AudioDeviceID) -> Bool {
        // Check for output streams
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )

        var dataSize: UInt32 = 0
        let status = AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &dataSize)
        guard status == noErr else { return false }

        let streamCount = dataSize / UInt32(MemoryLayout<AudioStreamID>.size)
        if streamCount > 0 { return true }

        // Fallback: check transport + try to read channel count on output scope
        return getChannelCount(deviceID, scope: kAudioDevicePropertyScopeOutput) > 0
    }

    private static func makeDeviceInfo(for deviceID: AudioDeviceID) -> AudioDeviceInfo? {
        let name = getDeviceName(deviceID) ?? "Unknown Device"
        let uid = getDeviceUID(deviceID) ?? "uid-\(deviceID)"
        let channels = getChannelCount(deviceID, scope: kAudioDevicePropertyScopeOutput)
        let sampleRate = getNominalSampleRate(deviceID)
        let transport = getTransportType(deviceID)
        let settable = DeviceVolume.control(deviceID) != .none

        return AudioDeviceInfo(
            id: deviceID,
            name: name,
            uid: uid,
            channels: channels,
            nominalSampleRate: sampleRate,
            transportType: transport,
            isVolumeSettable: settable,
            hardwareVolume: settable ? DeviceVolume.volume(deviceID) : nil,
            outputRoleHint: roleHint(deviceID, transport: transport),
            isAlive: CA.read(deviceID, CA.address(kAudioDevicePropertyDeviceIsAlive), default: UInt32(0)) == 1,
            canBecomeDefaultOutput: CA.read(deviceID, CA.address(kAudioDevicePropertyDeviceCanBeDefaultDevice,
                scope: kAudioObjectPropertyScopeOutput), default: UInt32(0)) == 1
        )
    }

    /// Hints only. USB describes a connection, not what is connected to the other end.
    private static func roleHint(_ id: AudioDeviceID, transport: String) -> OutputRole {
        let streams = CA.readArray(id, CA.address(kAudioDevicePropertyStreams,
            scope: kAudioObjectPropertyScopeOutput), of: AudioObjectID.self)
        let types = streams.compactMap { CA.read($0, CA.address(kAudioStreamPropertyTerminalType), default: UInt32(0)) }
        if types.contains(kAudioStreamTerminalTypeHeadphones) { return .headphones }
        if transport == "BuiltIn" { return .builtIn }
        if ["HDMI", "DisplayPort"].contains(transport) { return .display }
        if ["Virtual", "Aggregate"].contains(transport) { return .excluded }
        return .unassigned
    }

    static func setDefaultOutput(uid: String) throws {
        guard let device = findDevice(uid: uid), device.isAlive, device.canBecomeDefaultOutput,
              !device.isAudioRouterAggregate else {
            throw ControlError("The selected device is not available as a system output.")
        }
        let address = CA.address(kAudioHardwarePropertyDefaultOutputDevice)
        guard CA.isSettable(AudioObjectID(kAudioObjectSystemObject), address),
              CA.write(AudioObjectID(kAudioObjectSystemObject), address, device.id),
              defaultOutputDeviceUID() == uid else {
            throw ControlError("macOS did not switch the system output. The previous output may still be in use.")
        }
    }

    private static func getDeviceName(_ deviceID: AudioDeviceID) -> String? {
        var name: CFString = "" as CFString
        var size = UInt32(MemoryLayout<CFString>.stride)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &name)
        guard status == noErr else { return nil }
        return name as String
    }

    private static func getDeviceUID(_ deviceID: AudioDeviceID) -> String? {
        var uid: CFString = "" as CFString
        var size = UInt32(MemoryLayout<CFString>.stride)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &uid)
        guard status == noErr else { return nil }
        return uid as String
    }

    private static func getChannelCount(_ deviceID: AudioDeviceID, scope: AudioObjectPropertyScope) -> Int {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )

        var dataSize: UInt32 = 0
        var status = AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &dataSize)
        guard status == noErr, dataSize > 0 else { return 0 }

        // AudioBufferList can be variable; allocate enough
        let bufferList = UnsafeMutablePointer<AudioBufferList>.allocate(capacity: Int(dataSize))
        defer { bufferList.deallocate() }

        status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, bufferList)
        guard status == noErr else { return 0 }

        var totalChannels = 0
        let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
        for buffer in buffers {
            totalChannels += Int(buffer.mNumberChannels)
        }
        return totalChannels
    }

    private static func getNominalSampleRate(_ deviceID: AudioDeviceID) -> Double {
        var sampleRate: Double = 0
        var size = UInt32(MemoryLayout<Double>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &sampleRate)
        return status == noErr ? sampleRate : 0
    }

    private static func getTransportType(_ deviceID: AudioDeviceID) -> String {
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &transport)
        guard status == noErr else { return "unknown" }

        // Common four-char codes
        switch transport {
        case kAudioDeviceTransportTypeBuiltIn: return "BuiltIn"
        case kAudioDeviceTransportTypeUSB: return "USB"
        case kAudioDeviceTransportTypeBluetooth: return "Bluetooth"
        case kAudioDeviceTransportTypeBluetoothLE: return "BluetoothLE"
        case kAudioDeviceTransportTypeHDMI: return "HDMI"
        case kAudioDeviceTransportTypeDisplayPort: return "DisplayPort"
        case kAudioDeviceTransportTypeAirPlay: return "AirPlay"
        case kAudioDeviceTransportTypeThunderbolt: return "Thunderbolt"
        case kAudioDeviceTransportTypeAggregate: return "Aggregate"
        case kAudioDeviceTransportTypePCI: return "PCI"
        case kAudioDeviceTransportTypeVirtual: return "Virtual"
        case kAudioDeviceTransportTypeFireWire: return "FireWire"
        default:
            // Try to make a readable string from the fourcc
            let chars = [
                UInt8((transport >> 24) & 0xFF),
                UInt8((transport >> 16) & 0xFF),
                UInt8((transport >> 8) & 0xFF),
                UInt8(transport & 0xFF)
            ].filter { $0 > 32 && $0 < 127 }
            if !chars.isEmpty, let str = String(bytes: chars, encoding: .ascii) {
                return str
            }
            return String(format: "0x%08x", transport)
        }
    }
}
