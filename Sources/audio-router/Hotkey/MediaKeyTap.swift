import Cocoa
import CoreGraphics
import IOKit.hidsystem // NX_KEYTYPE_SOUND_UP/DOWN/MUTE, NX_SYSDEFINED
import os.log

enum MediaKey {
    case up, down, mute
}

/// Intercepts the hardware keyboard volume keys (volume up / down / mute) with a
/// session-level `CGEventTap` and lets a handler decide, per key press, whether to
/// swallow the event (repurpose it) or pass it through to the system.
///
/// Why a consuming `CGEventTap` and not an `NSEvent` monitor: only a `.defaultTap`
/// that returns `nil` can SUPPRESS the system volume change. That requires
/// **Accessibility** permission (Input Monitoring alone can observe but not
/// suppress). The media keys arrive as `NX_SYSDEFINED` (type 14) events, subtype 8,
/// with the keycode and key state packed into `NSEvent.data1`.
final class MediaKeyTap {
    /// Decide what to do with a volume-key event. `keyDown` is true on press (and
    /// auto-repeat), false on release. `rawFlags` is the `CGEventFlags` bitfield at
    /// the moment of the event (used to detect which side modifier is held).
    /// Return `true` to swallow the event, `false` to let the system handle it.
    var handler: ((_ key: MediaKey, _ keyDown: Bool, _ rawFlags: UInt64) -> Bool)?

    private let logger = Logger(subsystem: "audio-router", category: "MediaKeyTap")
    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?

    private static let sysDefined = CGEventType(rawValue: 14)! // NX_SYSDEFINED
    private static let mediaKeysSubtype = 8                    // kSystemDefinedEventMediaKeys

    var isRunning: Bool { tap != nil }

    /// Installs the tap on the current run loop. Requires Accessibility permission;
    /// returns false (without prompting here) if the tap could not be created.
    @discardableResult
    func start() -> Bool {
        guard tap == nil else { return true }
        guard AXIsProcessTrusted() else {
            logger.notice("MediaKeyTap: Accessibility not granted; tap not installed.")
            return false
        }

        let mask = CGEventMask(1) << CGEventMask(Self.sysDefined.rawValue)
        let refcon = Unmanaged.passUnretained(self).toOpaque()

        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap, // consuming tap — required to swallow events
            eventsOfInterest: mask,
            callback: { _, type, event, refcon in
                guard let refcon else { return Unmanaged.passUnretained(event) }
                let me = Unmanaged<MediaKeyTap>.fromOpaque(refcon).takeUnretainedValue()
                return me.handle(type: type, event: event)
            },
            userInfo: refcon
        ) else {
            logger.error("MediaKeyTap: CGEvent.tapCreate failed.")
            return false
        }

        tap = port
        runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), runLoopSource, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        logger.info("MediaKeyTap installed.")
        return true
    }

    func stop() {
        if let port = tap { CGEvent.tapEnable(tap: port, enable: false) }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetCurrent(), source, .commonModes)
        }
        runLoopSource = nil
        tap = nil
    }

    /// Re-arm the tap if macOS disabled it (timeout / heavy input). Cheap to call
    /// periodically as a watchdog.
    func reenableIfNeeded() {
        guard let port = tap, !CGEvent.tapIsEnabled(tap: port) else { return }
        CGEvent.tapEnable(tap: port, enable: true)
        logger.notice("MediaKeyTap re-enabled by watchdog.")
    }

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        let passThrough = Unmanaged.passUnretained(event)

        // macOS disables a tap whose callback is too slow or during heavy input.
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let port = tap { CGEvent.tapEnable(tap: port, enable: true) }
            return passThrough
        }

        guard type == Self.sysDefined,
              let ns = NSEvent(cgEvent: event),
              ns.type == .systemDefined,
              ns.subtype.rawValue == Self.mediaKeysSubtype else {
            return passThrough
        }

        let data1 = ns.data1
        let keyCode = Int32((data1 & 0xFFFF_0000) >> 16)
        let keyFlags = data1 & 0x0000_FFFF
        let keyState = (keyFlags & 0xFF00) >> 8 // 0xA down, 0xB up
        let keyDown = keyState == 0x0A

        let mediaKey: MediaKey
        switch keyCode {
        case Int32(NX_KEYTYPE_SOUND_UP):   mediaKey = .up
        case Int32(NX_KEYTYPE_SOUND_DOWN): mediaKey = .down
        case Int32(NX_KEYTYPE_MUTE):       mediaKey = .mute
        default:
            return passThrough // brightness, play/pause, etc. — not ours
        }

        let swallow = handler?(mediaKey, keyDown, event.flags.rawValue) ?? false
        return swallow ? nil : passThrough
    }
}
