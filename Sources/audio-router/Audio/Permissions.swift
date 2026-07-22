import CoreGraphics
import AppKit
import Foundation
@preconcurrency import ApplicationServices

// nonisolated(unsafe) + @preconcurrency import to satisfy Swift 6 Sendable checks
// for the legacy CFString global from the AX headers.
nonisolated(unsafe) private let axPromptKey: CFString = {
    kAXTrustedCheckOptionPrompt.takeUnretainedValue()
}()

/// TCC permission helpers.
///
/// Design rule: the *prompting* / settings-opening calls must only be invoked from
/// an explicit user action (a Grant button) or exactly once at launch — never from
/// a retry loop or a timer. Everything that runs automatically (route start, the
/// hotkey watchdog) uses the non-prompting `has…` checks. Re-requesting in loops is
/// what made the app appear to "keep asking" even after the permission was granted.
enum Permissions {

    // MARK: - Screen & System Audio Recording (required for process taps)

    /// Non-prompting check. NOTE: after the user enables this in System Settings,
    /// it stays `false` for the lifetime of the *current* process — the app must be
    /// relaunched for the grant to take effect.
    static var hasScreenAndSystemAudioRecording: Bool { CGPreflightScreenCaptureAccess() }

    /// Whether this process has already fired its one-per-launch capture consent dialog.
    /// macOS shows that dialog at most ONCE per process — every later request is a silent
    /// no-op (#69: the "dead Grant button"). Main-thread only (Grant actions + bootstrap),
    /// hence `nonisolated(unsafe)` like the AX prompt key above.
    nonisolated(unsafe) private(set) static var captureRequestSpentThisLaunch = false

    /// True when a Grant action should deep-link to System Settings instead of
    /// re-requesting: the dialog was already consumed this launch and the grant still
    /// hasn't landed, so another request would do nothing visible.
    static var captureGrantShouldOpenSettings: Bool {
        captureRequestSpentThisLaunch && !hasScreenAndSystemAudioRecording
    }

    /// Shows the system permission dialog the first time only (macOS will not
    /// re-show it on later calls — tracked via `captureRequestSpentThisLaunch`).
    /// Does NOT open System Settings and does NOT loop.
    @discardableResult
    static func requestScreenAndSystemAudioRecording() -> Bool {
        if CGPreflightScreenCaptureAccess() { return true }
        captureRequestSpentThisLaunch = true
        return CGRequestScreenCaptureAccess()
    }

    /// Opens System Settings to the Screen & System Audio Recording pane. Explicit
    /// user action only.
    static func openScreenRecordingSettings() {
        let candidates = [
            "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture",
            "x-apple.systempreferences:com.apple.settings.PrivacyAndSecurity.extension?Privacy_ScreenCapture",
        ]
        for string in candidates {
            if let url = URL(string: string), NSWorkspace.shared.open(url) { return }
        }
    }

    /// OSStatus from tap creation when the permission isn't effective for this
    /// process yet. Hex 0x6E6F7065 == 'nope'.
    static let tapCreationNoPermissionError: OSStatus = 1852797029

    static func isTapCreationNoPermissionError(_ error: Error) -> Bool {
        let nsError = error as NSError
        return nsError.domain == NSOSStatusErrorDomain && nsError.code == Int(tapCreationNoPermissionError)
    }

    // MARK: - Accessibility (required to consume the volume keys via CGEventTap)

    static var hasAccessibilityPermission: Bool { AXIsProcessTrusted() }

    /// Prompts (a system dialog with an "Open System Settings" button) when not yet
    /// trusted. Explicit user action only.
    @discardableResult
    static func requestAccessibilityPermission() -> Bool {
        AXIsProcessTrustedWithOptions([axPromptKey: true as CFBoolean] as CFDictionary)
    }

    static func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }
}
