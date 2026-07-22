import Foundation
import ServiceManagement
import os

/// "Launch on Startup" via `SMAppService.mainApp` (macOS 13+). The *system* is the
/// source of truth for whether the app is a login item: `isEnabled` reads the live
/// status, and `setEnabled` registers/unregisters then re-reads it. Both are no-ops
/// when already in the desired state. `register`/`unregister` can throw — notably when
/// the process is a bare `swift run` executable rather than the signed `.app` (no
/// bundle to register) — so errors are logged, not propagated, and callers just take
/// the resulting status as truth.
enum LoginItem {
    private static let logger = Logger(subsystem: "audio-router", category: "LoginItem")

    /// Whether the main app is currently registered to launch at login.
    static var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    /// Register (or unregister) the app as a login item, then return the resulting
    /// enabled state read back from the system.
    @discardableResult
    static func setEnabled(_ enabled: Bool) -> Bool {
        let service = SMAppService.mainApp
        do {
            if enabled, service.status != .enabled {
                try service.register()
            } else if !enabled, service.status == .enabled {
                try service.unregister()
            }
        } catch {
            logger.error("Login item \(enabled ? "register" : "unregister", privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
        }
        return SMAppService.mainApp.status == .enabled
    }
}
