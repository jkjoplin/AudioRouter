import Foundation

/// Builds a proper `audio-router.app` bundle so macOS attributes the TCC
/// permissions (Screen & System Audio Recording, Accessibility) to "audio-router"
/// rather than to the terminal that launched it.
enum BundleBuilder {
    static func run(notarize: Bool = false) {
        print("=== Building audio-router.app ===")
        let fm = FileManager.default
        let appName = "audio-router.app"
        let appPath = fm.currentDirectoryPath + "/" + appName

        if fm.fileExists(atPath: appPath) {
            print("Removing existing \(appName)…")
            do { try fm.removeItem(atPath: appPath) }
            catch { print("Could not replace the previous bundle: \(error)"); exit(1) }
        }

        print("Building release binary (this may take a minute)…")
        let build = Process()
        build.executableURL = URL(fileURLWithPath: "/usr/bin/swift")
        build.arguments = ["build", "-c", "release", "--product", "audio-router"]
        build.currentDirectoryURL = URL(fileURLWithPath: fm.currentDirectoryPath)
        do {
            try build.run(); build.waitUntilExit()
            guard build.terminationStatus == 0 else { print("Build failed (status \(build.terminationStatus))"); return }
        } catch { print("Failed to launch build: \(error)"); return }

        // SwiftPM's output directory differs between native and Xcode build systems.
        // Ask the toolchain that built the product instead of assuming .build/release.
        let location = runTool("/usr/bin/swift", ["build", "-c", "release", "--show-bin-path"])
        let releaseBinary = location.output.split(whereSeparator: \.isNewline)
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.hasPrefix("/") }
            .map { URL(fileURLWithPath: $0).appendingPathComponent("audio-router").path }
            .first { fm.fileExists(atPath: $0) }
        guard location.status == 0, let releaseBinary else {
            print("Could not locate the release product.\n\(location.output)"); exit(1)
        }

        let contents = appPath + "/Contents"
        let macOS = contents + "/MacOS"
        let resources = contents + "/Resources"
        do {
            try fm.createDirectory(atPath: macOS, withIntermediateDirectories: true)
            try fm.createDirectory(atPath: resources, withIntermediateDirectories: true)
        } catch { print("Failed to create bundle directories: \(error)"); return }

