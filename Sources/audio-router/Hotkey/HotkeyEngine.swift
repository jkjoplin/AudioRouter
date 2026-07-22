import AppKit
import CoreAudio
import os.log

/// Owns the `MediaKeyTap` and turns volume-key presses into volume changes on the
/// device bound to the held modifier. Tries the device's hardware volume first and
/// falls back to a per-device software gain multiplier (applied to the routes that
/// target the device) when the hardware exposes no settable volume.
///
/// The tap is installed on the main run loop, so its callback runs on the main
/// thread; this class is `@MainActor` and uses `assumeIsolated` at that one hop.
@MainActor
final class HotkeyEngine {
    /// Notifies the UI to flash the HUD. `level` is 0...1; `muted` reflects state.
    var onVolumeChange: ((_ deviceName: String, _ level: Float, _ muted: Bool) -> Void)?

    /// Notifies the UI which binding just fired (by id), so the Hotkeys pane can flash a
    /// brief "triggered" confirmation on the matching row. Fires on the main thread from
    /// the key handler (the tap runs on the main run loop via `assumeIsolated`).
    var onBindingTriggered: ((_ bindingID: UUID) -> Void)?

    private let logger = Logger(subsystem: "audio-router", category: "HotkeyEngine")
    private let tap = MediaKeyTap()
    private weak var router: AudioRouter?
    private var bindings: [HotkeyBinding] = []
    private var lastSoftwareVolume: [String: Float] = [:] // uid -> pre-mute software level
    private var watchdog: Timer?

    var isActive: Bool { tap.isRunning }

    func configure(router: AudioRouter) { self.router = router }

    func updateBindings(_ bindings: [HotkeyBinding]) { self.bindings = bindings }

    /// Installs the tap (no-op if already running or Accessibility not granted).
    /// Returns whether the tap is now active.
    @discardableResult
    func start() -> Bool {
        tap.handler = { [weak self] key, keyDown, rawFlags in
            MainActor.assumeIsolated {
                self?.handle(key: key, keyDown: keyDown, rawFlags: rawFlags) ?? false
            }
        }
        let ok = tap.start()
        if ok, watchdog == nil {
            watchdog = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tap.reenableIfNeeded() }
            }
        }
        return ok
    }

    func stop() {
        watchdog?.invalidate(); watchdog = nil
        tap.stop()
    }

    /// Periodic health check: install the tap if Accessibility was just granted,
    /// otherwise re-arm it if macOS disabled it.
    func reconcile() {
        if !tap.isRunning {
            if Permissions.hasAccessibilityPermission { _ = start() }
        } else {
            tap.reenableIfNeeded()
        }
    }

    // MARK: - Key handling (main thread)

    /// Returns true to swallow the event (a bound modifier is held), false to let
    /// the system perform its normal volume behavior.
    private func handle(key: MediaKey, keyDown: Bool, rawFlags: UInt64) -> Bool {
        guard let binding = bindings.first(where: { $0.modifier.matches(rawFlags: rawFlags) }) else {
            return false
        }
        if keyDown {
            // Only flash the "triggered" confirmation when the binding actually did
            // something — apply() early-returns when its target device has vanished, and
            // firing the confirmation anyway would flash a dead binding as if it worked.
            if apply(key: key, deviceUID: binding.deviceUID) {
                onBindingTriggered?(binding.id)
            }
        }
        return true // swallow both the down (and its repeats) and the up edge
    }

    /// Applies `key` to the device bound by `deviceUID`. Returns whether it actually
    /// changed anything — false when the target device can't be found.
    @discardableResult
    private func apply(key: MediaKey, deviceUID: String) -> Bool {
        guard let device = DeviceManager.findDevice(uid: deviceUID) else {
            logger.notice("Hotkey target device \(deviceUID, privacy: .public) not found.")
            return false
        }
        switch key {
        case .mute:  toggleMute(device)
        case .up:    nudge(device, by: DeviceVolume.step)
        case .down:  nudge(device, by: -DeviceVolume.step)
        }
        return true
    }

    private func nudge(_ device: AudioDeviceInfo, by delta: Float) {
        // Hardware volume first (affects everything on the device, like the real keys).
        if let current = DeviceVolume.volume(device.id) {
            let newValue = max(0, min(1, current + delta))
            if DeviceVolume.setVolume(device.id, newValue) {
                onVolumeChange?(device.name, newValue, DeviceVolume.isMuted(device.id))
                return
            }
        }
        // Software fallback: scale the gain of the routes feeding this device.
        let current = router?.deviceSoftwareVolume(forUID: device.uid) ?? 1.0
        let newValue = max(0, min(1, current + delta))
        router?.setDeviceSoftwareVolume(forUID: device.uid, newValue)
        if newValue > 0 { lastSoftwareVolume[device.uid] = newValue }
        onVolumeChange?(device.name, newValue, newValue == 0)
    }

    private func toggleMute(_ device: AudioDeviceInfo) {
        // Hardware mute first.
        let target = !DeviceVolume.isMuted(device.id)
        if DeviceVolume.control(device.id) != .none || DeviceVolume.isMuted(device.id) {
            if DeviceVolume.setMuted(device.id, target) {
                let level = DeviceVolume.volume(device.id) ?? (target ? 0 : 1)
                onVolumeChange?(device.name, level, target)
                return
            }
        }
        // Software mute: drop the device software volume to 0 and back.
        let current = router?.deviceSoftwareVolume(forUID: device.uid) ?? 1.0
        if current > 0 {
            lastSoftwareVolume[device.uid] = current
            router?.setDeviceSoftwareVolume(forUID: device.uid, 0)
            onVolumeChange?(device.name, 0, true)
        } else {
            let restore = lastSoftwareVolume[device.uid] ?? 1.0
            router?.setDeviceSoftwareVolume(forUID: device.uid, restore)
            onVolumeChange?(device.name, restore, false)
        }
    }
}
