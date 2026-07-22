import Foundation
import MetricKit
import os

/// MetricKit diagnostics subscriber: persists crash / hang / CPU-exception reports about
/// *this app* so a future "share diagnostics" button has something to attach.
///
/// macOS delivers ONLY diagnostic payloads (`MXDiagnosticPayload` — crashes, hangs, CPU
/// exceptions, disk-write exceptions); the periodic metric payloads (`MXMetricPayload`)
/// are iOS-only, so this type implements only the diagnostic callback. Payloads usually
/// arrive at the *next* launch after the incident, not at crash time.
///
/// Reports land as JSON under `~/Library/Application Support/audio-router/diagnostics/`,
/// newest 20 kept.
///
/// Concurrency: MetricKit invokes `didReceive` on an arbitrary background queue. The
/// payloads are serialized to `Data` right there (safe — `jsonRepresentation()` is a
/// plain method on the delivered objects), then all file IO is confined to a private
/// serial queue — the same queue-confined `@unchecked Sendable` pattern as
/// `DiscordIPCSocket`.
final class CrashDiagnostics: NSObject, MXMetricManagerSubscriber, @unchecked Sendable {
    private static let logger = Logger(subsystem: "audio-router", category: "CrashDiagnostics")
    private static let maxReports = 20

    /// Serializes all reads/writes of the reports directory.
    private let ioQueue = DispatchQueue(label: "audio-router.crash-diagnostics")

    /// `~/Library/Application Support/audio-router/diagnostics/`
    static var reportsDirectory: URL {
        let base =
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        return
            base
            .appendingPathComponent("audio-router", isDirectory: true)
            .appendingPathComponent("diagnostics", isDirectory: true)
    }

    /// Start receiving payloads. Idempotent enough for one call at bootstrap; MetricKit
    /// holds a strong-ish registration, so keep this instance alive for the app's life.
    func start() {
        MXMetricManager.shared.add(self)
    }

    func stop() {
        MXMetricManager.shared.remove(self)
    }

    // MARK: MXMetricManagerSubscriber

    /// Called by MetricKit on an arbitrary queue. Serialize to Sendable pairs here, then
    /// hop to the confined IO queue for the writes + pruning.
    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        guard !payloads.isEmpty else { return }
        let reports: [(data: Data, type: String)] = payloads.map {
            ($0.jsonRepresentation(), Self.typeLabel(for: $0))
        }
        ioQueue.async {
            Self.write(reports)
        }
    }

    // MARK: Reading back

    /// Saved report file URLs, newest first — for a future "share diagnostics" button.
    func latestReports() -> [URL] {
        ioQueue.sync { Self.reportFilesNewestFirst() }
    }

    // MARK: - Private (all on ioQueue)

    private static func write(_ reports: [(data: Data, type: String)]) {
        let dir = reportsDirectory
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            logger.error("Cannot create diagnostics directory: \(error.localizedDescription, privacy: .public)")
            return
        }
        // ISO8601, colons swapped for filesystem friendliness: 2026-07-21T10-15-30Z-crash.json
        let stamp = Date().formatted(.iso8601).replacingOccurrences(of: ":", with: "-")
        for (index, report) in reports.enumerated() {
            let suffix = reports.count > 1 ? "-\(index + 1)" : ""
            let url = dir.appendingPathComponent("\(stamp)-\(report.type)\(suffix).json")
            do {
                try report.data.write(to: url, options: .atomic)
                logger.info("Saved diagnostic report \(url.lastPathComponent, privacy: .public)")
            } catch {
                logger.error("Failed writing diagnostic report: \(error.localizedDescription, privacy: .public)")
            }
        }
        prune()
    }

    /// Keep the newest `maxReports` files, delete the rest.
    private static func prune() {
        let files = reportFilesNewestFirst()
        guard files.count > maxReports else { return }
        for url in files[maxReports...] {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private static func reportFilesNewestFirst() -> [URL] {
        let contents =
            (try? FileManager.default.contentsOfDirectory(
                at: reportsDirectory,
                includingPropertiesForKeys: [.creationDateKey],
                options: .skipsHiddenFiles)) ?? []
        func creation(_ url: URL) -> Date {
            (try? url.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast
        }
        return
            contents
            .filter { $0.pathExtension == "json" }
            .sorted { creation($0) > creation($1) }
    }

    /// A short label for the filename from which diagnostic kinds the payload carries.
    private static func typeLabel(for payload: MXDiagnosticPayload) -> String {
        var kinds: [String] = []
        if payload.crashDiagnostics?.isEmpty == false { kinds.append("crash") }
        if payload.hangDiagnostics?.isEmpty == false { kinds.append("hang") }
        if payload.cpuExceptionDiagnostics?.isEmpty == false { kinds.append("cpu-exception") }
        if payload.diskWriteExceptionDiagnostics?.isEmpty == false { kinds.append("disk-write") }
        return kinds.isEmpty ? "diagnostic" : kinds.joined(separator: "+")
    }
}
