import Darwin  // task_info (phys_footprint), proc_pid_rusage (CPU time + idle wakeups)
import Foundation
import os

// MARK: - DiagnosticsSnapshot

/// One sample of the app's own resource footprint — the numbers a user would see in
/// Activity Monitor, captured so the app can watch itself for regressions (idle CPU
/// creep, memory growth) and so a future Health pane can draw a sparkline.
///
/// `physFootprintBytes` is `phys_footprint` from `TASK_VM_INFO` — the same "Memory"
/// column Activity Monitor shows. The `…SinceLast` fields are deltas computed by
/// `DiagnosticsSampler` against its previous sample; the first sample reports 0.
struct DiagnosticsSnapshot: Sendable, Codable {
    let timestamp: Date
    /// `phys_footprint` from `task_info(TASK_VM_INFO)` — Activity Monitor's "Memory".
    let physFootprintBytes: UInt64
    /// (user+system CPU time delta) / (wall-clock delta), as a percentage of one core.
    /// 0 on the first sample.
    let cpuPercentSinceLast: Double
    /// Delta of `ri_pkg_idle_wkups` (package idle wakeups) — a battery-impact proxy.
    /// 0 on the first sample.
    let idleWakeupsSinceLast: UInt64
    /// `ProcessInfo.ThermalState.rawValue` (0 nominal … 3 critical).
    let thermalState: Int
    /// Caller-supplied: routes currently live (filled by the wiring layer).
    let activeRouteCount: Int
    /// Caller-supplied: routes with a parked (idle-suspended) IOProc.
    let parkedRouteCount: Int

    /// e.g. "48 MB", "1.2 GB".
    var formattedFootprint: String {
        let mb = Double(physFootprintBytes) / 1_048_576
        if mb >= 1024 { return String(format: "%.1f GB", mb / 1024) }
        return String(format: "%.0f MB", mb)
    }

    /// e.g. "0.3%".
    var formattedCPU: String {
        String(format: "%.1f%%", cpuPercentSinceLast)
    }
}

// MARK: - DiagnosticsSampler

/// Samples the app's own CPU / memory / wakeup numbers and keeps a short history.
///
/// Concurrency: deliberately **not** `@MainActor` and **not** `Sendable`. It holds only
/// its own previous-sample state, so it is actor-agnostic — but it must stay confined to
/// a single caller (the wiring plan is `AppStore`'s main-thread timer). Under Swift 6
/// strict concurrency a non-Sendable class held by a `@MainActor` owner compiles cleanly
/// and stays main-confined by construction; do not share one instance across threads.
final class DiagnosticsSampler {
    private static let logger = Logger(subsystem: "audio-router", category: "Diagnostics")

    /// Ring of the most recent snapshots (~120 ≈ 1 h at a 30 s cadence) for a future
    /// Health-pane sparkline. Oldest first, newest last.
    private(set) var recent: [DiagnosticsSnapshot] = []
    private static let maxRecent = 120

    // Previous-sample state for the delta fields.
    private var previous: (cpuMachTime: UInt64, idleWakeups: UInt64, timestamp: Date)?

    // Watchdog streaks (consecutive samples over threshold), fed by `regressionWarnings`.
    private var highCPUStreak = 0
    private var highFootprintStreak = 0
    private static let sustainedSamples = 3
    private static let cpuWarnPercent = 5.0
    private static let footprintWarnBytes: UInt64 = 250 * 1024 * 1024

    /// `ri_user_time`/`ri_system_time` are in mach absolute time units; convert via the
    /// timebase (1/1 on Intel, 125/3 on Apple Silicon — do NOT assume nanoseconds).
    private static let timebase: mach_timebase_info_data_t = {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        return tb
    }()

