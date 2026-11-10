import CoreAudio
import Foundation
import AppKit  // For NSRunningApplication to resolve nice names + bundle IDs reliably
import Darwin  // proc_pidpath, to attribute a helper process to its owning .app

/// Simple model for a process that is (or was recently) producing audio.
/// Includes the HAL process *object ID* (AudioObjectID) which is what CATapDescription inits require (not the Unix pid).
struct AudioProcessInfo: Sendable {
    let processObjectID: AudioObjectID
    let pid: pid_t
    let name: String
    let bundleID: String?
    /// For a Safari web-app's WebKit helper — the GPU/media process that actually plays
    /// the audio, which the OS names "<App> Graphics and Media" but gives the *generic*
    /// bundle id `com.apple.WebKit.GPU` — the owning web app's clean name ("YouTube") and
    /// its *unique* `com.apple.Safari.WebApp.<UUID>` bundle id. nil for ordinary processes.
    /// This lets the UI show one clean "YouTube" entry instead of the bare helper, and lets
    /// routes key on the stable web-app id rather than the shared helper id.
    var webAppName: String?
    var webAppBundleID: String?

    /// What to show in lists: the owning web app's name when this is a web-app helper,
    /// else the raw process name.
    var displayName: String { webAppName ?? name }

    /// True when this audio process belongs to a standalone Safari web app (a running
    /// `com.apple.Safari.WebApp.<UUID>` shell was found for it) — as opposed to a plain
    /// Safari browser tab's helper, which has no such shell and isn't separately routable.
    var isWebApp: Bool { webAppBundleID != nil }
}

/// Detects processes that currently have active audio output using the Core Audio HAL
/// process object list (available on macOS 14.2+ alongside the tap APIs).
enum ProcessDetector {

    /// Enumerate ALL process objects, including input-only apps. Filtering through the
    /// playing-output list would miss a muted or listening-only call. No mic samples read.
    static func listeningSources(purposes: [String: SourcePurpose]) -> [ListeningSource] {
        var grouped: [String: ListeningSource] = [:]
        for object in getProcessObjectList() {
            guard let pid = getPID(for: object), pid > 0,
                  pid != ProcessInfo.processInfo.processIdentifier else { continue }
            let input = CA.read(object, CA.address(kAudioProcessPropertyIsRunningInput), default: UInt32(0)) == 1
            let output = isRunningOutput(object)
            guard input || output else { continue }
            let info = resolveInfo(for: object, pid: pid)
            guard let originalID = info.webAppBundleID ?? info.bundleID else { continue }
            let id = (chromiumBrowserBundleID(forWebApp: originalID) ?? originalID).lowercased()
            // Generic WebKit identity cannot safely select one web app or tab.
            guard id != "com.apple.webkit.gpu", !ListeningAppCatalog.isRouter(id) else { continue }
            let name = info.displayName
            var source = grouped[id] ?? ListeningSource(id: id, name: name,
                purpose: purposes[id] ?? ListeningAppCatalog.purpose(id: id, name: name))
            source.runningInput = source.runningInput || input
            source.runningOutput = source.runningOutput || output
            source.processObjects.append(object)
            source.processIDs.append(pid)
            grouped[id] = source
        }
        return grouped.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Returns processes that report `kAudioProcessPropertyIsRunningOutput`.
    static func listAudioProcesses() -> [AudioProcessInfo] {
        let processObjectIDs = getProcessObjectList()
        guard !processObjectIDs.isEmpty else { return [] }

        var results: [AudioProcessInfo] = []

        for procObjID in processObjectIDs {
            guard isRunningOutput(procObjID) else { continue }

            if let pid = getPID(for: procObjID), pid > 0 {
                let info = resolveInfo(for: procObjID, pid: pid)
                // Dedup by pid in case of multiple objects
                if !results.contains(where: { $0.pid == pid }) {
                    results.append(info)
                }
            }
        }

        // Sort by name for nicer output
        return results.sorted { $0.name.lowercased() < $1.name.lowercased() }
    }

    // MARK: - Private CoreAudio queries

    private static func getProcessObjectList() -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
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
        guard status == noErr, dataSize > 0 else { return [] }

        let count = Int(dataSize) / MemoryLayout<AudioObjectID>.size
        var ids = [AudioObjectID](repeating: 0, count: count)

        status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize,
            &ids
        )
        guard status == noErr else { return [] }

