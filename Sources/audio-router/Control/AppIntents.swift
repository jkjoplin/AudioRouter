import AppIntents
import Foundation

/// Siri / Shortcuts surface for the control-channel verbs. Intents run **in-process**
/// inside the running menu-bar app, so each `perform()` is `@MainActor` and dispatches
/// straight to `ControlCommands.perform` — the same executor the UNIX-socket server and
/// the CLI use — rather than opening a socket to itself. Behavior and error text stay in
/// lockstep with the CLI as a result.
///
/// Volume parameters are expressed as a **percentage (0–200)** for a natural Shortcuts UI;
/// the control layer speaks a fraction (1.0 == 100%), so intents divide by 100 on the way
/// in. A thrown `ControlError` surfaces its message to the user via `LocalizedError`.
///
/// Discovery caveat: Shortcuts only sees these intents when the app's AppIntents metadata
/// has been embedded by the metadata extractor, which runs during an **Xcode** build. A
/// plain SwiftPM/`bundle` build compiles the intents but does not embed that metadata, so
/// they may not appear in Shortcuts from the hand-built `.app`. The `audiorouter://` URL
/// scheme is the always-available automation path.

// MARK: - Volume

struct SetAppVolumeIntent: AppIntent {
    static let title: LocalizedStringResource = "Set App Volume"
    static let description = IntentDescription(
        "Set the routed volume for an app (0–200%)."
    )

    @Parameter(title: "App", description: "App name or bundle id of a routed app.")
    var app: String

    @Parameter(title: "Volume", description: "Percentage from 0 to 200.")
    var volume: Double

    static var parameterSummary: some ParameterSummary {
        Summary("Set \(\.$app) volume to \(\.$volume)%")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let data = try ControlCommands.perform(
            cmd: "set-volume",
            args: ["app": app, "volume": volume / 100.0],
            store: .shared
        ) as? [String: Any]
        let name = data?["app"] as? String ?? app
        let clamped = data?["volume"] as? Double ?? volume / 100.0
        let pct = Int((clamped * 100).rounded())
        return .result(dialog: "\(name) volume \(pct)%")
    }
}

// MARK: - Mute

struct MuteAppIntent: AppIntent {
    static let title: LocalizedStringResource = "Mute or Unmute App"
    static let description = IntentDescription("Mute or unmute a routed app.")

    @Parameter(title: "App", description: "App name or bundle id of a routed app.")
    var app: String

    @Parameter(title: "Muted")
    var muted: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("Set \(\.$app) muted to \(\.$muted)")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let data = try ControlCommands.perform(
            cmd: "mute",
            args: ["app": app, "on": muted],
            store: .shared
        ) as? [String: Any]
        let name = data?["app"] as? String ?? app
        return .result(dialog: muted ? "Muted \(name)" : "Unmuted \(name)")
    }
}

// MARK: - Focus (pause / resume all)

struct PauseAllRoutesIntent: AppIntent {
    static let title: LocalizedStringResource = "Pause All Routes"
    static let description = IntentDescription("Pause or duck every routed app (focus mode).")

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let data = try ControlCommands.perform(cmd: "pause-all", args: [:], store: .shared) as? [String: Any]
        // Honest verb: the default focus action ducks (still audible), it doesn't pause.
        let ducked = data?["action"] as? String == FocusAction.duck.rawValue
        return .result(dialog: ducked ? "Ducked all routes" : "Paused all routes")
    }
}

struct ResumeAllRoutesIntent: AppIntent {
    static let title: LocalizedStringResource = "Resume All Routes"
    static let description = IntentDescription("Undo a previous Pause All Routes.")

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        _ = try ControlCommands.perform(cmd: "resume-all", args: [:], store: .shared)
        return .result(dialog: "Resumed all routes")
    }
}

// MARK: - Route an app to a device

struct RouteAppIntent: AppIntent {
    static let title: LocalizedStringResource = "Route App to Device"
    static let description = IntentDescription(
        "Route an app's audio to an output device, optionally at a set volume."
    )

    @Parameter(title: "App", description: "App name or bundle id to route.")
    var app: String

    @Parameter(title: "Device", description: "Output device name or UID.")
    var device: String

    @Parameter(title: "Volume", description: "Optional percentage from 0 to 200.")
    var volume: Double?

    static var parameterSummary: some ParameterSummary {
        Summary("Route \(\.$app) to \(\.$device)") {
            \.$volume
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        var args: [String: Any] = ["app": app, "device": device]
        if let volume { args["volume"] = volume / 100.0 }
        let data = try ControlCommands.perform(cmd: "route", args: args, store: .shared) as? [String: Any]
        let name = data?["app"] as? String ?? app
        let vol = data?["volume"] as? Double ?? (volume.map { $0 / 100.0 } ?? 1.0)
        let pct = Int((vol * 100).rounded())
        return .result(dialog: "Routed \(name) to \(device) at \(pct)%")
    }
}

// MARK: - Status

struct GetRoutesStatusIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Routes Status"
    static let description = IntentDescription("Return a summary of the current audio routes.")

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let summary = ControlCommands.routesSummary(store: .shared)
        return .result(value: summary, dialog: "\(summary)")
    }
}

// MARK: - Shortcuts phrases

/// A handful of spoken/typed phrases so the no-parameter verbs work as one-tap Shortcuts
/// and Siri commands. Parameterized intents (set volume, route) are still available in the
/// Shortcuts editor; only these fixed phrases are pre-wired.
struct AudioRouterShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: PauseAllRoutesIntent(),
            phrases: [
                "Pause all audio routes with \(.applicationName)",
                "Pause all routes in \(.applicationName)",
            ],
            shortTitle: "Pause All Routes",
            systemImageName: "pause.circle"
        )
        AppShortcut(
            intent: ResumeAllRoutesIntent(),
            phrases: [
                "Resume all audio routes with \(.applicationName)",
            ],
            shortTitle: "Resume All Routes",
            systemImageName: "play.circle"
        )
        AppShortcut(
            intent: GetRoutesStatusIntent(),
            phrases: [
                "Get audio routes status from \(.applicationName)",
            ],
            shortTitle: "Routes Status",
            systemImageName: "list.bullet"
        )
    }
}
