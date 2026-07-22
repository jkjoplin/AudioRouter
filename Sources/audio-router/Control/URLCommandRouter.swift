import Foundation
import os.log

/// Handles `audiorouter://` URLs — the always-available automation path (works from any
/// SwiftPM/`bundle` build, unlike App Intents which need Xcode's metadata extractor).
/// Invocations are fire-and-forget: outcomes go to the log (category "Control"), a brief
/// HUD flashes on success, and failures never raise a dialog.
///
/// Grammar (host = verb, query = args):
///   audiorouter://set-volume?app=spotify&volume=50
///   audiorouter://mute?app=spotify&on=true
///   audiorouter://pause-all
///   audiorouter://resume-all
///   audiorouter://route?app=spotify&device=Klipsch&volume=80
///
/// `volume` follows the CLI's convention so a value that works in one surface means the
/// same in the other: above 2 it's a percent (50 ⇒ 50%), at or below 2 it's a gain
/// fraction (1 ⇒ 100%, 0.5 ⇒ 50%).
///
/// Only the existing control-channel verbs are reachable — the scheme mutates audio state
/// and nothing else.
enum URLCommandRouter {
    private static let log = Logger(subsystem: "audio-router", category: "Control")

    @MainActor
    static func handle(_ url: URL, store: AppStore) {
        guard url.scheme?.lowercased() == "audiorouter" else {
            log.error("url: ignoring foreign scheme \(url.scheme ?? "nil", privacy: .public)")
            return
        }
        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return }
        let action = (comps.host ?? "").lowercased()
        let q = queryDict(comps.queryItems)

        do {
            switch action {
            case "set-volume":
                guard let app = q["app"], let gain = try volumeValue(q, required: true) else {
                    throw ControlError("set-volume needs 'app' and 'volume'")
                }
                let data = try ControlCommands.perform(
                    cmd: "set-volume", args: ["app": app, "volume": gain], store: store
                ) as? [String: Any]
                let vol = data?["volume"] as? Double ?? gain
                store.showHUD(deviceName: (data?["app"] as? String ?? app), level: Float(vol), muted: false)

            case "mute":
                guard let app = q["app"], let on = boolValue(q["on"]) else {
                    throw ControlError("mute needs 'app' and 'on'")
                }
                _ = try ControlCommands.perform(cmd: "mute", args: ["app": app, "on": on], store: store)
                store.showHUD(deviceName: app, level: on ? 0 : 1, muted: on)

            case "pause-all":
                _ = try ControlCommands.perform(cmd: "pause-all", args: [:], store: store)

            case "resume-all":
                _ = try ControlCommands.perform(cmd: "resume-all", args: [:], store: store)

            case "route":
                guard let app = q["app"], let device = q["device"] else {
                    throw ControlError("route needs 'app' and 'device'")
                }
                var args: [String: Any] = ["app": app, "device": device]
                if let gain = try volumeValue(q, required: false) { args["volume"] = gain }
                let data = try ControlCommands.perform(cmd: "route", args: args, store: store) as? [String: Any]
                let vol = data?["volume"] as? Double ?? 1.0
                store.showHUD(deviceName: "\(app) → \(device)", level: Float(vol), muted: false)

            default:
                throw ControlError("Unknown action '\(action)'")
            }
            log.info("url: handled \(action, privacy: .public)")
        } catch {
            log.error("url: \(action, privacy: .public) failed — \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - Parsing helpers

    private static func queryDict(_ items: [URLQueryItem]?) -> [String: String] {
        var out: [String: String] = [:]
        for item in items ?? [] where item.value != nil {
            out[item.name.lowercased()] = item.value
        }
        return out
    }

    /// Parse a `volume` query value with the CLI's percent-vs-fraction heuristic. A
    /// present-but-unparsable value throws rather than reading as "absent" — silently
    /// defaulting `volume=abc` to full volume is how a typo blasts the speakers.
    private static func volumeValue(_ q: [String: String], required: Bool) throws -> Double? {
        guard let raw = q["volume"] else {
            if required { throw ControlError("missing 'volume'") }
            return nil
        }
        guard let value = Double(raw), value.isFinite, value >= 0 else {
            throw ControlError("'volume' must be a number (percent above 2, else a 0–2 fraction)")
        }
        return value > 2.0 ? value / 100.0 : value
    }

    private static func boolValue(_ s: String?) -> Bool? {
        guard let s = s?.lowercased() else { return nil }
        switch s {
        case "1", "true", "yes", "on": return true
        case "0", "false", "no", "off": return false
        default: return nil
        }
    }
}
