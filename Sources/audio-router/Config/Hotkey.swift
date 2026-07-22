import Foundation

/// A modifier the user holds to redirect the keyboard volume keys to a device.
///
/// Distinguishes left vs right because the product calls for "hold *Right* Option".
/// `NSEvent.ModifierFlags` cannot tell the sides apart, so matching is done against
/// the raw `CGEventFlags` bitfield: the low 16 bits carry device-dependent (side
/// specific) flags, the high bits carry the coalesced "either side" masks.
enum HotkeyModifier: String, Codable, CaseIterable, Identifiable {
    case rightOption, leftOption, option
    case rightCommand, leftCommand, command
    case rightControl, leftControl, control
    case rightShift, leftShift, shift
    case fn

    var id: String { rawValue }

    var label: String {
        switch self {
        case .rightOption:  return "Right Option (⌥)"
        case .leftOption:   return "Left Option (⌥)"
        case .option:       return "Option (⌥, either)"
        case .rightCommand: return "Right Command (⌘)"
        case .leftCommand:  return "Left Command (⌘)"
        case .command:      return "Command (⌘, either)"
        case .rightControl: return "Right Control (⌃)"
        case .leftControl:  return "Left Control (⌃)"
        case .control:      return "Control (⌃, either)"
        case .rightShift:   return "Right Shift (⇧)"
        case .leftShift:    return "Left Shift (⇧)"
        case .shift:        return "Shift (⇧, either)"
        case .fn:           return "Fn (Globe)"
        }
    }

    // Device-dependent modifier bits (IOKit/hidsystem/IOLLEvent.h NX_DEVICE*KEYMASK).
    // ABI-stable hardware constants, restated here to avoid depending on the header.
    private static let lAlt:  UInt64 = 0x20
    private static let rAlt:  UInt64 = 0x40
    private static let lCmd:  UInt64 = 0x08
    private static let rCmd:  UInt64 = 0x10
    private static let lCtl:  UInt64 = 0x01
    private static let rCtl:  UInt64 = 0x2000
    private static let lShift: UInt64 = 0x02
    private static let rShift: UInt64 = 0x04

    // Coalesced CGEventFlags (high bits) for the "either side" + fn cases.
    private static let anyAlt:   UInt64 = 0x00080000
    private static let anyCmd:   UInt64 = 0x00100000
    private static let anyCtl:   UInt64 = 0x00040000
    private static let anyShift: UInt64 = 0x00020000
    private static let secondaryFn: UInt64 = 0x00800000

    /// True if this modifier is currently held, given a raw `CGEventFlags` value.
    func matches(rawFlags: UInt64) -> Bool {
        func test(_ mask: UInt64) -> Bool { (rawFlags & mask) != 0 }
        switch self {
        case .rightOption:  return test(Self.rAlt)
        case .leftOption:   return test(Self.lAlt)
        case .option:       return test(Self.anyAlt)
        case .rightCommand: return test(Self.rCmd)
        case .leftCommand:  return test(Self.lCmd)
        case .command:      return test(Self.anyCmd)
        case .rightControl: return test(Self.rCtl)
        case .leftControl:  return test(Self.lCtl)
        case .control:      return test(Self.anyCtl)
        case .rightShift:   return test(Self.rShift)
        case .leftShift:    return test(Self.lShift)
        case .shift:        return test(Self.anyShift)
        case .fn:           return test(Self.secondaryFn)
        }
    }

    /// Modifiers offered in the UI picker (the common, comfortable ones first).
    static let selectable: [HotkeyModifier] = [
        .rightOption, .leftOption, .rightCommand, .leftCommand, .rightControl, .control, .fn,
    ]

    /// True for modifiers that commonly collide with system-wide shortcuts — any plain
    /// Command or Control chord (⌘/⌃ are heavily used by macOS and apps) and Fn/Globe
    /// (which opens Character Viewer / dictation and toggles the fn-key row). The picker
    /// warns when one of these is chosen: the binding still works, but macOS may intercept
    /// some combos before the volume-key tap sees them. Option and Shift are left alone —
    /// held-Option volume keys are the product's own signature default.
    var conflictProne: Bool {
        switch self {
        case .rightCommand, .leftCommand, .command,
             .rightControl, .leftControl, .control,
             .fn:
            return true
        case .rightOption, .leftOption, .option,
             .rightShift, .leftShift, .shift:
            return false
        }
    }
}

/// Maps a held modifier to the output device whose volume the keyboard volume keys
/// should control while that modifier is down.
struct HotkeyBinding: Codable, Identifiable, Equatable {
    var id = UUID()
    var modifier: HotkeyModifier
    var deviceUID: String
    /// Last-known human-readable name of the bound device, captured at bind time. Lets
    /// the picker show a meaningful "<name> (disconnected)" placeholder when the device
    /// is unplugged — a vanished device can't be looked up by UID, so without this the
    /// picker selection would go blank. Optional/lenient for bindings saved before it
    /// existed.
    var deviceName: String? = nil

    init(id: UUID = UUID(), modifier: HotkeyModifier, deviceUID: String, deviceName: String? = nil) {
        self.id = id
        self.modifier = modifier
        self.deviceUID = deviceUID
        self.deviceName = deviceName
    }
}

extension HotkeyBinding {
    /// Lenient decode (mirrors `RouteConfig`): a binding saved before `deviceName`
    /// existed keeps loading, and a malformed entry defaults rather than throwing —
    /// which would wipe every binding. Declared in an extension so the struct keeps its
    /// memberwise-style initializer.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id         = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        modifier   = try c.decodeIfPresent(HotkeyModifier.self, forKey: .modifier) ?? .rightOption
        deviceUID  = try c.decodeIfPresent(String.self, forKey: .deviceUID) ?? ""
        deviceName = try c.decodeIfPresent(String.self, forKey: .deviceName)
    }
}
