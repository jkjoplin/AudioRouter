import AppKit
import SwiftUI
import Darwin

/// `audio-router ui-snapshot`: renders the real menu, Mixer, and Assistant screens with demo
/// routes and assistant state to PNGs, in light and dark. Runs in the same isolated preview
/// mode as `assistant-preview` (temporary settings, no bootstrap, no taps, no control
/// socket), so it is safe beside a running copy of the app. A design-review tool: it shows
/// layout and states, not routed audio.
@MainActor
enum UISnapshot {
    static func run() {
        setenv("AUDIO_ROUTER_PREVIEW", "1", 1)
        setenv("AUDIO_ROUTER_SNAPSHOT", "1", 1)
        if ProcessInfo.processInfo.environment["AUDIO_ROUTER_SUPPORT_DIR"] == nil {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("audio-router-ui-snapshot")
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            setenv("AUDIO_ROUTER_SUPPORT_DIR", dir.path, 1)
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        let out = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".build/ui-snapshots")
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

        let store = AppStore()
        seed(store)

        for (label, name) in [("light", NSAppearance.Name.aqua), ("dark", NSAppearance.Name.darkAqua)] {
            let appearance = NSAppearance(named: name)!
            render(MenuBarView(), store: store, width: 360, height: nil, appearance: appearance,
                   to: out.appendingPathComponent("menu-\(label).png"))
            store.selectedMainPane = .routes
            render(MainWindowView(), store: store, width: 1100, height: 900, appearance: appearance,
                   to: out.appendingPathComponent("mixer-\(label).png"))
            for pane in [MainWindowView.Pane.hotkeys, .permissions] {
                store.selectedMainPane = pane
                render(MainWindowView(), store: store, width: 1100, height: 760, appearance: appearance,
                       to: out.appendingPathComponent("\(pane.title.lowercased().replacingOccurrences(of: " ", with: "-"))-\(label).png"))
            }
            store.selectedMainPane = .listening
            for tab in AssistantTab.allCases {
                store.assistantTab = tab
                render(MainWindowView(), store: store, width: 1100, height: 900, appearance: appearance,
                       to: out.appendingPathComponent("assistant-\(tab.rawValue)-\(label).png"))
            }
            if let tuned = store.router.routes.first(where: { $0.eqEnabled }) {
                render(RouteTuningPopover(route: tuned), store: store, width: 340, height: nil, appearance: appearance,
                       to: out.appendingPathComponent("eq-\(label).png"))
            }
            render(AddAppSheet(), store: store, width: 560, height: 640, appearance: appearance,
                   to: out.appendingPathComponent("add-app-\(label).png"))
            if let decision = store.listening.decisions.first(where: { $0.action == .suggest }) {
                render(ListeningSuggestionCard(assistant: store.listening, decision: decision, shownAt: Date(), onClose: {}),
                       store: store, width: 400, height: nil, appearance: appearance,
                       to: out.appendingPathComponent("suggestion-\(label).png"))
            }
        }
        print("✅ UI snapshots in \(out.path)")
        exit(0)
    }

