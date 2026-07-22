import AppKit
import Foundation
import os.log

/// Best-effort per-app *playback* control (play / pause) for the small set of media
/// apps that expose a reliable AppleScript transport interface.
///
/// macOS has no public per-process transport API. A Core Audio process tap is
/// read-only capture, so the router can always *silence* an app (mute = engine gain
/// 0, see `AudioRouter.setMuted`) but can only truly *pause* an app that scripts its
/// own playback. This is therefore a capability-gated affordance: the UI shows a
/// Play/Pause button only for apps in `players`, and everything else falls back to
/// mute. (MediaRemote — the private framework that once allowed broader control — is
/// entitlement-gated to Apple's own apps since macOS 15.4 and only ever targeted the
/// single system "now playing" client, so it is unusable from a third-party app.)
///
/// Sending Apple events to another app needs the Automation (Apple Events) TCC grant;
/// macOS prompts on the first send, using `NSAppleEventsUsageDescription` from
/// Info.plist as the rationale. `NSAppleScript` is invoked synchronously on the
/// calling thread, so **call these from the main thread** (the UI and `AppStore`
/// already are). Every command/query first checks the target is running so a stray
/// `tell application` can never *launch* an idle app.
enum MediaControl {
    private static let logger = Logger(subsystem: "audio-router", category: "MediaControl")

    /// How a given app spells its transport in AppleScript.
    private enum Dialect {
        case playpause   // Spotify / Music: clean `playpause` / `play` / `pause` + `player state`
        case vlcToggle   // VLC: `play` toggles; `playing` is a boolean; no distinct pause verb
        case quickTime   // QuickTime Player: commands act on `front document`
    }

    private struct Player {
        let name: String          // friendly name for tooltips ("Spotify")
        let appleScriptID: String // bundle id used as `tell application id "…"`
        let dialect: Dialect
    }

    /// Apps with a dependable AppleScript transport, keyed by lowercased bundle id.
    /// Extend here to support more scriptable players — no other code changes needed.
    /// (Spotify/Music are rock-solid; VLC and QuickTime use best-effort dialects.)
    private static let players: [String: Player] = [
        "com.spotify.client":         Player(name: "Spotify", appleScriptID: "com.spotify.client", dialect: .playpause),
        "com.apple.music":            Player(name: "Music", appleScriptID: "com.apple.Music", dialect: .playpause),
        "org.videolan.vlc":           Player(name: "VLC", appleScriptID: "org.videolan.vlc", dialect: .vlcToggle),
        "com.apple.quicktimeplayerx": Player(name: "QuickTime Player", appleScriptID: "com.apple.QuickTimePlayerX", dialect: .quickTime),
    ]

    private static func player(for bundleID: String?) -> Player? {
        guard let id = bundleID?.lowercased() else { return nil }
        return players[id]
    }

    /// Whether this app exposes a Play/Pause affordance (else: mute only).
    static func canControlPlayback(bundleID: String?) -> Bool { player(for: bundleID) != nil }

    /// The friendly player name, for tooltips ("Pause Spotify"); nil if unsupported.
    static func playerName(bundleID: String?) -> String? { player(for: bundleID)?.name }

    // MARK: - Commands

    static func playPause(bundleID: String?) {
        guard let p = runnablePlayer(for: bundleID) else { return }
        switch p.dialect {
        case .playpause: run("tell application id \"\(p.appleScriptID)\" to playpause")
        case .vlcToggle: run("tell application id \"\(p.appleScriptID)\" to play")
        case .quickTime: run("""
            tell application id "\(p.appleScriptID)"
                if (count documents) > 0 then tell front document to if playing then pause else play
            end tell
            """)
        }
    }

    static func pause(bundleID: String?) {
        guard let p = runnablePlayer(for: bundleID) else { return }
        switch p.dialect {
        case .playpause: run("tell application id \"\(p.appleScriptID)\" to pause")
        case .vlcToggle: run("""
            tell application id "\(p.appleScriptID)"
                if playing then play
            end tell
            """)
        case .quickTime: run("""
            tell application id "\(p.appleScriptID)"
                if (count documents) > 0 then tell front document to pause
            end tell
            """)
        }
    }

    static func play(bundleID: String?) {
        guard let p = runnablePlayer(for: bundleID) else { return }
        switch p.dialect {
        case .playpause: run("tell application id \"\(p.appleScriptID)\" to play")
        case .vlcToggle: run("""
            tell application id "\(p.appleScriptID)"
                if not playing then play
            end tell
            """)
        case .quickTime: run("""
            tell application id "\(p.appleScriptID)"
                if (count documents) > 0 then tell front document to play
            end tell
            """)
        }
    }

    /// Whether the app is currently playing, when it can be determined. `nil` means
    /// "unknown" (app unsupported, not running, or the query failed) — callers should
    /// treat `nil` as "don't assume", e.g. skip it when deciding what to pause.
    static func isPlaying(bundleID: String?) -> Bool? {
        guard let p = runnablePlayer(for: bundleID) else { return nil }
        switch p.dialect {
        case .playpause:
            return run("tell application id \"\(p.appleScriptID)\" to return (player state as text)")
                .map { $0.lowercased().contains("playing") }
        case .vlcToggle:
            return run("tell application id \"\(p.appleScriptID)\" to return (playing as text)")
                .map { $0.lowercased().contains("true") }
        case .quickTime:
            return run("""
                tell application id "\(p.appleScriptID)"
                    if (count documents) is 0 then return "no"
                    if playing of front document then return "yes" else return "no"
                end tell
                """).map { $0.lowercased().contains("yes") }
        }
    }

    // MARK: - Plumbing

    /// The player for `bundleID`, but only if its app is currently running — so a
    /// `tell application` never launches an idle app just to control or query it.
    private static func runnablePlayer(for bundleID: String?) -> Player? {
        guard let p = player(for: bundleID) else { return nil }
        let running = NSWorkspace.shared.runningApplications.contains {
            $0.bundleIdentifier?.caseInsensitiveCompare(p.appleScriptID) == .orderedSame
        }
        return running ? p : nil
    }

    @discardableResult
    private static func run(_ source: String) -> String? {
        var err: NSDictionary?
        guard let script = NSAppleScript(source: source) else { return nil }
        let out = script.executeAndReturnError(&err)
        if let err {
            logger.error("AppleScript transport failed: \(String(describing: err), privacy: .public)")
            return nil
        }
        return out.stringValue
    }
}
