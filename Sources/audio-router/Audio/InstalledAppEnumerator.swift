import Foundation

/// A discovered installed application (not necessarily running). `bundleID` is the tap
/// target the engine's macOS-26 bundle-ID path needs, so only apps that have one are kept.
struct InstalledAppInfo: Sendable, Hashable {
    let bundleID: String
    let name: String
}

/// Enumerates applications installed on disk so the Add-App picker can pre-configure a
/// route for an app that isn't running yet. On macOS 26+ a bundle-ID process tap attaches
/// when the app eventually plays, so a route created from one of these entries is real
/// (silent until the app makes sound), not dead. The picker gates this section behind
/// `#available(macOS 26.0, *)` — below that the tap can't target a non-running app.
enum InstalledAppEnumerator {

    /// The folders Finder treats as application locations. `/opt/homebrew/Applications`
    /// is included only when present so a Homebrew-cask app can be routed too.
    private static var searchRoots: [URL] {
        var roots = [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            URL(fileURLWithPath: "/System/Applications", isDirectory: true),
            FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Applications", isDirectory: true),
        ]
        let homebrew = URL(fileURLWithPath: "/opt/homebrew/Applications", isDirectory: true)
        if FileManager.default.fileExists(atPath: homebrew.path) { roots.append(homebrew) }
        return roots
    }

    /// All installed apps that expose a bundle ID, de-duplicated by bundle ID and sorted
    /// by display name. Does disk I/O (reads each bundle's Info.plist) — call it once per
    /// picker open from a background task, never per keystroke.
    static func list() -> [InstalledAppInfo] {
        let fm = FileManager.default
        var byBundleID: [String: InstalledAppInfo] = [:]

        for root in searchRoots {
            // `.skipsPackageDescendants` keeps us out of `.app` (and helper) bundles, so we
            // only ever see the outermost application packages; nested folders like
            // `/Applications/Utilities` are still traversed.
            guard let walker = fm.enumerator(
                at: root,
                includingPropertiesForKeys: [.isApplicationKey],
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            ) else { continue }

            for case let url as URL in walker {
                guard url.pathExtension == "app",
                      let bundle = Bundle(url: url),
                      let bundleID = bundle.bundleIdentifier, !bundleID.isEmpty,
                      byBundleID[bundleID] == nil else { continue }
                byBundleID[bundleID] = InstalledAppInfo(bundleID: bundleID,
                                                        name: displayName(for: url, bundle: bundle))
            }
        }

        return byBundleID.values.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    /// Installed apps minus any already represented elsewhere in the picker (matched by
    /// bundle ID). The picker MUST route an installed app by its bundle ID — that is the
    /// macOS-26 tap target — so this keys on `bundleID`; a regression that substituted the
    /// display name would silently create a dead route and is caught by the unit test.
    static func candidates(from installed: [InstalledAppInfo],
                           excludingIDs taken: Set<String>) -> [InstalledAppInfo] {
        installed.filter { !taken.contains($0.bundleID) }
    }

    /// Finder-visible name for an app bundle, preferring its declared display/bundle name
    /// and falling back to the file name with the `.app` extension trimmed.
    private static func displayName(for url: URL, bundle: Bundle) -> String {
        if let n = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String, !n.isEmpty { return n }
        if let n = bundle.object(forInfoDictionaryKey: "CFBundleName") as? String, !n.isEmpty { return n }
        let n = FileManager.default.displayName(atPath: url.path)
        return n.hasSuffix(".app") ? String(n.dropLast(4)) : n
    }
}
