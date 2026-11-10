import AppKit
import SwiftUI
import Darwin

/// The real native screens with an isolated configuration and automation forcibly off.
/// No bootstrap, capture, hotkey interception, login item, or control socket is started.
@MainActor
enum ListeningPreview {
    private static var delegate: PreviewDelegate?
    static func run() {
        setenv("AUDIO_ROUTER_PREVIEW", "1", 1)
        if ProcessInfo.processInfo.environment["AUDIO_ROUTER_SUPPORT_DIR"] == nil {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("audio-router-listening-preview")
            setenv("AUDIO_ROUTER_SUPPORT_DIR", directory.path, 1)
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let store = AppStore()
        store.selectedMainPane = .listening
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1040, height: 800),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "Audio Router — Preview (automation disabled)"
        window.contentView = NSHostingView(rootView: MainWindowView().environment(store).tint(Brand.accent))
        window.minSize = NSSize(width: 800, height: 620)
        let delegate = PreviewDelegate()
        self.delegate = delegate; window.delegate = delegate
        window.center(); window.makeKeyAndOrderFront(nil)
        app.activate(ignoringOtherApps: true)
        app.run()
    }
}

@MainActor
private final class PreviewDelegate: NSObject, NSWindowDelegate {
    func windowWillClose(_ notification: Notification) { NSApplication.shared.terminate(nil) }
}