        let destBinary = macOS + "/audio-router"
        do {
            try fm.copyItem(atPath: releaseBinary, toPath: destBinary)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: destBinary)
        } catch { print("Failed to copy binary: \(error)"); return }

        let sourcePlist = fm.currentDirectoryPath + "/Resources/Info.plist"
        let destPlist = contents + "/Info.plist"
        if fm.fileExists(atPath: sourcePlist) {
            do { try fm.copyItem(atPath: sourcePlist, toPath: destPlist) }
            catch { print("Warning: could not copy Info.plist (\(error)); writing minimal one."); writeMinimalPlist(to: destPlist) }
        } else {
            print("No Resources/Info.plist found; writing minimal one.")
            writeMinimalPlist(to: destPlist)
        }

        // App icon: prefer a committed Resources/AppIcon.icns; generate it on the
        // fly if missing so a fresh checkout still gets the branded icon.
        let sourceIcon = fm.currentDirectoryPath + "/Resources/AppIcon.icns"
        if !fm.fileExists(atPath: sourceIcon) {
            print("Generating app icon…")
            let icon = Process()
            icon.executableURL = URL(fileURLWithPath: destBinary)
            icon.arguments = ["icon"]
            icon.currentDirectoryURL = URL(fileURLWithPath: fm.currentDirectoryPath)
            try? icon.run(); icon.waitUntilExit()
        }
        if fm.fileExists(atPath: sourceIcon) {
            try? fm.copyItem(atPath: sourceIcon, toPath: resources + "/AppIcon.icns")
        } else {
            print("Warning: no app icon (Resources/AppIcon.icns); the bundle will use a generic icon.")
        }

        let (identity, label) = resolveSigningIdentity()
        // Notarization needs a real Developer ID signature — bail before doing any work
        // that would end in a guaranteed notarytool rejection.
        if notarize && identity == "-" {
            print("""
            Error: --notarize requires a Developer ID Application signing identity, but only
            an ad-hoc signature is available. Install your Developer ID certificate (Xcode →
            Settings → Accounts, or import the .p12) and re-run.
            """)
            exit(1)
        }
        // Same early-bail for missing entitlements: signing would "succeed" with a warning,
        // then notarization (or the notarized app's audio capture) fails much less legibly.
        if notarize && !fm.fileExists(atPath: fm.currentDirectoryPath + "/Resources/audio-router.entitlements") {
            print("Error: --notarize requires Resources/audio-router.entitlements (hardened-runtime entitlements). Restore it from the repo and re-run.")
            exit(1)
        }

        print("Codesigning (\(label), hardened runtime)…")
        // Always sign with the hardened runtime (required for notarization; harmless — and
        // consistent — for local ad-hoc builds). The entitlements re-open exactly what the
        // hardened runtime would otherwise block: audio capture and Apple Events.
        let entitlementsPath = fm.currentDirectoryPath + "/Resources/audio-router.entitlements"
        var signArgs = ["--force", "--options", "runtime"]
        if identity != "-" { signArgs += ["--timestamp"] }   // ad-hoc signatures can't be timestamped
        if fm.fileExists(atPath: entitlementsPath) {
            signArgs += ["--entitlements", entitlementsPath]
        } else {
            print("Warning: Resources/audio-router.entitlements missing — signing without entitlements; audio capture and AppleScript will be blocked by the hardened runtime.")
        }
        signArgs += ["--sign", identity, appPath]
        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = signArgs
        do {
            try sign.run(); sign.waitUntilExit()
            guard sign.terminationStatus == 0 else {
                print("Error: codesign exited with \(sign.terminationStatus)"); exit(1)
            }
        } catch { print("Error: codesign failed: \(error)"); exit(1) }

        let verification = runTool("/usr/bin/codesign", ["--verify", "--deep", "--strict", appPath])
        guard verification.status == 0 else {
            print("Error: bundle signature verification failed.\n\(verification.output)"); exit(1)
        }

        if notarize {
            notarizeAndStaple(appPath: appPath)
        }

        let signingNote = identity == "-"
            ? "Note: ad-hoc signature — macOS may reset the permission grants when the binary is re-signed; re-grant once if so."
            : "Signed with \(label) — permission grants persist across rebuilds."

        print("""

        ✅ Created \(appName)

        Next steps for permissions:
          1. Double-click the .app in Finder once (or `mv \(appName) /Applications && open /Applications/\(appName)`).
             This creates the TCC entry under "audio-router".
          2. Grant "Screen & System Audio Recording" when prompted (required to route audio),
             then quit & reopen the app (the grant only activates on a fresh launch).
          3. For the volume-key hotkeys, also grant Accessibility:
             System Settings → Privacy & Security → Accessibility → enable audio-router.

        \(signingNote)
        """)
    }

    /// Picks the best installed codesigning identity (a stable Developer ID gives
    /// TCC grants that survive rebuilds), falling back to ad-hoc ("-") if none.
    private static func resolveSigningIdentity() -> (id: String, label: String) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        task.arguments = ["find-identity", "-v", "-p", "codesigning"]
        let pipe = Pipe()
        task.standardOutput = pipe
        guard (try? task.run()) != nil else { return ("-", "ad-hoc") }
        task.waitUntilExit()
        let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let lines = output.split(separator: "\n").map(String.init)
        for preference in ["Developer ID Application", "Apple Development", "Apple Distribution"] {
            guard let line = lines.first(where: { $0.contains(preference) }) else { continue }
            if let hash = line.split(separator: " ").first(where: { $0.count == 40 && $0.allSatisfy(\.isHexDigit) }) {
                return (String(hash), preference)
            }
        }
        return ("-", "ad-hoc")
    }

    // MARK: - Notarization

    /// Zip → `notarytool submit --wait` → staple → re-zip as `audio-router-<version>.zip`.
    /// Uses the `audio-router` keychain profile; prints exact store-credentials recovery
    /// instructions and exits non-zero if it's missing.
    private static func notarizeAndStaple(appPath: String) {
        let fm = FileManager.default
        let cwd = fm.currentDirectoryPath
        let zipPath = cwd + "/audio-router.zip"

        print("Zipping for notarization…")
        try? fm.removeItem(atPath: zipPath)
        let zip = runTool("/usr/bin/ditto", ["-c", "-k", "--keepParent", appPath, zipPath])
        guard zip.status == 0 else {
            print("Error: ditto failed (status \(zip.status)).\n\(zip.output)")
            exit(1)
        }

        print("Submitting to Apple notary service (this can take a few minutes)…")
        let submit = runTool("/usr/bin/xcrun",
                             ["notarytool", "submit", zipPath, "--keychain-profile", "audio-router", "--wait"])
        print(submit.output)
        // notarytool can exit 0 with status "Invalid", so require an explicit Accepted.
        guard submit.status == 0, submit.output.contains("status: Accepted") else {
            if submit.output.localizedCaseInsensitiveContains("keychain")
                || submit.output.localizedCaseInsensitiveContains("credentials") {
                print("""

                The `audio-router` keychain profile appears to be missing. Create it once with:

                  xcrun notarytool store-credentials audio-router --apple-id <your-apple-id> --team-id 5A5YKR8JVS

                (It will prompt for an app-specific password — generate one at appleid.apple.com.)
                Then re-run `audio-router bundle --notarize`.
                """)
            } else {
                print("Error: notarization was not accepted. Inspect the log with "
                    + "`xcrun notarytool log <submission-id> --keychain-profile audio-router`.")
            }
            try? fm.removeItem(atPath: zipPath)
            exit(1)
        }

        print("Stapling ticket…")
        let staple = runTool("/usr/bin/xcrun", ["stapler", "staple", appPath])
        guard staple.status == 0 else {
            print("Error: stapler failed (status \(staple.status)).\n\(staple.output)")
            try? fm.removeItem(atPath: zipPath)
            exit(1)
        }

        let version = bundleVersionString()
        let finalZip = cwd + "/audio-router-\(version).zip"
        try? fm.removeItem(atPath: finalZip)
        let rezip = runTool("/usr/bin/ditto", ["-c", "-k", "--keepParent", appPath, finalZip])
        try? fm.removeItem(atPath: zipPath)   // drop the pre-staple intermediate
        guard rezip.status == 0 else {
            print("Error: re-zip of the stapled app failed (status \(rezip.status)).\n\(rezip.output)")
            exit(1)
        }
        print("✅ Notarized + stapled. Distributable archive: audio-router-\(version).zip")
    }

    /// `CFBundleShortVersionString` from the committed Resources/Info.plist ("unknown" if unreadable).
    private static func bundleVersionString() -> String {
        let plistPath = FileManager.default.currentDirectoryPath + "/Resources/Info.plist"
        guard let data = FileManager.default.contents(atPath: plistPath),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let version = plist["CFBundleShortVersionString"] as? String
        else { return "unknown" }
        return version
    }

    /// Run a tool synchronously, returning its exit status and combined stdout+stderr.
    private static func runTool(_ path: String, _ arguments: [String]) -> (status: Int32, output: String) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: path)
        task.arguments = arguments
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = pipe
        do { try task.run() } catch { return (-1, "failed to launch \(path): \(error)") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        return (task.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }

    private static func writeMinimalPlist(to path: String) {
        let minimal = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>CFBundleExecutable</key><string>audio-router</string>
            <key>CFBundleIdentifier</key><string>com.jkjoplin.audio-router</string>
            <key>CFBundleName</key><string>Audio Router</string>
            <key>CFBundleDisplayName</key><string>Audio Router</string>
            <key>CFBundleIconFile</key><string>AppIcon</string>
            <key>CFBundlePackageType</key><string>APPL</string>
            <key>CFBundleShortVersionString</key><string>1.2.0</string>
            <key>CFBundleVersion</key><string>8</string>
            <key>LSMinimumSystemVersion</key><string>14.2</string>
            <key>LSUIElement</key><true/>
            <key>NSAudioCaptureUsageDescription</key>
            <string>audio-router captures app audio to route it to the output device you choose.</string>
            <key>NSScreenCaptureUsageDescription</key>
            <string>audio-router uses Screen &amp; System Audio Recording to capture and route app audio.</string>
            <key>CFBundleURLTypes</key>
            <array>
                <dict>
                    <key>CFBundleURLName</key><string>com.jkjoplin.audio-router.url</string>
                    <key>CFBundleTypeRole</key><string>Viewer</string>
                    <key>CFBundleURLSchemes</key><array><string>audiorouter</string></array>
                </dict>
            </array>
        </dict>
        </plist>
        """
        try? minimal.write(toFile: path, atomically: true, encoding: .utf8)
    }
}
