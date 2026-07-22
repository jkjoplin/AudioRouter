import CoreAudio
import Foundation

/// Watches Core Audio's system device list (`kAudioHardwarePropertyDevices`) and
/// invokes a handler whenever devices are added or removed, so routes can be
/// rebuilt when their target output device reconnects (and suspended when it
/// disappears).
///
/// The listener is registered on `DispatchQueue.main`, so the handler always runs
/// on the main thread; it is therefore safe to touch `@MainActor` state from it.
///
/// Note that creating/destroying our own private routing aggregates also trips
/// this property, so the handler must be treated as a coarse "something changed"
/// signal — reconcile idempotently rather than assuming a real hot-plug occurred.
/// `DeviceManager.listOutputDevices()` hides those aggregates, so a reconcile that
/// diffs the *output-device* UID set sees no change when we build a route.
final class DeviceListMonitor {
    private var address = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDevices,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    private var listenerBlock: AudioObjectPropertyListenerBlock?

    /// Registers the listener (no-op if already running). `onChange` is invoked on
    /// the main thread for every device-list change.
    func start(onChange: @escaping @MainActor () -> Void) {
        guard listenerBlock == nil else { return }
        // Capturing a `@MainActor` closure (which is Sendable) keeps this block
        // free of non-Sendable captures; `assumeIsolated` is valid because the
        // listener is dispatched on the main queue.
        let block: AudioObjectPropertyListenerBlock = { _, _ in
            MainActor.assumeIsolated { onChange() }
        }
        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &address, DispatchQueue.main, block)
        if status == noErr {
            listenerBlock = block
        }
    }

    func stop() {
        guard let block = listenerBlock else { return }
        AudioObjectRemovePropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &address, DispatchQueue.main, block)
        listenerBlock = nil
    }

    deinit { stop() }
}

/// Watches the system default output device (`kAudioHardwarePropertyDefaultOutputDevice`)
/// and invokes a handler whenever it changes, so "follow system default" routes
/// (`RouteConfig.systemDefaultUID`) can be rebuilt onto the new default. Mirrors
/// `DeviceListMonitor`: the listener is registered on `DispatchQueue.main`, so the
/// handler always runs on the main thread and may touch `@MainActor` state.
///
/// A default change is a user action (choosing a new output, or macOS switching after a
/// disconnect), so — unlike the coarse device-list signal — the handler is meant to act
/// on it directly; no rate-limiting is needed. Creating our own private aggregates does
/// not change the default output, so this never self-triggers.
final class DefaultOutputMonitor {
    private var address = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    private var listenerBlock: AudioObjectPropertyListenerBlock?

    /// Registers the listener (no-op if already running). `onChange` is invoked on the
    /// main thread for every default-output-device change.
    func start(onChange: @escaping @MainActor () -> Void) {
        guard listenerBlock == nil else { return }
        let block: AudioObjectPropertyListenerBlock = { _, _ in
            MainActor.assumeIsolated { onChange() }
        }
        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &address, DispatchQueue.main, block)
        if status == noErr {
            listenerBlock = block
        }
    }

    func stop() {
        guard let block = listenerBlock else { return }
        AudioObjectRemovePropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &address, DispatchQueue.main, block)
        listenerBlock = nil
    }

    deinit { stop() }
}