        return ids
    }

    private static func isRunningOutput(_ processObjectID: AudioObjectID) -> Bool {
        var isRunning: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)

        // The exact selector name in headers is often referenced as kAudioProcessPropertyIsRunningOutput
        // (sometimes abbreviated "piro" in community code). Use the symbol directly.
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyIsRunningOutput,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        let status = AudioObjectGetPropertyData(processObjectID, &address, 0, nil, &size, &isRunning)
        return status == noErr && isRunning != 0
    }

    private static func getPID(for processObjectID: AudioObjectID) -> pid_t? {
        var pid: pid_t = 0
        var size = UInt32(MemoryLayout<pid_t>.size)

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyPID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        let status = AudioObjectGetPropertyData(processObjectID, &address, 0, nil, &size, &pid)
        return status == noErr ? pid : nil
    }

    // MARK: - Resolution using AppKit (best names + bundle IDs)

    private static func resolveInfo(for processObjectID: AudioObjectID, pid: pid_t) -> AudioProcessInfo {
        if let app = NSRunningApplication(processIdentifier: pid) {
            let displayName = app.localizedName ?? app.bundleIdentifier ?? "pid-\(pid)"
            var info = AudioProcessInfo(
                processObjectID: processObjectID,
                pid: pid,
                name: displayName,
                bundleID: app.bundleIdentifier
            )
            attachWebAppIdentity(to: &info)
            if !info.isWebApp, let owner = owningApp(forPID: pid), let ownerID = owner.bundleID {
                return AudioProcessInfo(processObjectID: processObjectID, pid: pid,
                                        name: owner.name, bundleID: ownerID)
            }
            return info
        }

        // No app of its own — a helper/XPC process such as Chrome's audio service. Attribute
        // it to the owning application on its executable path, so "Google Chrome Helper" is
        // reported as "Google Chrome" / com.google.Chrome. That is also the only granularity
        // at which Chromium audio can be tapped at all: every tab and installed web app shares
        // that one audio-service process, so a route on it routes the whole browser.
        if let owner = owningApp(forPID: pid) {
            return AudioProcessInfo(processObjectID: processObjectID, pid: pid,
                                    name: owner.name, bundleID: owner.bundleID)
        }

        // Last resort: sysctl comm name or "pid-xxx".
        let name = processNameFallback(pid: pid) ?? "pid-\(pid)"
        return AudioProcessInfo(processObjectID: processObjectID, pid: pid, name: name, bundleID: nil)
    }

    /// The owning application for a helper/XPC `pid` that has no `NSRunningApplication`
    /// identity of its own, derived from the outermost `.app` bundle on its executable path.
    /// Maps Chrome's "Google Chrome Helper" audio service →
    /// ("Google Chrome", "com.google.Chrome"). Returns nil for processes not inside an `.app`
    /// (daemons, system XPC services), which then fall back to the sysctl comm name.
    private static func owningApp(forPID pid: pid_t) -> (name: String, bundleID: String?)? {
        guard let path = executablePath(forPID: pid) else { return nil }
        var appURL: URL?
        var cursor = URL(fileURLWithPath: path)
        while cursor.pathComponents.count > 1 {
            if cursor.pathExtension == "app" { appURL = cursor }  // keep the highest .app ancestor
            cursor = cursor.deletingLastPathComponent()
        }
        guard let appURL else { return nil }
        let raw = FileManager.default.displayName(atPath: appURL.path)
        let name = raw.hasSuffix(".app") ? String(raw.dropLast(4)) : raw
        return (name, Bundle(url: appURL)?.bundleIdentifier)
    }

    private static func executablePath(forPID pid: pid_t) -> String? {
        var buf = [UInt8](repeating: 0, count: 4096)
        let n = proc_pidpath(pid, &buf, UInt32(buf.count))
        guard n > 0 else { return nil }
        return String(decoding: buf.prefix(Int(n)), as: UTF8.self)
    }

    // MARK: - Safari web-app re-attribution

    /// A Safari "Add to Dock" web app runs as several WebKit XPC helpers that the OS names
    /// "<App> <Role>" — e.g. "YouTube Graphics and Media" (the GPU/media process, which is
    /// the one that actually plays audio), "YouTube Web Content", "YouTube Networking". All
    /// carry a *generic* bundle id (`com.apple.WebKit.GPU` …) shared with every other web app
    /// and Safari tab, so the helper alone can't identify the web app. We strip the known role
    /// suffix to recover the app name ("YouTube") and pair it with the running web-app *shell*
    /// (a real app: name "YouTube", bundle id `com.apple.Safari.WebApp.<UUID>`, in
    /// ~/Applications). That shell is the stable, per-web-app identity routes should use.
    private static let webKitHelperRoleSuffixes = [
        " Graphics and Media",  // com.apple.WebKit.GPU — the audio producer
        " Web Content",         // com.apple.WebKit.WebContent
        " Networking",          // com.apple.WebKit.Networking
    ]

    private static func attachWebAppIdentity(to info: inout AudioProcessInfo) {
        guard let bundleID = info.bundleID, bundleID.hasPrefix("com.apple.WebKit.") else { return }
        guard let suffix = webKitHelperRoleSuffixes.first(where: { info.name.hasSuffix($0) }) else { return }
        let appName = String(info.name.dropLast(suffix.count))
        guard !appName.isEmpty else { return }
        info.webAppName = appName
        // Only a *standalone* web app has a com.apple.Safari.WebApp.<UUID> shell process; a
        // plain Safari tab playing the same site does not. Pairing on it keeps us from
        // treating an un-isolatable Safari tab as a routable app (isWebApp stays false).
        info.webAppBundleID = NSWorkspace.shared.runningApplications.first {
            ($0.bundleIdentifier?.hasPrefix("com.apple.Safari.WebApp.") ?? false)
                && $0.localizedName == appName
        }?.bundleIdentifier
    }

    /// Finds the live audio process for a Safari web-app identifier — either its unique
    /// `com.apple.Safari.WebApp.<UUID>` bundle id or its clean name ("YouTube"). Needed
    /// because the audio is emitted by a WebKit helper whose own (generic) bundle id won't
    /// match the web app, so a normal bundle/name search misses it.
    static func webAppAudioProcess(forIdentifier identifier: String,
                                   in procs: [AudioProcessInfo]) -> AudioProcessInfo? {
        let lower = identifier.lowercased()
        return procs.first { p in
            guard p.isWebApp else { return false }
            return p.webAppBundleID?.lowercased() == lower || p.webAppName?.lowercased() == lower
        }
    }

    // MARK: - Chromium "installed web app" (PWA) detection

    /// Chromium-family browsers whose "installed web apps" (Chrome/Edge/Brave/… PWAs) collapse
    /// to the browser. Each such app has a bundle id of the form "<browser-bundle-id>.app.<hash>"
    /// (e.g. com.google.Chrome.app.agim…). Unlike a Safari web app — which runs as its own
    /// process and *can* be isolated — a Chromium web app's audio is NOT separable from the
    /// browser: every tab and web app shares one audio-service process, so a route on one
    /// necessarily routes the whole browser. Maps bundle id → friendly name for the warning.
    private static let chromiumBrowsers: [String: String] = [
        "com.google.Chrome": "Google Chrome",
        "com.google.Chrome.canary": "Chrome Canary",
        "com.google.Chrome.beta": "Chrome Beta",
        "com.microsoft.edgemac": "Microsoft Edge",
        "com.brave.Browser": "Brave",
        "com.vivaldi.Vivaldi": "Vivaldi",
        "com.operasoftware.Opera": "Opera",
        "company.thebrowser.Browser": "Arc",
    ]

    static func isChromiumBrowser(_ id: String) -> Bool {
        chromiumBrowsers.keys.contains { $0.caseInsensitiveCompare(id) == .orderedSame }
    }

    /// If `identifier` is a Chromium installed-web-app bundle id ("<browser>.app.<hash>" for a
    /// known browser), returns the parent browser bundle id; else nil. Routes should target
    /// this id (the browser as a whole), since the web app's audio can't be isolated.
    static func chromiumBrowserBundleID(forWebApp identifier: String) -> String? {
        guard let r = identifier.range(of: ".app.", options: .backwards) else { return nil }
        let prefix = String(identifier[..<r.lowerBound])
        let hash = identifier[r.upperBound...]
        // Chromium app hashes are an unbroken run of letters/digits; reject ids with further
        // dotted components after ".app." so we don't misfire on unrelated bundle ids.
        guard !hash.isEmpty, hash.allSatisfy({ $0.isLetter || $0.isNumber }) else { return nil }
        return chromiumBrowsers[prefix] != nil ? prefix : nil
    }

    /// The friendly browser name ("Google Chrome") to warn the user with for a Chromium
    /// web-app identifier, else nil.
    static func chromiumBrowserName(forWebApp identifier: String) -> String? {
        chromiumBrowserBundleID(forWebApp: identifier).flatMap { chromiumBrowsers[$0] }
    }

    // MARK: - Communications app detection

    /// Base bundle ids of common voice/video communication apps. Routing one of these through
    /// a per-app router is usually a mistake: it interferes with the app's own audio handling
    /// and invites echo/feedback when the app shares system audio or screen-shares during a
    /// call (the routed call audio is re-captured and sent back). The picker *warns* but
    /// doesn't block — sending a chat app to a specific speaker is still a legitimate setup.
    /// Matched case-insensitively by exact id or `<base>.` prefix, so Discord's audio helper
    /// `com.hnc.Discord.helper.Renderer` is caught too.
    private static let communicationsApps: Set<String> = [
        "com.hnc.discord",                   // Discord
        "us.zoom.xos",                       // Zoom
        "com.microsoft.teams",               // Microsoft Teams (classic)
        "com.microsoft.teams2",              // Microsoft Teams (new)
        "com.tinyspeck.slackmacgap",         // Slack
        "com.cisco.webexmeetingsapp",        // Cisco Webex Meetings
        "com.webex.meetingmanager",          // Webex (older)
        "cisco-systems.spark",              // Webex desktop
        "com.skype.skype",                   // Skype
        "com.apple.facetime",                // FaceTime
        "org.whispersystems.signal-desktop", // Signal
        "ru.keepcoder.telegram",             // Telegram
        "net.whatsapp.whatsapp",             // WhatsApp
        "com.google.meet",                   // Google Meet (standalone)
    ]

    /// Whether `bundleID` is — or is a helper of — a known communications app.
    static func isCommunicationsApp(_ bundleID: String?) -> Bool {
        guard let id = bundleID?.lowercased() else { return false }
        return communicationsApps.contains { id == $0 || id.hasPrefix($0 + ".") }
    }

    /// GatherV2 and its Electron helpers. Kept out of `communicationsApps` on purpose:
    /// the office plays audio all day, so the "a call app is making sound" heuristic
    /// must not treat it as a call. Pause/duck still skips a routed Gather process so
    /// making room for a conversation can't silence Gather itself.
    static func isGatherApp(_ bundleID: String?) -> Bool {
        guard let id = bundleID?.lowercased() else { return false }
        return id == "com.gather.gatherv2" || id.hasPrefix("com.gather.gatherv2.")
    }

    private static func processNameFallback(pid: pid_t) -> String? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size

        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        let result = sysctl(&mib, u_int(mib.count), &info, &size, nil, 0)
        guard result == 0 else { return nil }

        let comm = withUnsafePointer(to: info.kp_proc.p_comm) { ptr -> String in
            let data = Data(bytes: ptr, count: Int(MAXCOMLEN))
            return String(cString: data.map { CChar($0) } + [0])  // null terminate
        }
        return comm.isEmpty ? nil : comm
    }

    /// Given a Unix pid, return the corresponding HAL process object ID (if the process is currently known to Core Audio).
    static func processObjectID(forPID pid: pid_t) -> AudioObjectID? {
        let objects = getProcessObjectList()
        for obj in objects {
            if let p = getPID(for: obj), p == pid {
                return obj
            }
        }
        return nil
    }

    // MARK: - Friendly name from a bundle ID (no running audio required)

    /// Resolves a human-friendly application name for a bundle identifier, even when
    /// the app isn't currently producing audio — so a route restored at launch shows
    /// "Spotify" rather than "com.spotify.client".
    ///
    /// Resolves the app on disk and names it from its *outermost* `.app` bundle, so an
    /// Electron/Chromium helper whose bundle ID maps straight to a nested bundle
    /// (`…/Discord.app/…/Discord Helper (Renderer).app`) is named for its parent
    /// ("Discord"), not the helper. Tries the exact bundle ID, then progressively
    /// shorter parent IDs in case the helper's own ID isn't LaunchServices-registered.
    /// Falls back to a running instance's localized name for apps not registered on
    /// disk, and finally nil (the caller then keeps the raw identifier).
    static func appDisplayName(forBundleID bundleID: String) -> String? {
        var candidate = bundleID
        while true {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: candidate) {
                return outermostAppName(for: url)
            }
            // Trim the last dotted component and retry — helper bundle IDs nest under the
            // parent app's ID. Stop while ≥2 components remain so we never trim to "com".
            guard let dot = candidate.range(of: ".", options: .backwards),
                  candidate[..<dot.lowerBound].contains(".") else { break }
            candidate = String(candidate[..<dot.lowerBound])
        }

        return NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .lazy.compactMap(\.localizedName).first
    }

    /// The Finder-visible name of the *outermost* `.app` bundle on `url`'s path. For a
    /// nested helper bundle this yields the containing application's name (Discord), not
    /// the helper's (Discord Helper (Renderer)).
    private static func outermostAppName(for url: URL) -> String {
        var appURL = url
        var cursor = url
        while cursor.pathComponents.count > 1 {
            if cursor.pathExtension == "app" { appURL = cursor } // keep the highest .app ancestor
            cursor = cursor.deletingLastPathComponent()
        }
        let name = FileManager.default.displayName(atPath: appURL.path)
        return name.hasSuffix(".app") ? String(name.dropLast(4)) : name
    }
}
