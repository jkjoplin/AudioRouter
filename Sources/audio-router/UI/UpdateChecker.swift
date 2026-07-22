import Foundation
import Observation
import os.log

/// Lightweight "new version available?" check against the public GitHub
/// Releases API. No Sparkle, no auto-download — a banner + a link is the right
/// weight for a team-distributed menu-bar app. Throttled to once per day; a
/// manual "Check Now" bypasses the throttle.
@MainActor
@Observable
final class UpdateChecker {
    enum Status: Equatable {
        case idle
        case checking
        case upToDate
        /// A newer release exists: (version, browser URL to the release page).
        case updateAvailable(version: String, url: URL)
        case failed(String)
    }

    private(set) var status: Status = .idle

    /// Current app version from the bundle (CFBundleShortVersionString).
    /// A bare `swift run` binary has no version — treated as "0" so a check
    /// always reports the latest release rather than pretending to be current.
    static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    private static let releasesURL = URL(string: "https://api.github.com/repos/jkjoplin/AudioRouter/releases/latest")!
    private static let lastCheckKey = "updateLastCheckedAt"
    private static let throttle: TimeInterval = 24 * 60 * 60

    private let log = Logger(subsystem: "audio-router", category: "Updates")

    /// Daily automatic check — call from bootstrap; silently does nothing if a
    /// check ran within the last 24 h so launches stay network-quiet.
    func checkIfDue() {
        let last = UserDefaults.standard.double(forKey: Self.lastCheckKey)
        guard Date().timeIntervalSince1970 - last > Self.throttle else { return }
        // Stamp before the async hop so two near-simultaneous callers can't both
        // pass the throttle and double-hit the API.
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.lastCheckKey)
        Task { await check() }
    }

    /// Explicit user-initiated check (Settings button) — no throttle.
    func check() async {
        status = .checking
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.lastCheckKey)
        do {
            var request = URLRequest(url: Self.releasesURL)
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                status = .failed("No response"); return
            }
            guard http.statusCode == 200 else {
                // 404 = no releases published yet; treat as up to date, not an error.
                status = http.statusCode == 404 ? .upToDate : .failed("GitHub returned \(http.statusCode)")
                return
            }
            struct Release: Decodable {
                let tag_name: String
                let html_url: String
                let draft: Bool
                let prerelease: Bool
            }
            let release = try JSONDecoder().decode(Release.self, from: data)
            guard !release.draft, !release.prerelease, let url = URL(string: release.html_url) else {
                status = .upToDate; return
            }
            let latest = release.tag_name.hasPrefix("v") ? String(release.tag_name.dropFirst()) : release.tag_name
            if Self.isVersion(latest, newerThan: Self.currentVersion) {
                log.info("Update available: \(latest, privacy: .public) (running \(Self.currentVersion, privacy: .public))")
                status = .updateAvailable(version: latest, url: url)
            } else {
                status = .upToDate
            }
        } catch {
            log.info("Update check failed: \(error.localizedDescription, privacy: .public)")
            status = .failed(error.localizedDescription)
        }
    }

    /// Numeric dotted-version compare ("1.2.10" > "1.2.9"; missing components = 0).
    static func isVersion(_ a: String, newerThan b: String) -> Bool {
        let av = a.split(separator: ".").map { Int($0) ?? 0 }
        let bv = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(av.count, bv.count) {
            let x = i < av.count ? av[i] : 0
            let y = i < bv.count ? bv[i] : 0
            if x != y { return x > y }
        }
        return false
    }
}