    private static func render<V: View>(_ view: V, store: AppStore, width: CGFloat, height: CGFloat?,
                                        appearance: NSAppearance, to url: URL) {
        // cacheDisplay draws the view, not the window, so paint the window color in.
        let host = NSHostingView(rootView: view.environment(store).tint(Brand.accent)
            .background(Color(nsColor: .windowBackgroundColor)))
        host.frame = NSRect(x: 0, y: 0, width: width, height: height ?? 400)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = appearance
        window.backgroundColor = .windowBackgroundColor
        window.contentView = host
        pump(0.4)
        if height == nil {
            let fitting = host.fittingSize
            window.setContentSize(NSSize(width: width, height: fitting.height))
            host.frame = NSRect(origin: .zero, size: NSSize(width: width, height: fitting.height))
        }
        pump(0.8)
        host.layoutSubtreeIfNeeded()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        appearance.performAsCurrentDrawingAppearance { host.cacheDisplay(in: host.bounds, to: rep) }
        if let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: url)
            print("  \(url.lastPathComponent)")
        }
        window.contentView = nil
    }

    private static func pump(_ seconds: TimeInterval) {
        let until = Date().addingTimeInterval(seconds)
        while Date() < until {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
    }

    // MARK: Demo data

    private static func seed(_ store: AppStore) {
        store.refreshDevices()
        let devices = store.devices.filter { $0.isAlive }
        let builtIn = devices.first { $0.isBuiltIn } ?? devices.first
        let external = devices.filter { !$0.isBuiltIn }
        let speakers = external.first ?? builtIn
        let second = external.dropFirst().first ?? builtIn
        guard let builtIn, let speakers, let second else { return }

        // Prefer media-ish apps that are actually running so icons and "running" states are real.
        let running = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular }
            .compactMap { app -> (String, String)? in
                guard let id = app.bundleIdentifier, let name = app.localizedName,
                      !ListeningAppCatalog.isRouter(id) else { return nil }
                return (id, name)
            }
        let preferred = ["com.spotify.client", "com.apple.Music", "com.apple.Safari", "com.google.Chrome",
                         "com.tinyspeck.slackmacgap", "us.zoom.xos", "com.hnc.Discord", "com.apple.Podcasts"]
        var picks = preferred.compactMap { id in running.first { $0.0.lowercased() == id.lowercased() } }
        for app in running where picks.count < 4 && !picks.contains(where: { $0.0 == app.0 }) { picks.append(app) }
        picks = Array(picks.prefix(4))
        // One configured route whose app is closed, to show the idle state.
        let closed = [("com.apple.Music", "Music"), ("com.apple.podcasts", "Podcasts"), ("com.apple.TV", "TV")]
            .first { c in !running.contains { $0.0.lowercased() == c.0.lowercased() } }

        func route(_ id: String, _ name: String, to device: AudioDeviceInfo, volume: Float,
                   muted: Bool = false, ducked: Bool = false, boost: Bool = false, eq: Bool = false,
                   secondary: AudioDeviceInfo? = nil, level: Float) -> AudioRouter.ActiveRoute {
            let engine = RouteEngine(processObjectIDs: [], name: "snapshot-\(name)",
                                     mode: .route(outputUID: device.uid, secondaryUID: secondary?.uid))
            engine.setPreviewLevel(level)
            return AudioRouter.ActiveRoute(appIdentifier: id, bundleID: id, displayName: name, targetDevice: device,
                                           secondaryDevice: secondary, secondaryIntentUID: secondary?.uid,
                                           secondaryIntentName: secondary?.name, volume: volume, allowBoost: boost,
                                           isMuted: muted, isDucked: ducked, balance: 0, eqEnabled: eq,
                                           eqLow: eq ? 3 : 0, eqMid: 0, eqHigh: eq ? -2 : 0,
                                           tapPIDs: [], isWebApp: false, followsSystemDefault: false, engine: engine)
        }

        var routes: [AudioRouter.ActiveRoute] = []
        var playing: [AudioProcessInfo] = []
        for (i, app) in picks.enumerated() {
            let plays = i < 2
            switch i {
            case 0: routes.append(route(app.0, app.1, to: speakers, volume: 0.72, eq: true, level: 0.18))
            case 1: routes.append(route(app.0, app.1, to: builtIn, volume: 0.45, secondary: second == builtIn ? nil : second, level: 0.09))
            case 2: routes.append(route(app.0, app.1, to: speakers, volume: 1.35, muted: false, boost: true, level: 0))
            default: routes.append(route(app.0, app.1, to: second, volume: 0.6, muted: true, level: 0))
            }
            if plays {
                playing.append(AudioProcessInfo(processObjectID: 0, pid: 0, name: app.1, bundleID: app.0))
            }
        }
        if let closed { routes.append(route(closed.0, closed.1, to: speakers, volume: 0.8, level: 0)) }
        store.router.installPreviewRoutes(routes)
        store.router.currentAudioProcesses = playing
        store.saveProfile(named: "Desk")

        // Assistant: roles mapped onto this Mac's real outputs.
        var config = ListeningConfiguration()
        config.enabled = true
        config.profiles = [.desk, ListeningProfile(id: "couch", name: "Couch", musicOutput: .display,
                                                   speechOutput: .display, callOutput: .headphones, callFallback: .builtIn)]
        config.devices = devices.enumerated().map { i, d in
            var pref = OutputPreference(id: d.uid, name: d.name)
            if d.uid == builtIn.uid { pref.role = .builtIn; pref.approved = true }
            else if d.uid == speakers.uid { pref.role = .speakers; pref.approved = true; pref.name = "Desk Speakers" }
            else if d.outputRoleHint == .display { pref.role = .display; pref.approved = false }
            else if i % 2 == 0 { pref.role = .headphones; pref.approved = true }
            return pref
        }
        config.rules = [RememberedOutput(sourceID: "com.spotify.client", sourceName: "Spotify", kind: .music,
                                         profileID: "desk", deviceUID: speakers.uid, deviceName: "Desk Speakers")]
        config.trustedVoiceSources = ["com.openai.chat"]
        let now = Date()
        let first = picks.first ?? ("com.spotify.client", "Spotify")
        let sources = [
            ListeningSource(id: first.0.lowercased(), name: first.1, purpose: .music, runningOutput: true),
            ListeningSource(id: "com.apple.safari", name: "Safari", purpose: .mixed, runningOutput: true),
            ListeningSource(id: "us.zoom.xos", name: "zoom.us", purpose: .calls, runningInput: true, runningOutput: true),
        ]
        let evidence: [String: ListeningEvidence] = [
            first.0.lowercased(): ListeningEvidence(kind: .music, score: 0.94, since: now.addingTimeInterval(-40),
                                                    updated: now, label: "music"),
            "com.apple.safari": ListeningEvidence(kind: .speech, score: 0.78, since: now.addingTimeInterval(-6),
                                                  updated: now, label: "speech"),
        ]
        let decisions = [
            ListeningDecision(sourceID: first.0.lowercased(), sourceName: first.1, kind: .music, score: 0.94,
                              targetUID: speakers.uid, action: .keep, reason: "Already on the preferred output."),
            ListeningDecision(sourceID: "com.apple.safari", sourceName: "Safari", kind: .speech, score: 0.78,
                              targetUID: builtIn.uid, action: .suggest,
                              reason: "A profile preference fits. Review this first choice."),
            ListeningDecision(sourceID: "us.zoom.xos", sourceName: "zoom.us", kind: .unknown, score: 0,
                              action: .keep, reason: "Call output follows the call policy."),
        ]
        let advice = ["com.apple.safari": ListeningProviderAdvice(
            provider: "joey-1", action: .suggest, targetUID: builtIn.uid, confidence: 0.71,
            inferenceMilliseconds: 182, observedAt: now, reason: "spoken media matches the speech role")]
        store.listening.installPreview(
            configuration: config, sources: sources, evidence: evidence, decisions: decisions,
            history: ["Moved \(first.1) to Desk Speakers · music, 94/100",
                      "Kept current output for this playback.",
                      "Call ended · restored \(first.1)",
                      "Call started · zoom.us has active audio input"],
            onCall: false, callDetail: "No conversation detected", advice: advice)
    }
}
