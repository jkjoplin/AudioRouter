import SwiftUI
import AppKit

/// The SwiftUI menu-bar application. Launched (without `@main`) by
/// `AudioRouterLauncher` when the process is started with no CLI arguments.
struct AudioRouterUIApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var store = AppStore.shared

    var body: some Scene {
        MenuBarExtra {
            MenuBarView()
                .environment(store)
                .tint(Brand.accent)
        } label: {
            // A wrapper view so the menu-bar label (rendered at launch) can register the
            // `openWindow` action with the store — the bridge the first-run open needs,
            // since `openWindow` is only reachable from within a SwiftUI view.
            MenuBarLabel()
                .environment(store)
        }
        .menuBarExtraStyle(.window)

        Window("Audio Router", id: WindowID.main) {
            MainWindowView()
                .environment(store)
                .tint(Brand.accent)
                .frame(minWidth: 900, minHeight: 620)
                // First-run setup guide, presented over the main window (bootstrap opens
                // the window via the same openWindow bridge the #48 first-run flow uses).
                // Any dismissal — Finish or escape — routes through `completeOnboarding`
                // so the guide never re-nags; `AppStore.restartOnboarding()` re-runs it.
                .sheet(isPresented: Binding(
                    get: { store.isOnboardingPresented },
                    set: { shown in
                        if shown {
                            store.isOnboardingPresented = true
                        } else {
                            store.completeOnboarding()
                        }
                    }
                )) {
                    OnboardingView()
                        .environment(store)
                        .tint(Brand.accent)
                }
        }
        .defaultSize(width: 1080, height: 760)
        .windowResizability(.contentMinSize)

        Settings {
            SettingsView()
                .environment(store)
                .tint(Brand.accent)
        }
    }
}

enum WindowID {
    static let main = "main"
}

/// The menu-bar icon, plus the launch-time hook that hands the store an `openWindow`
/// bridge (used by the first-run "show the main window" flow). The label renders as
/// soon as the icon appears, so `onAppear` fires at launch without opening the dropdown.
private struct MenuBarLabel: View {
    @Environment(AppStore.self) private var store
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        // The status-item glyph itself stays the template `NSImage` (macOS tints template
        // images, so a red "recording" overlay would violate the template contract). The
        // visible recording indicator lives in the dropdown; here we only reflect the
        // recording state to VoiceOver, which carries no colour.
        Image(nsImage: BrandAssets.menuBarIcon)
            .accessibilityLabel(store.anyRecording ? "Audio Router — recording" : "Audio Router")
            .onAppear { store.registerOpenMainWindow { openMainWindow(openWindow) } }
    }
}