    /// Take one sample. `activeRoutes`/`parkedRoutes` are carried through verbatim for
    /// the wiring layer. Delta fields are 0 on the first call.
    func sample(activeRoutes: Int, parkedRoutes: Int) -> DiagnosticsSnapshot {
        let now = Date()

        var cpuPercent = 0.0
        var wakeupDelta: UInt64 = 0
        let usage = Self.readRUsage()
        if let usage, let previous {
            let wallSeconds = now.timeIntervalSince(previous.timestamp)
            if wallSeconds > 0, usage.cpuMachTime >= previous.cpuMachTime {
                let machDelta = usage.cpuMachTime - previous.cpuMachTime
                let ns = Double(machDelta) * Double(Self.timebase.numer) / Double(Self.timebase.denom)
                cpuPercent = (ns / 1_000_000_000) / wallSeconds * 100
            }
            if usage.idleWakeups >= previous.idleWakeups {
                wakeupDelta = usage.idleWakeups - previous.idleWakeups
            }
        }
        if let usage {
            previous = (usage.cpuMachTime, usage.idleWakeups, now)
        }

        let snapshot = DiagnosticsSnapshot(
            timestamp: now,
            physFootprintBytes: Self.readPhysFootprint(),
            cpuPercentSinceLast: cpuPercent,
            idleWakeupsSinceLast: wakeupDelta,
            thermalState: ProcessInfo.processInfo.thermalState.rawValue,
            activeRouteCount: activeRoutes,
            parkedRouteCount: parkedRoutes
        )

        recent.append(snapshot)
        if recent.count > Self.maxRecent {
            recent.removeFirst(recent.count - Self.maxRecent)
        }
        return snapshot
    }

    /// Watchdog: call exactly once per snapshot (it advances the internal
    /// consecutive-sample streaks). Returns human-readable warnings once a condition has
    /// held for ≥3 consecutive samples: CPU above 5%, or footprint above 250 MB. Emits a
    /// single `info` log line only when warnings fire — never a per-sample log.
    func regressionWarnings(_ s: DiagnosticsSnapshot) -> [String] {
        highCPUStreak = s.cpuPercentSinceLast > Self.cpuWarnPercent ? highCPUStreak + 1 : 0
        highFootprintStreak = s.physFootprintBytes > Self.footprintWarnBytes ? highFootprintStreak + 1 : 0

        var warnings: [String] = []
        if highCPUStreak >= Self.sustainedSamples {
            warnings.append(
                "Sustained CPU: \(s.formattedCPU) for \(highCPUStreak) consecutive samples "
                    + "(threshold \(Int(Self.cpuWarnPercent))%; routes active=\(s.activeRouteCount) parked=\(s.parkedRouteCount))"
            )
        }
        if highFootprintStreak >= Self.sustainedSamples {
            warnings.append(
                "Sustained memory footprint: \(s.formattedFootprint) for \(highFootprintStreak) consecutive samples "
                    + "(threshold 250 MB)"
            )
        }
        if !warnings.isEmpty {
            Self.logger.info("Diagnostics regression: \(warnings.joined(separator: " | "), privacy: .public)")
        }
        return warnings
    }

    // MARK: C interop

    /// `phys_footprint` via `task_info(mach_task_self_, TASK_VM_INFO, …)` — the number
    /// Activity Monitor's Memory column shows. 0 on failure (never observed in practice).
    private static func readPhysFootprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        return UInt64(clamping: info.phys_footprint)
    }

    /// CPU time (user+system, mach absolute units) and package idle wakeups via
    /// `proc_pid_rusage(getpid(), RUSAGE_INFO_V4, …)`. V4 is the requested flavor and
    /// has `ri_pkg_idle_wkups` (present since V2); the struct/flavor constants come
    /// straight through `import Darwin` (libproc is part of libSystem — same route
    /// `ProcessDetector` uses for `proc_pidpath`).
    private static func readRUsage() -> (cpuMachTime: UInt64, idleWakeups: UInt64)? {
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
            }
        }
        guard result == 0 else { return nil }
        return (info.ri_user_time &+ info.ri_system_time, info.ri_pkg_idle_wkups)
    }
}