/// Runs launch-time bootstrap (permissions, saved routes, hotkey tap) at
/// `applicationDidFinishLaunching`, which a `MenuBarExtra`'s lazily-built content
/// view would otherwise delay until the first menu open.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// URLs delivered before `applicationDidFinishLaunching` (a deep link can *launch*
    /// the app, and AppKit hands it over before bootstrap has restored any routes —
    /// handling it immediately would see an empty router and drop the request).
    private var pendingURLs: [URL] = []
    private var bootstrapped = false

    /// Refuse to run as a second instance. LaunchServices normally prevents this, but a
    /// direct exec / `open -n` / a mid-upgrade relaunch can still double-launch — and two
    /// instances fight over the control socket and each other's taps (seen live during
    /// the v1.0.0 TCC bring-up). The older instance wins; this one defers to it.
    func applicationWillFinishLaunching(_ notification: Notification) {
        guard let bundleID = Bundle.main.bundleIdentifier else { return }  // bare `swift run`
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
        if let other = others.first {
            other.activate()
            NSApp.terminate(nil)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppStore.shared.bootstrap()
        bootstrapped = true
        let queued = pendingURLs
        pendingURLs.removeAll()
        for url in queued { URLCommandRouter.handle(url, store: AppStore.shared) }
        startDockPresenceTracking()
        // Wake a parked route the moment its app launches (issue #73): the launch lands
        // seconds before any playback can, so the IOProc is reading the tap — and the
        // mute is therefore enforced — from the app's very first audio buffer.
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(routedAppDidLaunch(_:)),
            name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        // A person double-clicking the app expects a window, not just a new menu-bar
        // icon (confirmed confusing in first-install feedback). Login-item launches
        // stay silent — auto-opening a window at every login would be the opposite
        // annoyance. Idempotent with the first-run/onboarding open in bootstrap.
        if !Self.launchedAsLoginItem {
            AppStore.shared.requestMainWindow()
        }
    }

    /// Whether this launch came from `SMAppService` login-item registration, detected via
    /// the launch Apple event's `keyAELaunchedAsLogInItem` property — the documented
    /// signal (the process argv/env carry nothing usable).
    private static var launchedAsLoginItem: Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              event.eventID == kAEOpenApplication else { return false }
        return event.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
    }

    /// Finder/Dock re-activation of the already-running app (the second double-click):
    /// surface the main window instead of doing nothing — without this, re-opening a
    /// menu-bar app is indistinguishable from the launch having failed.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        AppStore.shared.requestMainWindow()
        return false
    }

    @objc private func routedAppDidLaunch(_ note: Notification) {
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              let bundleID = app.bundleIdentifier else { return }
        AppStore.shared.router.handleAppLaunched(bundleID: bundleID)
    }

    // MARK: - Dock presence (menu-bar app, but visible in the Dock while a window is open)

    /// A menu-bar app that opens a real window but never appears in the Dock or the
    /// ⌘-Tab switcher reads as broken (first-install feedback). Flip the activation
    /// policy to `.regular` while any standard window is visible and back to
    /// `.accessory` when the last one closes — `LSUIElement` still keeps the *launch*
    /// Dock-free, so a login-item start stays invisible until a window opens.
    /// Selector-based observers (not the block API): NSWindow notifications post on the
    /// main thread, and ObjC selector dispatch onto this `@MainActor` class sidesteps
    /// the block API's Sendable friction with the non-Sendable `Notification`/`NSWindow`.
    private func startDockPresenceTracking() {
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(dockTrackingWindowBecameKey(_:)),
                           name: NSWindow.didBecomeKeyNotification, object: nil)
        center.addObserver(self, selector: #selector(dockTrackingWindowWillClose(_:)),
                           name: NSWindow.willCloseNotification, object: nil)
    }

    @objc private func dockTrackingWindowBecameKey(_ note: Notification) {
        guard let window = note.object as? NSWindow, Self.countsForDock(window),
              NSApp.activationPolicy() != .regular else { return }
        NSApp.setActivationPolicy(.regular)
        // Re-assert focus: the policy switch can drop key status mid-flip.
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    @objc private func dockTrackingWindowWillClose(_ note: Notification) {
        guard let window = note.object as? NSWindow, Self.countsForDock(window) else { return }
        // The closing window is still in NSApp.windows here — recount on the next
        // runloop turn, when the close has landed.
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                let anyLeft = NSApp.windows.contains { $0.isVisible && Self.countsForDock($0) }
                if !anyLeft, NSApp.activationPolicy() != .accessory {
                    NSApp.setActivationPolicy(.accessory)
                }
            }
        }
    }

    /// Standard user-facing windows only: the main window, Settings, and any future
    /// document-ish window. Excludes panels (the HUD, the menu-bar dropdown) and
    /// anything borderless/elevated.
    private static func countsForDock(_ window: NSWindow) -> Bool {
        !(window is NSPanel) && window.styleMask.contains(.titled) && window.level == .normal
    }

    func applicationWillTerminate(_ notification: Notification) {
        AppStore.shared.shutdownForTermination()
    }

    /// `audiorouter://` deep links (Shortcuts "Open URL", `open` from a script, etc.).
    /// `MenuBarExtra` scenes don't expose `.onOpenURL`, so the app-delegate hook is the
    /// reachable entry point; each URL maps to the same control-channel verb surface.
    func application(_ application: NSApplication, open urls: [URL]) {
        guard bootstrapped else { pendingURLs.append(contentsOf: urls); return }
        for url in urls { URLCommandRouter.handle(url, store: AppStore.shared) }
    }
}

/// Brings the main window forward from an accessory (menu-bar) app, which
/// `openWindow` alone will not do.
@MainActor
func openMainWindow(_ openWindow: OpenWindowAction) {
    openWindow(id: WindowID.main)
    NSApp.activate(ignoringOtherApps: true)
}
