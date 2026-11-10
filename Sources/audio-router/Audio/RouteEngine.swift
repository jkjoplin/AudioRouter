import Atomics
import CoreAudio
import Accelerate
import Foundation
import os.log

/// Captures one or more processes with a Core Audio process tap (CATap, macOS 14.2+)
/// and, in `.route` mode, re-renders that audio onto a chosen output device.
///
/// Unlike the original prototype (separate capture aggregate → cross-thread ring
/// buffer → separate playback aggregate), this uses the canonical single-aggregate
/// pattern from Apple's "Capturing system audio with Core Audio taps" sample and
/// `insidegui/AudioCap`:
///
///   - ONE private aggregate device owns both the tap (attached via the creation
///     dictionary's `kAudioAggregateDeviceTapListKey`, with drift compensation) and
///     the target output device (`kAudioAggregateDeviceSubDeviceListKey` +
///     MainSubDevice).
///   - ONE IOProc receives the tapped audio as *input* and the physical device as
///     *output* in the same callback, so there is no inter-aggregate clock drift,
///     no ring buffer, and no underflow class of bugs.
///   - The tap's real stream format is read from `kAudioTapPropertyFormat` rather
///     than assuming stereo Float32.
///
/// In `.meter` mode there is no output sub-device; the IOProc just computes RMS
/// from the tapped input so the CLI/UI can show levels.
final class RouteEngine {
    enum Mode: Equatable {
        /// Route the tapped audio onto `outputUID`, and — when `secondaryUID` is set —
        /// simultaneously onto a second output device (issue #27, "Spotify to both the
        /// speakers and AirPods"). Both devices live in the one aggregate; `outputUID` is
        /// the master clock (MainSubDevice) and the secondary is drift-compensated against it.
        case route(outputUID: String, secondaryUID: String?)
        case meter
    }

    private let logger = Logger(subsystem: "audio-router", category: "RouteEngine")

    private let processObjectIDs: [AudioObjectID]
    private let bundleIDs: [String]
    private let tapName: String
    let mode: Mode

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var tapUID = ""
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private(set) var isRunning = false
    /// Whether the aggregate's IOProc is currently started (its real-time thread is
    /// waking every ~10 ms). A live route can be parked with `suspendIO()` — the tap
    /// and aggregate stay allocated but IO stops — so this is distinct from `isRunning`.
    private var ioRunning = false
    /// Read from the control thread (the idle-suspension decision in `AudioRouter`).
    var isIORunning: Bool { ioRunning }

    /// The actual format the tap delivers (read from `kAudioTapPropertyFormat`).
    private(set) var tapFormat = AudioStreamBasicDescription()
    var sampleRate: Double { tapFormat.mSampleRate }
    var channelCount: Int { Int(tapFormat.mChannelsPerFrame) }

    /// One second-order (biquad) section's coefficients, already normalized (a0 = 1).
    /// Published by the control thread into `Shared` when the EQ gains change; read by
    /// the RT render each callback. A default section (b0 = 1, rest 0) is a pass-through.
    struct Biquad { var b0: Float = 1; var b1: Float = 0; var b2: Float = 0; var a1: Float = 0; var a2: Float = 0 }

    /// Direct-form-II-transposed delay memory for one biquad on one channel. Owned by the
    /// render thread (a separate heap block, `filterState`) so the RT thread never shares a
    /// mutable filter accumulator with the control thread — only the *coefficients* cross
    /// the boundary (via `Shared`), and those are word-sized float writes.
    private struct BiquadState { var z1: Float = 0; var z2: Float = 0 }

    /// The complete EQ target payload the control thread publishes to the render in ONE
    /// tear-free unit (issue #60): all three bands' coefficients plus the snap generation.
    /// Trivially copyable (plain floats + a word), so the render's validated copy is
    /// memcpy-class work with no ARC.
    struct EQTargets {
        var low = Biquad()
        var mid = Biquad()
        var high = Biquad()
        /// Monotonic count of snap REQUESTS, not a flag: the render compares it against the
        /// generation it last consumed (render-owned, in `EQTargetCache`) and snaps current =
        /// target on mismatch. The old one-shot `eqSnap` flag had a lost update — the render's
        /// clear (write 0) could race a fresh control-side request (write 1) and win, silently
        /// downgrading the requested snap to a ~20 ms ramp. A counter only the control thread
        /// writes cannot be lost. Riding inside the payload means a snap always applies to
        /// exactly the coefficient set it was published with.
        var snapGeneration: UInt32 = 0
    }

    /// Double-buffered, generation-stamped publish channel for `EQTargets` (issue #60): the
    /// control thread writes the INACTIVE bank then release-stores an incremented generation
    /// whose low bit selects the active bank; the render copies the active bank under a
    /// seqlock-style validated read. The old scheme (three raw 20-byte `Biquad`s in `Shared`)
    /// could tear mid-publish: adversarial review of #37 showed endpoint lerps stay inside the
    /// Schur stability triangle within the ±12 dB clamp (convexity), but a torn "rectangle
    /// corner" mix of two coefficient sets need not — and a transiently unstable biquad pushes
    /// inf/NaN into DF2T delay memory that never decays. With two banks a single publish never
    /// writes the bank a concurrent reader is copying; only a SECOND publish landing during one
    /// copy can, and the generation re-check catches exactly that case and retries.
    ///
    /// `@unchecked Sendable` for the same reason as `RouteRecordingRing`: a flat bag of raw
    /// pointers into fixed heap allocations, shared control/render under the single-writer +
    /// acquire/release discipline above, which the compiler cannot prove. A value type — the
    /// render block captures it by value with zero ARC.
    struct EQTargetStore: @unchecked Sendable {
        /// Two payload banks; the active one is `generation & 1`.
        let banks: UnsafeMutablePointer<EQTargets>
        /// Publish counter; low bit selects the active bank. Written only by the control
        /// thread (release store); read by the render (acquire) to select and validate.
        let generation: UnsafeAtomic<Int>

        /// Off-RT only. Pair with `destroy()`.
        static func allocate() -> EQTargetStore {
            let banks = UnsafeMutablePointer<EQTargets>.allocate(capacity: 2)
            banks.initialize(repeating: EQTargets(), count: 2)
            return EQTargetStore(banks: banks, generation: .create(0))
        }

        /// Releases the banks + atomic. Off-RT only, and — like the other render-visible heap
        /// blocks — only once the IOProc (the reader) can no longer fire.
        func destroy() {
            banks.deinitialize(count: 2)
            banks.deallocate()
            generation.destroy()
        }

        // MARK: Control side (single writer)

        /// The last-published targets. Control thread only — it is the sole writer, so a
        /// plain read of the active bank needs no validation.
        var current: EQTargets {
            banks[generation.load(ordering: .relaxed) & 1]
        }

        /// Publishes a complete target set: write the inactive bank, then release-store the
        /// incremented generation, so a reader that acquire-loads the new generation is
        /// guaranteed to observe the fully written payload. Control thread only (the single
        /// writer, so the relaxed load of its own last store is exact).
        func publish(_ targets: EQTargets) {
            // Writer-side seqlock fence: each bank write must be ordered AFTER the previous
            // publish's generation store as observed by the reader. The trailing release
            // store below only orders the writes *before it in this call* — on ARM64, stores
            // issued after a release store may become visible above it, so without this fence
            // publish #N+1's bank write could reach the reader before publish #N's generation
            // store, letting a reader mid-copy validate against a stable-looking generation
            // while the payload it copied was torn by the next publish.
            atomicMemoryFence(ordering: .releasing)
            let g = generation.load(ordering: .relaxed)
            banks[(g &+ 1) & 1] = targets
            generation.store(g &+ 1, ordering: .releasing)
        }

        /// Republishes the current targets with a bumped snap generation — a standalone
        /// "snap on the next callback" request (engine rebuild with the EQ engaged).
        func requestSnap() {
            var t = current
            t.snapGeneration &+= 1
            publish(t)
        }

        // MARK: Render side (RT thread)

        /// Seqlock-style validated copy of the active bank into `out`. Generation stable
        /// across the copy ⇒ the payload is internally consistent — return true. A publish
        /// raced the copy ⇒ retry, BOUNDED: on repeated collision return false (leaving `out`
        /// possibly torn — the caller must discard it and keep its previous snapshot for this
        /// callback, which is inaudible). Failing needs the control thread to complete two
        /// publishes inside each of three back-to-back microsecond-scale copies — practically
        /// unreachable, but the bound keeps the RT thread's worst case fixed. RT-safe: atomic
        /// loads, a fence, and POD copies — no locks, no allocation, no ARC.
        @inline(__always)
        func read(into out: inout EQTargets) -> Bool {
            var attempt = 0
            while attempt < 3 {
                let g1 = generation.load(ordering: .acquiring)
                out = banks[g1 & 1]
                // The payload copy must complete before the validating re-load; an acquire
                // fence orders prior loads against it (the classic seqlock reader pattern).
                atomicMemoryFence(ordering: .acquiring)
                if generation.load(ordering: .relaxed) == g1 { return true }
                attempt += 1
            }
            return false
        }
    }

    /// Render-owned cross-callback EQ target memory: the last target set the seqlock read
    /// validated (so a failed read can fall back to it) and the snap generation already
    /// consumed. Lives in its own heap block (`eqTargetCache`) with the same lifetime /
    /// leak-on-teardown-failure rules as `eqCoeffs`.
    private struct EQTargetCache {
        var targets = EQTargets()
        var consumedSnapGeneration: UInt32 = 0
    }

    /// Widest channel count the per-channel EQ state is sized for; channels beyond this get
    /// gain/pan but no EQ (stereo content — the norm here — never approaches it).
    private static let maxEQChannels = 8
    /// Bands per channel: low shelf, mid peak, high shelf (see `setEQ`).
    private static let eqBands = 3

    /// Shared state touched by both the control thread (gain, pan, EQ coefficients) and the
    /// real-time IO thread (level, and reads of everything else). Heap-allocated so the IO
    /// block captures a plain pointer and performs no ARC / allocation on the audio thread.
    /// Word-sized Float reads/writes are benign races here (a meter or a one-frame-late gain
    /// are fine). `tapBufferIndex` is resolved once on the control thread (before IO starts)
    /// and only read on the RT thread: which input buffer carries the tap (see
    /// `resolveTapBufferIndex`), or -1 to fall back to the highest-energy pick.
    /// `panL`/`panR` are the precomputed constant-power balance multipliers for the front
    /// L/R output channels (all trig is done control-side).
    /// The EQ TARGET coefficients do NOT live here: a 20-byte `Biquad` is 5 non-atomic float
    /// writes, so a large single publish (preset apply / CLI set-eq / config restore) racing a
    /// render read could tear into a transiently-unstable coefficient mix whose inf/NaN lands
    /// in the DF2T delay memory and never decays. They are published tear-free through
    /// `eqTargets` (an `EQTargetStore` — double-buffered banks + an atomic generation the
    /// render reads seqlock-style, issue #60); only the word-sized `eqEnabled` gate remains
    /// here. The render thread does not filter with the targets directly either: it keeps its
    /// own smoothed CURRENT coefficients (`eqCoeffs`) and ramps them toward the target once
    /// per callback so a live drag doesn't step-change coefficients under persistent DF2T
    /// delay memory (the zipper of issue #37).
    /// Global output-channel index at which the SECOND output device's channels begin in the
    /// aggregate's output-buffer walk (multi-output routes, issue #27). The aggregate
    /// concatenates its sub-devices' output streams in sub-device-list order — the main
    /// device first, then the secondary — so this equals the main device's output channel
    /// count. Resolved on the control thread (`resolveChannelLayout`) before IO starts and
    /// only read on the RT thread, which remaps each secondary output channel back to its
    /// source front channel. `-1` for a single-output route (no fan-out).
    private struct Shared {
        var gain: Float = 1.0
        var level: Float = 0.0
        var tapBufferIndex: Int32 = -1
        var secondaryChannelOffset: Int32 = -1
        var panL: Float = 1.0
        var panR: Float = 1.0
        var eqEnabled: Int32 = 0
    }
    private let shared = UnsafeMutablePointer<Shared>.allocate(capacity: 1)

    /// Tear-free EQ target publish channel (issue #60). Same lifetime as `shared`: created at
    /// init, destroyed in `deinit` only when the IOProc was provably destroyed (a still-live
    /// render block captures it by value, so its heap blocks are leaked otherwise). Targets
    /// persist across an engine stop/start, exactly as the old `Shared` fields did.
    private let eqTargets = EQTargetStore.allocate()

    /// Per-channel biquad delay memory (`maxEQChannels * eqBands` sections), owned by the
    /// render thread. Allocated before `AudioDeviceStart` and freed in `teardown()` after the
    /// IOProc is destroyed, so no render can touch freed memory. `nil` until a start allocates it.
    private var filterState: UnsafeMutablePointer<BiquadState>?

    /// The render thread's SMOOTHED CURRENT EQ coefficients (`eqBands` sections, shared across
    /// all channels — only the per-channel delay memory in `filterState` differs). Owned by the
    /// render thread: each callback it ramps these one-pole toward the control-published TARGET
    /// coefficients in `Shared`, so a live coefficient drag doesn't step under persistent delay
    /// memory (issue #37 zipper). Same lifetime / leak-on-teardown-failure rules as `filterState`
    /// (allocated before `AudioDeviceStart`, freed only once the IOProc is destroyed). Initialized
    /// to pass-through so a stray read before the first snap is transparent. `nil` until a start allocates it.
    private var eqCoeffs: UnsafeMutablePointer<Biquad>?

    /// Render-owned `EQTargetCache` heap block (last validated target snapshot + consumed snap
    /// generation), written only by the render thread between callbacks. Same lifetime / leak
    /// rules as `eqCoeffs`. A fresh allocation has `consumedSnapGeneration = 0`, so after a
    /// rebuild the first mismatch against the persistent store's generation snaps cleanly.
    /// `nil` until a start allocates it.
    private var eqTargetCache: UnsafeMutablePointer<EQTargetCache>?

    /// Scratch holding each source channel's EQ-filtered samples for the current callback,
    /// `maxEQChannels * maxRenderFrames` floats, owned by the render thread. A multi-output
    /// route fans one source channel out to BOTH devices' front channels; running the biquad
    /// inline per output write would advance that channel's stateful delay memory twice per
    /// callback (corrupting the filter). So EQ is applied ONCE per source channel into this
    /// scratch BEFORE the fan-out, then each output write reads the filtered value and applies
    /// the stateless gain/pan. Same lifetime rules as `filterState` (freed only once the IOProc
    /// is destroyed). `nil` until a start allocates it.
    private var eqScratch: UnsafeMutablePointer<Float>?
    /// The lock-free SPSC ring the render thread writes recorded frames into.
    /// Allocated UNCONDITIONALLY at start (a fixed ~8 s stereo buffer, ~3 MB) and gated at
    /// write time by the ring's own `armed` atomic, so arming a recording never allocates on
    /// any thread — it just flips the flag. Captured by value into the render block (all pointers, no ARC).
    /// Freed alongside the other render buffers, only once the IOProc can no longer fire.
    private var recordingRing: RouteRecordingRing?
    /// Independent SPSC consumer for classification. Recording keeps its own consumer.
    private var analysisRing: RouteRecordingRing?

    /// Control-thread only. The ring never escapes this engine, so a health rebuild
    /// cannot free storage while an analysis worker is reading it. Workers get copies.
    func analysisSamples(enabled: Bool) -> [Float] {
        guard let ring = analysisRing, isRunning else { return [] }
        if !enabled { ring.disarm(); return [] }
        if !ring.isArmed { ring.discardAvailable(); ring.arm(); return [] }
        let count = min(ring.availableFrames(), max(1, Int(renderSampleRate)))
        guard count > 0 else { return [] }
        var samples = [Float](repeating: 0, count: count * 2)
        let frames = samples.withUnsafeMutableBufferPointer { ring.read(into: $0.baseAddress!, maxFrames: count) }
        return Array(samples.prefix(frames * 2))
    }
    /// Frames the EQ scratch is sized for — the aggregate's IO buffer frame size (floored to a
    /// generous 16384-frame headroom, ~512 KB at 8ch). A callback delivering more frames than
    /// this skips EQ for that callback rather than overrun; a genuine, persistent buffer-size
    /// increase is caught by the `kAudioDevicePropertyBufferFrameSize` health listener, which
    /// rebuilds the engine (re-sizing this scratch), so EQ can't be bypassed indefinitely.
    private var maxRenderFrames = 0
    /// False when `AudioDeviceDestroyIOProcID` failed at teardown — the render block may
    /// still be live, so the heap blocks it captures must be leaked, never freed.
    private var ioProcDestroyed = true

    /// One-shot latch so the `setEQ` zero-sample-rate guard logs once instead of on every
    /// slider move while the rate is degenerate.
    private var didWarnEQSampleRate = false

    /// The sample rate the render thread actually runs at — the aggregate's nominal rate
    /// (sub-devices, including the tap, are rate-converted to it), falling back to the tap
    /// format. EQ coefficients are computed against this; a rate change rebuilds the engine
    /// (health listener), so `start()` recomputes them via a fresh `setEQ`.
    private(set) var renderSampleRate: Double = 0

    /// The input-buffer index render should treat as the tap, resolved deterministically
    /// at setup (or -1 = fall back to the highest-energy input buffer). Kept for logging.
    private(set) var tapBufferIndex: Int = -1

    /// The resolved real output device id (route mode only). Used both to resolve the tap
    /// buffer index (distinguishing the sub-device's own input streams from the tap) and
    /// to register health listeners on the physical device.
    private var outputDeviceID = AudioObjectID(kAudioObjectUnknown)

    /// The resolved real device id of the SECONDARY output (multi-output routes, issue #27),
    /// or `kAudioObjectUnknown` for a single-output route. Used to subtract the second device's
    /// own input streams when resolving the tap buffer (a second composite device also injects
    /// input streams), to count its output channels for the fan-out offset, and to register its
    /// own health listeners.
    private var secondaryDeviceID = AudioObjectID(kAudioObjectUnknown)

    /// Called on the main queue when a health listener concludes the route needs a full
    /// rebuild — an output-device sample-rate renegotiation (the Bluetooth silent-death
    /// case) or the device going away without a device-list change (so `reconcileRoutes`
    /// never fires). Set by `AudioRouter` when it creates the route. The engine debounces
    /// a burst of listener callbacks into one call (~1 s trailing).
    var onNeedsRestart: (() -> Void)?

    /// Registered health-property listeners, kept so teardown can remove the exact same
    /// block instances (`AudioObjectRemovePropertyListenerBlock` matches by block).
    private var healthListeners: [(object: AudioObjectID,
                                   address: AudioObjectPropertyAddress,
                                   block: AudioObjectPropertyListenerBlock)] = []

    /// Instant-wake listeners installed while parked (issue #73): fire when the tapped
    /// process starts producing output audio, so resume is event-driven (ms) instead of
    /// waiting for the ~1.5 s poll. Same removal bookkeeping as `healthListeners`.
    private var wakeListeners: [(object: AudioObjectID,
                                 address: AudioObjectPropertyAddress,
                                 block: AudioObjectPropertyListenerBlock)] = []

    /// Optional observer hook — fired on the main queue after a parked route resumed
    /// itself from a process-audio event (the engine resumes on its own; `AudioRouter`
    /// uses this only for bookkeeping/logging).
    var onParkedWake: (() -> Void)?

    /// Trailing-debounce work item coalescing a burst of health callbacks into one restart.
    private var pendingRestart: DispatchWorkItem?

    var currentLevel: Float { shared.pointee.level }

    /// Fakes a live level for `audio-router ui-snapshot` (preview process only), so halos and
    /// the signal-flow map can be drawn without a running tap.
    func setPreviewLevel(_ level: Float) {
        guard ProcessInfo.processInfo.environment["AUDIO_ROUTER_PREVIEW"] == "1" else { return }
        shared.pointee.level = level
    }

    init(processObjectIDs: [AudioObjectID], bundleIDs: [String] = [], name: String, mode: Mode) {
        self.processObjectIDs = processObjectIDs
        self.bundleIDs = bundleIDs
        self.tapName = name
        self.mode = mode
        shared.initialize(to: Shared())
    }

    deinit {
        stop()
        // Same rationale as the filter-state guard in `teardown()`: if Core Audio refused
        // to destroy the IOProc, its render block still captures `shared` by value —
        // leak the block rather than hand the RT thread freed memory.
        guard ioProcDestroyed else { return }
        shared.deinitialize(count: 1)
        shared.deallocate()
        eqTargets.destroy()
    }

    /// 0.0 (silent) ... 4.0 (+12 dB boost). Applied per-sample on the IO thread.
    func setGain(_ gain: Float) {
        shared.pointee.gain = max(0.0, min(4.0, gain))
    }

    /// Stereo balance, −1 (full left) … 0 (center) … +1 (full right). Applied only to the
    /// front L/R output channels. Constant-power law, normalized so center is unity gain
    /// (`cos`/`sin` of the pan angle scaled by √2) rather than the −3 dB a bare constant-power
    /// curve gives at center — otherwise every centered route would quietly lose 3 dB the
    /// moment this feature shipped. The two multipliers are precomputed here (control thread)
    /// and published; the RT render only multiplies. A hard pan boosts its side by 3 dB, which
    /// can clip already-hot audio — an accepted trade for the user's explicit full-pan choice.
    func setBalance(_ balance: Float) {
        let b = max(-1.0, min(1.0, balance))
        let angle = (b + 1.0) * Float.pi / 4.0
        let norm = Float(2).squareRoot()
        shared.pointee.panL = cos(angle) * norm
        shared.pointee.panR = sin(angle) * norm
    }

    /// Sets the 3-band EQ (low shelf 250 Hz, mid peak 1 kHz Q≈0.9, high shelf 4 kHz), each
    /// gain in dB (−12…+12). RBJ-cookbook coefficients are computed here (control thread) at
    /// `renderSampleRate` and published as the render's TARGET coefficients through the
    /// tear-free `eqTargets` store (write the inactive bank, release-store the generation —
    /// issue #60), so the render can never observe a mixed set from two publishes; the render
    /// thread then ramps its own smoothed CURRENT coefficients toward them each callback so a
    /// live drag never step-changes coefficients under persistent delay memory (issue #37).
    /// Toggling `enabled` on resets the filter delay memory so a burst of stale state can't thump
    /// when the band re-engages (zeroing floats the render thread may read concurrently is benign)
    /// and bumps the payload's snap generation so re-engaging jumps straight to the target
    /// instead of ramping up from stale/passthrough values. At 0 dB the coefficients are
    /// mathematically a pass-through, so a flat-but-enabled EQ is transparent.
    func setEQ(enabled: Bool, low: Float, mid: Float, high: Float) {
        let fs = renderSampleRate > 0 ? renderSampleRate : tapFormat.mSampleRate
        // A zero (or negative) sample rate makes w0 = 2π·f0/fs infinite → NaN RBJ coefficients.
        // Publishing those would poison the render's biquad state. Skip coefficient computation
        // and publication entirely (leave the last-good/passthrough coefficients in place) and
        // log once rather than on every slider move.
        guard fs > 0 else {
            if !didWarnEQSampleRate {
                logger.warning("setEQ: no positive sample rate [\(self.tapName, privacy: .public)] — skipping coefficient publication")
                didWarnEQSampleRate = true
            }
            return
        }
        let wasEnabled = shared.pointee.eqEnabled != 0
        let snap = enabled && !wasEnabled
        if snap { resetFilterState() }
        var t = eqTargets.current
        t.low = Self.lowShelf(dB: low, f0: 250, fs: fs)
        t.mid = Self.peaking(dB: mid, f0: 1000, q: 0.9, fs: fs)
        t.high = Self.highShelf(dB: high, f0: 4000, fs: fs)
        if snap { t.snapGeneration &+= 1 }
        eqTargets.publish(t)
        shared.pointee.eqEnabled = enabled ? 1 : 0
        // A successful publish ends the bad-sample-rate episode: re-arm the once-only warning
        // so a later recurrence isn't silently swallowed by the latched flag.
        didWarnEQSampleRate = false
    }

    /// Zeroes every biquad's delay memory. Safe to call while the render thread runs: each
    /// field is a single-word float, so a torn read is at most one benignly-stale sample.
    private func resetFilterState() {
        guard let fs = filterState else { return }
        let count = Self.maxEQChannels * Self.eqBands
        for i in 0..<count { fs[i] = BiquadState() }
    }

    // MARK: - Biquad coefficients (RBJ Audio-EQ cookbook, normalized to a0 = 1)

    /// Peaking EQ centered at `f0` with quality `q` and `dB` gain.
    private static func peaking(dB: Float, f0: Double, q: Double, fs: Double) -> Biquad {
        let A = pow(10.0, Double(dB) / 40.0)
        let w0 = 2.0 * Double.pi * f0 / fs
        let cw = cos(w0), sw = sin(w0)
        let alpha = sw / (2.0 * q)
        let b0 = 1 + alpha * A
        let b1 = -2 * cw
        let b2 = 1 - alpha * A
        let a0 = 1 + alpha / A
        let a1 = -2 * cw
        let a2 = 1 - alpha / A
        return normalize(b0, b1, b2, a0, a1, a2)
    }

    /// Low-shelf filter with corner `f0` and `dB` gain (shelf slope S = 1).
    private static func lowShelf(dB: Float, f0: Double, fs: Double) -> Biquad {
        let A = pow(10.0, Double(dB) / 40.0)
        let w0 = 2.0 * Double.pi * f0 / fs
        let cw = cos(w0), sw = sin(w0)
        let alpha = sw / 2.0 * ((A + 1 / A) * (1 / 1.0 - 1) + 2).squareRoot()
        let twoSqrtAalpha = 2 * A.squareRoot() * alpha
        let b0 = A * ((A + 1) - (A - 1) * cw + twoSqrtAalpha)
        let b1 = 2 * A * ((A - 1) - (A + 1) * cw)
        let b2 = A * ((A + 1) - (A - 1) * cw - twoSqrtAalpha)
        let a0 = (A + 1) + (A - 1) * cw + twoSqrtAalpha
        let a1 = -2 * ((A - 1) + (A + 1) * cw)
        let a2 = (A + 1) + (A - 1) * cw - twoSqrtAalpha
        return normalize(b0, b1, b2, a0, a1, a2)
    }

    /// High-shelf filter with corner `f0` and `dB` gain (shelf slope S = 1).
    private static func highShelf(dB: Float, f0: Double, fs: Double) -> Biquad {
        let A = pow(10.0, Double(dB) / 40.0)
        let w0 = 2.0 * Double.pi * f0 / fs
        let cw = cos(w0), sw = sin(w0)
        let alpha = sw / 2.0 * ((A + 1 / A) * (1 / 1.0 - 1) + 2).squareRoot()
        let twoSqrtAalpha = 2 * A.squareRoot() * alpha
        let b0 = A * ((A + 1) + (A - 1) * cw + twoSqrtAalpha)
        let b1 = -2 * A * ((A - 1) + (A + 1) * cw)
        let b2 = A * ((A + 1) + (A - 1) * cw - twoSqrtAalpha)
        let a0 = (A + 1) - (A - 1) * cw + twoSqrtAalpha
        let a1 = 2 * ((A - 1) - (A + 1) * cw)
        let a2 = (A + 1) - (A - 1) * cw - twoSqrtAalpha
        return normalize(b0, b1, b2, a0, a1, a2)
    }

    private static func normalize(_ b0: Double, _ b1: Double, _ b2: Double,
                                  _ a0: Double, _ a1: Double, _ a2: Double) -> Biquad {
        Biquad(b0: Float(b0 / a0), b1: Float(b1 / a0), b2: Float(b2 / a0),
               a1: Float(a1 / a0), a2: Float(a2 / a0))
    }

    // MARK: - Lifecycle

    func start() throws {
        guard !isRunning else { return }

        // Non-prompting gate: the Grant button / launch flow handles prompting.
        // Attempting tap creation without the permission would itself pop the system
        // dialog, so refuse cleanly here instead.
        guard Permissions.hasScreenAndSystemAudioRecording else {
            throw NSError(domain: "RouteEngine", code: 100,
                          userInfo: [NSLocalizedDescriptionKey: "Screen & System Audio Recording permission is required."])
        }

        // The 'nope' (1852797029) error can briefly occur right after a fresh grant
        // becomes effective. Retry with backoff — but do NOT re-request the
        // permission here (that would re-prompt / re-open Settings in a loop).
        var lastError: Error?
        for attempt in 1...8 {
            do {
                try createTap()
                try readTapFormat()
                try createAggregate()
                resolveRenderSampleRate()   // EQ coefficients are computed against this
                allocateRenderBuffers()     // must precede AudioDeviceStart (the block captures them)
                resolveOutputDeviceID()     // resolves both the primary and the secondary device
                resolveTapBufferIndex() // must run before AudioDeviceStart (writes `shared`)
                resolveChannelLayout()  // secondary fan-out offset; also before AudioDeviceStart
                try installAndStartIOProc()
                logAggregateTopology()
                isRunning = true
                registerHealthListeners() // after a successful start; removed in teardown()
                logger.info("RouteEngine started (\(self.tapName), \(self.channelCount)ch @ \(self.sampleRate, format: .fixed(precision: 0))Hz)")
                return
            } catch {
                lastError = error
                teardown() // clean any partial objects before retrying
                if Permissions.isTapCreationNoPermissionError(error), attempt < 8 {
                    Thread.sleep(forTimeInterval: 0.6)
                    continue
                } else if !Permissions.isTapCreationNoPermissionError(error) {
                    throw error
                }
            }
        }
        throw lastError ?? NSError(domain: "RouteEngine", code: -1)
    }

    func stop() {
        guard isRunning || aggregateID != kAudioObjectUnknown || tapID != kAudioObjectUnknown else { return }
        teardown()
        isRunning = false
        logger.info("RouteEngine stopped (\(self.tapName))")
    }

    // MARK: - Idle suspend / resume (battery)

    /// Parks a live route without tearing it down: stops the aggregate's IOProc (so the
    /// output device's real-time thread stops waking every ~10 ms to render zeros for a
    /// silent app) while the tap and aggregate stay allocated, ready to resume instantly.
    /// The decision to park an idle route lives in `AudioRouter`; this is the mechanism.
    /// Control-thread only (normal HAL calls) — never call from the RT render block.
    /// Idempotent, and a no-op once `stop()` has torn the route down.
    func suspendIO(wakePIDs: [pid_t] = []) {
        guard isRunning, ioRunning, let proc = ioProcID, aggregateID != kAudioObjectUnknown else { return }
        let status = AudioDeviceStop(aggregateID, proc)
        guard status == noErr else {
            logger.error("suspendIO: AudioDeviceStop failed (\(status)) [\(self.tapName)]")
            return
        }
        ioRunning = false
        // No callback will update the meter while parked; hold it at 0 so the UI
        // doesn't show a frozen level.
        shared.pointee.level = 0
        // Issue #73 (hardware-verified): `mutedWhenTapped` only silences the app's normal
        // output path while something is actively reading the tap. With the IOProc parked,
        // CoreAudio reverts the app to the default device — first audio after a long pause
        // leaked to the wrong speakers until the poll resumed us. Hold a hard mute while
        // parked (worst case is a breath of silence, never the wrong output), and arm an
        // event listener so resume is immediate rather than polled.
        setTapMuteBehavior(.muted)
        armWakeListeners(pids: wakePIDs)
        logger.info("RouteEngine IO suspended (\(self.tapName))")
    }

    /// Resumes a route parked by `suspendIO()`. The gain the render block reads lives in
    /// `shared` and is untouched by suspend, so playback returns at exactly the level it
    /// left — nothing to reapply. Control-thread only. Idempotent, and impossible after
    /// `stop()` (no IOProc / aggregate to restart).
    func resumeIO() {
        guard isRunning, !ioRunning, let proc = ioProcID, aggregateID != kAudioObjectUnknown else { return }
        let status = AudioDeviceStart(aggregateID, proc)
        guard status == noErr else {
            logger.error("resumeIO: AudioDeviceStart failed (\(status)) [\(self.tapName)]")
            return
        }
        ioRunning = true
        // Start first, THEN relax the park-time hard mute back to normal semantics — the
        // IOProc is already reading the tap, so there is no instant where the app is on
        // the normal path. Wake listeners are only for the parked state; drop them.
        setTapMuteBehavior(.mutedWhenTapped)
        removeWakeListeners()
        logger.info("RouteEngine IO resumed (\(self.tapName))")
    }

    /// Rewrites the live tap's mute behavior (park = `.muted`, running = `.mutedWhenTapped`)
    /// by round-tripping `kAudioTapPropertyDescription`. Best-effort: on any failure the
    /// route still works — the wake listener just can't guarantee a leak-free park.
    /// Control-thread only.
    private func setTapMuteBehavior(_ behavior: CATapMuteBehavior) {
        guard tapID != kAudioObjectUnknown, mode != .meter else { return }
        var addr = CA.address(kAudioTapPropertyDescription)
        var desc: CATapDescription?
        var size = UInt32(MemoryLayout<CATapDescription?>.size)
        let get = withUnsafeMutablePointer(to: &desc) {
            AudioObjectGetPropertyData(tapID, &addr, 0, nil, &size, $0)
        }
        guard get == noErr, let live = desc else {
            logger.error("setTapMuteBehavior: read description failed (\(get)) [\(self.tapName)]")
            return
        }
        guard live.muteBehavior != behavior else { return }
        live.muteBehavior = behavior
        var updated: CATapDescription? = live
        let set = withUnsafeMutablePointer(to: &updated) {
            AudioObjectSetPropertyData(tapID, &addr, 0, nil, size, $0)
        }
        guard set == noErr else {
            logger.error("setTapMuteBehavior: write failed (\(set)) [\(self.tapName)]")
            return
        }
        // Read back and log conclusively — hardware bring-up for #73 needs to know
        // whether the HAL actually honors a live mute-behavior rewrite.
        var check: CATapDescription?
        let verify = withUnsafeMutablePointer(to: &check) {
            AudioObjectGetPropertyData(tapID, &addr, 0, nil, &size, $0)
        }
        let applied = (verify == noErr) ? check?.muteBehavior == behavior : false
        logger.info("setTapMuteBehavior → \(behavior.rawValue) applied=\(applied) [\(self.tapName)]")
    }

    /// Installs a main-queue listener on each tapped process object's "is producing
    /// output audio" property. For a PID tap the objects are already known; a bundle
    /// tap translates the caller-supplied live pids. A process object that can't be
    /// resolved (app quit while parked) is skipped — the poll remains the fallback.
    private func armWakeListeners(pids: [pid_t]) {
        removeWakeListeners()
        var objects = processObjectIDs
        if objects.isEmpty {
            objects = pids.compactMap { Self.processObject(forPID: $0) }
        }
        for object in objects {
            var addr = CA.address(kAudioProcessPropertyIsRunningOutput)
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                guard let self, self.isRunning, !self.ioRunning else { return }
                let producing: UInt32 = CA.read(object,
                                                CA.address(kAudioProcessPropertyIsRunningOutput),
                                                default: 0) ?? 0
                if producing != 0 {
                    self.logger.info("Parked route woke on process-audio event (\(self.tapName))")
                    self.resumeIO()
                    self.onParkedWake?()
                }
            }
            let status = AudioObjectAddPropertyListenerBlock(object, &addr, DispatchQueue.main, block)
            if status == noErr {
                wakeListeners.append((object, addr, block))
            } else {
                logger.error("armWakeListeners: add failed (\(status)) [\(self.tapName)]")
            }
        }
    }

    private func removeWakeListeners() {
        for var listener in wakeListeners {
            AudioObjectRemovePropertyListenerBlock(listener.object, &listener.address,
                                                   DispatchQueue.main, listener.block)
        }
        wakeListeners.removeAll()
    }

    /// pid → HAL process object, via the system object's translate property.
    private static func processObject(forPID pid: pid_t) -> AudioObjectID? {
        var qualifier = pid
        var object = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var addr = CA.address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr,
                                                UInt32(MemoryLayout<pid_t>.size), &qualifier,
                                                &size, &object)
        return (status == noErr && object != kAudioObjectUnknown) ? object : nil
    }

    // MARK: - Recording buffer

    /// True while the render thread is copying frames into the recording ring.
    var isRecordingBuffer: Bool { recordingRing?.isArmed ?? false }

    /// Hands the caller the recording ring + the sample rate the frames are written at (so
    /// `RouteRecorder` writes a correctly-clocked file). Does NOT reset or arm the ring — the
    /// `RouteRecorder` owns that (reset + arm on its writer queue, disarm + quiesce on stop),
    /// so all producer-quiescence happens off the control thread. Returns nil for a metering
    /// engine or one not currently running (nothing to record). Control-thread only.
    func startRecordingBuffer() -> (ring: RouteRecordingRing, sampleRate: Double)? {
        guard isRunning, mode != .meter, let ring = recordingRing else { return nil }
        let rate = renderSampleRate > 0 ? renderSampleRate : tapFormat.mSampleRate
        return (ring, rate)
    }

    /// Disarms the recording capture (the render thread stops writing). Idempotent and safe
    /// to call even when nothing is recording. The ring stays allocated; the recorder does its
    /// final drain from it, then it's reused/freed as usual.
    func stopRecordingBuffer() {
        recordingRing?.disarm()
    }

    /// Destroy in the reverse of creation order: stop IO → destroy IOProc →
    /// destroy aggregate → destroy tap. Safe to call with partial state.
    private func teardown() {
        // Remove health + wake listeners BEFORE destroying the aggregate / output device,
        // using the same block instances they were registered with.
        removeHealthListeners()
        removeWakeListeners()
        if aggregateID != kAudioObjectUnknown {
            if let proc = ioProcID {
                AudioDeviceStop(aggregateID, proc)
                let status = AudioDeviceDestroyIOProcID(aggregateID, proc)
                if status != noErr {
                    // Core Audio may still hold the render block (a wedged/vanishing
                    // device can fail the destroy) — freeing the heap blocks it captures
                    // (`shared`, `filterState`, `eqCoeffs`, `eqScratch`, `eqTargetCache`,
                    // the `eqTargets` store, the recording ring) would be a use-after-free
                    // on the RT thread. Leak them instead; the engine is being discarded anyway.
                    ioProcDestroyed = false
                    logger.error("teardown: AudioDeviceDestroyIOProcID failed (\(status)) [\(self.tapName)] — leaking render state")
                }
                ioProcID = nil
            }
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = kAudioObjectUnknown
        }
        ioRunning = false
        outputDeviceID = kAudioObjectUnknown
        secondaryDeviceID = kAudioObjectUnknown
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = kAudioObjectUnknown
        }
        // The IOProc (the only render-thread reader of `filterState`/`eqCoeffs`/`eqScratch`/the
        // recording ring) is destroyed above — release the render buffers only when that
        // destruction actually SUCCEEDED. If it failed, `ioProcDestroyed` stays false (it is never
        // reset), so the blocks are leaked here AND on any subsequent `allocateRenderBuffers`
        // (which re-checks the flag before freeing) because a still-live render block may read
        // them indefinitely.
        if ioProcDestroyed { freeRenderBuffers() }
    }

    // MARK: - Creation

    private func createTap() throws {
        let desc: CATapDescription
        if !processObjectIDs.isEmpty {
            desc = CATapDescription(stereoMixdownOfProcesses: processObjectIDs)
        } else if !bundleIDs.isEmpty, #available(macOS 26.0, *) {
            // Bundle-ID taps survive pid changes and attach before the app makes
            // sound — only available on very new macOS.
            let d = CATapDescription()
            d.bundleIDs = bundleIDs
            d.isMixdown = true
            desc = d
        } else {
            throw NSError(domain: "RouteEngine", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "No process or bundle id to tap."])
        }

        desc.name = tapName
        desc.isPrivate = true
        desc.isMixdown = true
        desc.muteBehavior = (mode == .meter) ? .unmuted : .mutedWhenTapped

        var newTapID = AudioObjectID(kAudioObjectUnknown)
        let status = AudioHardwareCreateProcessTap(desc, &newTapID)
        guard status == noErr, newTapID != kAudioObjectUnknown else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status),
                          userInfo: [NSLocalizedDescriptionKey: "AudioHardwareCreateProcessTap failed (\(status))"])
        }
        tapID = newTapID

        guard let uid = CA.readString(tapID, CA.address(kAudioTapPropertyUID)) else {
            throw NSError(domain: "RouteEngine", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "Could not read tap UID."])
        }
        tapUID = uid
    }

    private func readTapFormat() throws {
        guard let asbd = CA.read(tapID, CA.address(kAudioTapPropertyFormat),
                                 default: AudioStreamBasicDescription()) else {
            throw NSError(domain: "RouteEngine", code: 4,
                          userInfo: [NSLocalizedDescriptionKey: "Could not read tap format."])
        }
        tapFormat = asbd
    }

    private func createAggregate() throws {
        let aggUID = "audio-router.agg.\(UUID().uuidString)"
        var desc: [String: Any] = [
            kAudioAggregateDeviceNameKey as String: "audio-router-\(tapName)",
            kAudioAggregateDeviceUIDKey as String: aggUID,
            kAudioAggregateDeviceIsPrivateKey as String: true,
            kAudioAggregateDeviceIsStackedKey as String: false,
            kAudioAggregateDeviceTapAutoStartKey as String: true,
            // The tap MUST be supplied here at creation — not via a post-creation
            // SetProperty(kAudioAggregateDevicePropertyTapList) call (that was the
            // prototype's silent-failure bug).
            kAudioAggregateDeviceTapListKey as String: [
                [
                    kAudioSubTapUIDKey as String: tapUID,
                    kAudioSubTapDriftCompensationKey as String: true,
                ]
            ],
        ]

        if case .route(let outputUID, let secondaryUID) = mode {
            // The primary device is the master clock (MainSubDevice); it carries no drift
            // key. A second output device (issue #27) is added to the SubDeviceList AFTER it
            // and drift-compensated against the master — exactly what a macOS multi-output
            // ("aggregate") device does, so the two clocks stay aligned without a ring buffer.
            desc[kAudioAggregateDeviceMainSubDeviceKey as String] = outputUID
            var subDevices: [[String: Any]] = [
                [kAudioSubDeviceUIDKey as String: outputUID]
            ]
            if let secondaryUID {
                subDevices.append([
                    kAudioSubDeviceUIDKey as String: secondaryUID,
                    kAudioSubDeviceDriftCompensationKey as String: true,
                ])
            }
            desc[kAudioAggregateDeviceSubDeviceListKey as String] = subDevices
        }

        var newAggID = AudioObjectID(kAudioObjectUnknown)
        let status = AudioHardwareCreateAggregateDevice(desc as CFDictionary, &newAggID)
        guard status == noErr, newAggID != kAudioObjectUnknown else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status),
                          userInfo: [NSLocalizedDescriptionKey: "AudioHardwareCreateAggregateDevice failed (\(status))"])
        }
        aggregateID = newAggID
    }

    private func installAndStartIOProc() throws {
        guard aggregateID != kAudioObjectUnknown else {
            throw NSError(domain: "RouteEngine", code: -1)
        }

        let state = shared
        let routing = (mode != .meter)
        guard let eqState = filterState else {
            throw NSError(domain: "RouteEngine", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "Filter state not allocated"])
        }
        // `eqCoeffs`/`eqScratch` are allocated in the same `allocateRenderBuffers` pass as
        // `filterState`, so in the current start ordering they are non-nil whenever it is. Guard
        // them the same way rather than capturing silently-nil optionals: a future start-ordering
        // refactor that leaves one unallocated would otherwise disable EQ for the whole session
        // with no error. The IOProc block then captures non-optionals.
        guard let coeffs = eqCoeffs else {
            throw NSError(domain: "RouteEngine", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "EQ render state not allocated"])
        }
        guard let scratch = eqScratch else {
            throw NSError(domain: "RouteEngine", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "EQ render state not allocated"])
        }
        guard let targetCache = eqTargetCache else {
            throw NSError(domain: "RouteEngine", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "EQ render state not allocated"])
        }
        let scratchFrames = maxRenderFrames
        let renderRate = renderSampleRate
        let ring = recordingRing
        let analysis = analysisRing
        let targetStore = eqTargets

        // nil queue ⇒ the block is invoked directly on the real-time IO thread,
        // which is required to meet the output deadline in route mode.
        let status = AudioDeviceCreateIOProcIDWithBlock(&ioProcID, aggregateID, nil) {
            _, inInputData, _, outOutputData, _ in
            RouteEngine.render(inInputData: inInputData,
                               outOutputData: outOutputData,
                               routing: routing,
                               state: state,
                               eqState: eqState,
                               eqCoeffs: coeffs,
                               eqTargetStore: targetStore,
                               eqTargetCache: targetCache,
                               eqScratch: scratch,
                               maxRenderFrames: scratchFrames,
                               sampleRate: renderRate,
                               recordingRing: ring,
                               analysisRing: analysis)
        }
        guard status == noErr, ioProcID != nil else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status),
                          userInfo: [NSLocalizedDescriptionKey: "AudioDeviceCreateIOProcIDWithBlock failed (\(status))"])
        }

        let startStatus = AudioDeviceStart(aggregateID, ioProcID)
        guard startStatus == noErr else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(startStatus))
        }
        ioRunning = true
    }

    // MARK: - Output-device / tap-buffer resolution (control thread only)

    /// Resolves the mode's output UID to the real physical device id via the documented
    /// `kAudioHardwarePropertyTranslateUIDToDevice` selector (no device enumeration).
    /// Meter mode has no output sub-device, so this is a no-op there.
    /// Reads the aggregate's nominal sample rate (what the render thread runs at, since the
    /// tap sub-device is rate-converted to it), falling back to the tap format. EQ frequencies
    /// are computed against this. Control-thread only, after the aggregate exists.
    private func resolveRenderSampleRate() {
        let aggRate: Double = CA.read(aggregateID, CA.address(kAudioDevicePropertyNominalSampleRate),
                                      default: Double(0)) ?? 0
        renderSampleRate = aggRate > 0 ? aggRate : tapFormat.mSampleRate
        // When BOTH the aggregate nominal rate and the tap format rate resolve non-positive, the
        // render-side `a = 1` snap keeps the EQ ramp safe, but the underlying cause (a device
        // reporting no rate) is otherwise undiagnosable. Surface it once, control-side.
        if renderSampleRate <= 0 {
            logger.warning("resolveRenderSampleRate: no positive sample rate (aggregate & tap both <= 0) [\(self.tapName, privacy: .public)]")
        }
    }

    /// Allocates (or reallocates) the render thread's heap buffers, zeroed: the per-channel
    /// biquad delay memory, and the EQ scratch (sized to the aggregate's IO buffer frame size,
    /// floored for headroom) used to pre-filter a source channel once before fanning it out to
    /// both output devices. Freed in `teardown()` after the IOProc is destroyed. Control-thread
    /// only, before IO starts (must run after the aggregate exists so the buffer size is known).
    private func allocateRenderBuffers() {
        // Normally the previous allocation is freed before re-allocating. But if the LAST
        // teardown's `AudioDeviceDestroyIOProcID` failed, `ioProcDestroyed` is false: its render
        // block may still be live and reading these blocks, so freeing them here would be a
        // use-after-free on the RT thread (the same reason teardown/deinit leak them). In that
        // case LEAK the old pointers — nil them out without deallocating — and allocate fresh.
        if ioProcDestroyed {
            freeRenderBuffers()
        } else {
            // Deliberate leak (see teardown): the previous IOProc could not be destroyed, so
            // its render block may still read these. Not silent — every restart down this
            // path abandons another full render-state set, so surface it.
            logger.warning("allocateRenderBuffers: previous IOProc destroy failed — leaking another render-state set [\(self.tapName, privacy: .public)]")
            filterState = nil
            eqCoeffs = nil
            eqScratch = nil
            eqTargetCache = nil
            recordingRing = nil
            analysisRing = nil
        }
        let count = Self.maxEQChannels * Self.eqBands
        let ptr = UnsafeMutablePointer<BiquadState>.allocate(capacity: count)
        ptr.initialize(repeating: BiquadState(), count: count)
        filterState = ptr

        // The render thread's smoothed current EQ coefficients (one set of `eqBands`, shared
        // across channels), initialized to pass-through so a read before the first snap is
        // transparent. A live drag ramps these toward the target (issue #37).
        let coeffs = UnsafeMutablePointer<Biquad>.allocate(capacity: Self.eqBands)
        coeffs.initialize(repeating: Biquad(), count: Self.eqBands)
        eqCoeffs = coeffs

        // The render's cross-callback target cache: fresh (passthrough targets, consumed snap
        // generation 0) each start.
        let cache = UnsafeMutablePointer<EQTargetCache>.allocate(capacity: 1)
        cache.initialize(to: EQTargetCache())
        eqTargetCache = cache

        // These fresh `eqCoeffs` are passthrough. On a health-listener rebuild the persistent
        // target store (`eqTargets`) and EQ enabled flag survived the stop/start, so without a
        // snap request the render would audibly ramp in from passthrough over ~20 ms after every
        // rebuild. Republish with a bumped snap generation so the first callback jumps straight
        // to the live target.
        if shared.pointee.eqEnabled != 0 { eqTargets.requestSnap() }

        let bufFrames: UInt32 = CA.read(aggregateID, CA.address(kAudioDevicePropertyBufferFrameSize),
                                        default: UInt32(0)) ?? 0
        maxRenderFrames = max(Int(bufFrames), 16384)
        let scratchCount = Self.maxEQChannels * maxRenderFrames
        let scratch = UnsafeMutablePointer<Float>.allocate(capacity: scratchCount)
        scratch.initialize(repeating: 0, count: scratchCount)
        eqScratch = scratch

        // The recording ring is allocated here (unconditionally, before IO starts) so that
        // arming a recording is a pure flag flip — never an allocation on a live route. Size
        // it for ~8 s of headroom at the render rate; the writer thread drains it every ~100 ms.
        let ringFrames = max(Int((renderSampleRate > 0 ? renderSampleRate : 48_000) * 8), 48_000)
        recordingRing = RouteRecordingRing.allocate(minimumFrames: ringFrames)
        analysisRing = RouteRecordingRing.allocate(minimumFrames: max(48_000, Int(renderSampleRate * 2)))
    }

    /// Releases the render thread's heap buffers. Only call once the IOProc can no longer fire.
    private func freeRenderBuffers() {
        if let fs = filterState {
            fs.deinitialize(count: Self.maxEQChannels * Self.eqBands)
            fs.deallocate()
            filterState = nil
        }
        if let coeffs = eqCoeffs {
            coeffs.deinitialize(count: Self.eqBands)
            coeffs.deallocate()
            eqCoeffs = nil
        }
        if let scratch = eqScratch {
            scratch.deinitialize(count: Self.maxEQChannels * maxRenderFrames)
            scratch.deallocate()
            eqScratch = nil
        }
        if let cache = eqTargetCache {
            cache.deinitialize(count: 1)
            cache.deallocate()
            eqTargetCache = nil
        }
        if let ring = recordingRing {
            ring.deallocate()
            recordingRing = nil
        }
        if let ring = analysisRing { ring.deallocate(); analysisRing = nil }
    }

    /// Resolves both output UIDs to real physical device ids via the documented
    /// `kAudioHardwarePropertyTranslateUIDToDevice` selector (no device enumeration). The
    /// secondary is `kAudioObjectUnknown` for a single-output route. Meter mode has no output
    /// sub-device, so this is a no-op there. Control-thread only, after the aggregate exists.
    private func resolveOutputDeviceID() {
        guard case .route(let outputUID, let secondaryUID) = mode else { return }
        outputDeviceID = translateUIDToDevice(outputUID)
        secondaryDeviceID = secondaryUID.map(translateUIDToDevice) ?? kAudioObjectUnknown
    }

    /// Translates a device UID to its live `AudioObjectID`, or `kAudioObjectUnknown` if the
    /// device isn't present (e.g. a secondary output that vanished before the rebuild landed).
    private func translateUIDToDevice(_ uid: String) -> AudioObjectID {
        var addr = CA.address(kAudioHardwarePropertyTranslateUIDToDevice)
        var cfUID = uid as CFString
        var deviceID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafeMutablePointer(to: &cfUID) { ptr in
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr,
                                       UInt32(MemoryLayout<CFString>.size), ptr, &size, &deviceID)
        }
        return (status == noErr) ? deviceID : kAudioObjectUnknown
    }

    /// Computes the global output-channel offset at which the secondary device begins, and
    /// publishes it into `Shared` for the RT fan-out. The aggregate concatenates its
    /// sub-devices' output streams in sub-device-list order (main first, then secondary), so
    /// the secondary's channels start right after the main device's own output channels. `-1`
    /// (no fan-out) for a single-output route or when the main channel count can't be read.
    /// Control-thread only, before IO starts (writes `shared`).
    private func resolveChannelLayout() {
        guard secondaryDeviceID != kAudioObjectUnknown else {
            shared.pointee.secondaryChannelOffset = -1
            return
        }
        let mainOutChannels = outputChannelCount(outputDeviceID)
        shared.pointee.secondaryChannelOffset = mainOutChannels > 0 ? Int32(mainOutChannels) : -1
    }

    /// Total output channels a device exposes (summed across its output streams).
    private func outputChannelCount(_ device: AudioObjectID) -> Int {
        guard device != kAudioObjectUnknown else { return 0 }
        return streamChannelCounts(device, scope: kAudioObjectPropertyScopeOutput).reduce(0, +)
    }

    /// Determines which aggregate input buffer belongs to the tap, so `render` no longer has
    /// to guess by energy. A composite output device (powered speakers with a line-in, USB
    /// I/O boxes — e.g. the Klipsch R-15PM) contributes its OWN input streams to the
    /// aggregate alongside the tap's mixdown; if the routed app pauses while the line-in
    /// carries signal, the highest-energy pick would grab the line-in and re-render foreign
    /// audio. Buffers appear in input-stream order, so the tap's buffer index equals the
    /// number of input streams the sub-device contributes: CoreAudio appends the tap's stream
    /// AFTER the sub-device's own input streams (observed on the Klipsch: line-in at buffer 0,
    /// tap at buffer 1). Any topology we can't attribute cleanly resolves to -1, leaving the
    /// render thread's highest-energy fallback in charge.
    ///
    /// A multi-output route (issue #27) may have a SECOND composite output device that ALSO
    /// injects its own input streams, so both devices' input streams are subtracted here; the
    /// tap stream still trails all of them, so any non-`+1` residual defers to the energy pick.
    private func resolveTapBufferIndex() {
        let aggInputStreams = inputStreamCount(aggregateID)
        // Both output devices can contribute their own input streams (composite speakers /
        // I/O boxes); the tap's mixdown is appended after all of them.
        let subInputStreams = inputStreamCount(outputDeviceID) + inputStreamCount(secondaryDeviceID)
        let resolved: Int
        if subInputStreams == 0 {
            // No foreign input: the tap is the only input source, so it is buffer 0.
            resolved = aggInputStreams >= 1 ? 0 : -1
        } else if aggInputStreams - subInputStreams == 1 {
            // Composite device: the sub-device's input streams precede the single tap stream.
            resolved = subInputStreams
        } else {
            // Unexpected (multiple foreign input streams, or a stream read failed) — defer to
            // the highest-energy pick each callback.
            resolved = -1
        }
        tapBufferIndex = resolved
        shared.pointee.tapBufferIndex = Int32(resolved)
    }

    /// Number of input streams a device exposes (`[]`/0 for `kAudioObjectUnknown`).
    private func inputStreamCount(_ device: AudioObjectID) -> Int {
        guard device != kAudioObjectUnknown else { return 0 }
        return CA.readArray(device,
                            CA.address(kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput),
                            of: AudioStreamID.self).count
    }

    // MARK: - Health listeners (aggregate + output device)

    /// Registers property listeners (delivered on the main queue) that catch the failure
    /// modes `reconcileRoutes` can't: a Bluetooth output device renegotiating its sample
    /// rate mid-session leaves the route silent WITHOUT a device-list change, so nothing
    /// else notices. On a sample-rate change or device death we ask `AudioRouter` to rebuild
    /// the route (debounced); processor overload is logged only (diagnostic, not fatal).
    /// Called once after a successful start; removed in `teardown()`.
    private func registerHealthListeners() {
        addHealthListener(aggregateID, kAudioDevicePropertyNominalSampleRate) { engine in
            engine.handleHealthEvent(reason: "aggregate sample-rate changed")
        }
        // A live IO buffer-size increase beyond the scratch capacity would silently disable EQ
        // for the rest of the session (and leave the biquad delay memory stale). Rebuild on a
        // genuine change so the scratch is re-sized against the new frame count.
        addHealthListener(aggregateID, kAudioDevicePropertyBufferFrameSize) { engine in
            engine.handleHealthEvent(reason: "aggregate buffer-frame-size changed")
        }
        addHealthListener(aggregateID, kAudioDeviceProcessorOverload) { engine in
            engine.logger.notice("DIAG overload [\(engine.tapName, privacy: .public)] processor overload (no restart)")
        }
        if outputDeviceID != kAudioObjectUnknown {
            addHealthListener(outputDeviceID, kAudioDevicePropertyNominalSampleRate) { engine in
                engine.handleHealthEvent(reason: "output device sample-rate changed")
            }
            addHealthListener(outputDeviceID, kAudioDevicePropertyDeviceIsAlive) { engine in
                let alive: UInt32 = CA.read(engine.outputDeviceID,
                                            CA.address(kAudioDevicePropertyDeviceIsAlive),
                                            default: 1) ?? 1
                if alive == 0 { engine.handleHealthEvent(reason: "output device not alive") }
            }
            // A primary channel-count change (a device renegotiating its stream config without a
            // device-list event) would leave `secondaryChannelOffset` stale — the fan-out would
            // duplicate the primary's channels and silence the real secondary. Rebuild so the
            // offset is recomputed against the new topology.
            addHealthListener(outputDeviceID, kAudioDevicePropertyStreamConfiguration,
                              scope: kAudioObjectPropertyScopeOutput) { engine in
                engine.handleHealthEvent(reason: "output device stream-config changed")
            }
        }
        // Watch the secondary output too (multi-output routes): its sample-rate renegotiation
        // or death is just as silent to the device-list monitor as the primary's.
        if secondaryDeviceID != kAudioObjectUnknown {
            addHealthListener(secondaryDeviceID, kAudioDevicePropertyNominalSampleRate) { engine in
                engine.handleHealthEvent(reason: "secondary output sample-rate changed")
            }
            addHealthListener(secondaryDeviceID, kAudioDevicePropertyDeviceIsAlive) { engine in
                let alive: UInt32 = CA.read(engine.secondaryDeviceID,
                                            CA.address(kAudioDevicePropertyDeviceIsAlive),
                                            default: 1) ?? 1
                if alive == 0 { engine.handleHealthEvent(reason: "secondary output not alive") }
            }
            // Same stale-offset risk if the SECONDARY renegotiates its channel count.
            addHealthListener(secondaryDeviceID, kAudioDevicePropertyStreamConfiguration,
                              scope: kAudioObjectPropertyScopeOutput) { engine in
                engine.handleHealthEvent(reason: "secondary output stream-config changed")
            }
        }
    }

    /// Adds one main-queue listener block and records it for removal. The block holds the
    /// engine weakly (guard) so a listener that outlives teardown can't keep it alive.
    /// `scope` defaults to global; stream-configuration listeners pass the output scope.
    private func addHealthListener(_ object: AudioObjectID,
                                   _ selector: AudioObjectPropertySelector,
                                   scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                                   _ handler: @escaping (RouteEngine) -> Void) {
        guard object != kAudioObjectUnknown else { return }
        var addr = CA.address(selector, scope: scope)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            handler(self)
        }
        let status = AudioObjectAddPropertyListenerBlock(object, &addr, DispatchQueue.main, block)
        if status == noErr {
            healthListeners.append((object, addr, block))
        } else {
            logger.error("addHealthListener failed (\(status)) [\(self.tapName)]")
        }
    }

    /// Coalesces a burst of health callbacks (a format renegotiation fires several) into one
    /// `onNeedsRestart` ~1 s after the last event. Runs on the main queue (where the listeners
    /// are delivered). The engine that fires may already be superseded when the callback lands
    /// — `AudioRouter` guards on engine identity before rebuilding.
    private func handleHealthEvent(reason: String) {
        guard isRunning else { return }
        logger.notice("DIAG health [\(self.tapName, privacy: .public)] \(reason, privacy: .public) → restart scheduled")
        pendingRestart?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingRestart = nil
            self.onNeedsRestart?()
        }
        pendingRestart = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: item)
    }

    /// Removes every registered listener (same block instances) and cancels any pending
    /// debounced restart. Called at the top of `teardown()`, before the objects are destroyed.
    private func removeHealthListeners() {
        pendingRestart?.cancel()
        pendingRestart = nil
        for var listener in healthListeners {
            AudioObjectRemovePropertyListenerBlock(listener.object, &listener.address,
                                                   DispatchQueue.main, listener.block)
        }
        healthListeners.removeAll()
    }

    // MARK: - Diagnostics

    /// Logs how the aggregate lays out its input/output streams. A composite output
    /// device (powered speakers with a line-in, USB I/O boxes) injects its OWN input
    /// streams into the aggregate alongside the tap's mixdown — e.g. the Klipsch
    /// R-15PM yields `inputBuffers=[2, 2]` (line-in + tap) vs `[2]` (tap only) for an
    /// output-only device like the built-in speakers. `render()` finds the tap by
    /// picking the highest-energy input buffer; this line records the layout so any
    /// future "route is silent" report can be diagnosed straight from the log.
    private func logAggregateTopology() {
        let inBufs = streamChannelCounts(aggregateID, scope: kAudioObjectPropertyScopeInput)
        let outBufs = streamChannelCounts(aggregateID, scope: kAudioObjectPropertyScopeOutput)
        let aggRate: Double = CA.read(aggregateID, CA.address(kAudioDevicePropertyNominalSampleRate),
                                      default: Double(0)) ?? 0
        logger.notice("""
        DIAG topology [\(self.tapName, privacy: .public)] \
        tap=\(self.channelCount)ch@\(self.sampleRate, format: .fixed(precision: 0))Hz \
        aggRate=\(aggRate, format: .fixed(precision: 0))Hz \
        inputBuffers=\(inBufs, privacy: .public) outputBuffers=\(outBufs, privacy: .public) \
        tapBuffer=\(self.tapBufferIndex, privacy: .public) \
        secondaryChannelOffset=\(Int(self.shared.pointee.secondaryChannelOffset), privacy: .public)
        """)
    }

    /// Per-buffer channel counts of a device's stream configuration in `scope`
    /// (e.g. `[2]` = one stereo stream; `[2, 2]` = two stereo input streams).
    private func streamChannelCounts(_ device: AudioObjectID, scope: AudioObjectPropertyScope) -> [Int] {
        var addr = CA.address(kAudioDevicePropertyStreamConfiguration, scope: scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size),
                                                   alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        var sz = size
        guard AudioObjectGetPropertyData(device, &addr, 0, nil, &sz, raw) == noErr else { return [] }
        let abl = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return abl.map { Int($0.mNumberChannels) }
    }

    // MARK: - Real-time render (no allocation, no locks, no ARC)

    /// Runs one biquad (direct-form-II transposed): `y = b0·x + z1`, then advances the two
    /// delay elements. RT-safe: scalar float math, no allocation / locks / ARC.
    @inline(__always)
    private static func biquad(_ x: Float, _ c: Biquad, _ s: inout BiquadState) -> Float {
        let y = c.b0 * x + s.z1
        s.z1 = c.b1 * x - c.a1 * y + s.z2
        s.z2 = c.b2 * x - c.a2 * y
        return y
    }

    /// Linearly interpolates each coefficient of `cur` toward `target` by fraction `a`
    /// (0 = no move, 1 = jump to target). Used to smooth a live EQ coefficient change across
    /// blocks (issue #37): interpolating between two stable RBJ sections keeps the intermediate
    /// well inside the unit circle for the gentle shelf/peak moves this EQ makes, so it stays
    /// stable. RT-safe: five scalar float lerps, no allocation / locks / ARC.
    @inline(__always)
    private static func lerpBiquad(_ cur: Biquad, toward target: Biquad, _ a: Float) -> Biquad {
        Biquad(b0: cur.b0 + (target.b0 - cur.b0) * a,
               b1: cur.b1 + (target.b1 - cur.b1) * a,
               b2: cur.b2 + (target.b2 - cur.b2) * a,
               a1: cur.a1 + (target.a1 - cur.a1) * a,
               a2: cur.a2 + (target.a2 - cur.a2) * a)
    }

    private static func render(inInputData: UnsafePointer<AudioBufferList>,
                               outOutputData: UnsafeMutablePointer<AudioBufferList>,
                               routing: Bool,
                               state: UnsafeMutablePointer<Shared>,
                               eqState: UnsafeMutablePointer<BiquadState>,
                               eqCoeffs: UnsafeMutablePointer<Biquad>,
                               eqTargetStore: EQTargetStore,
                               eqTargetCache: UnsafeMutablePointer<EQTargetCache>,
                               eqScratch: UnsafeMutablePointer<Float>,
                               maxRenderFrames: Int,
                               sampleRate: Double,
                               recordingRing: RouteRecordingRing?,
                               analysisRing: RouteRecordingRing?) {
        let inBufs = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
        let gain = state.pointee.gain

        // The tap delivers its mixdown as a single interleaved buffer. In a plain
        // output-device aggregate that is the ONLY input stream. But when the output
        // device is a COMPOSITE device (e.g. powered speakers with a line-in, like
        // the Klipsch R-15PM), that device's own input streams are also present in
        // this list — so we cannot assume the tap is `inBufs.first`. The control
        // thread resolves the tap's buffer index at setup (`resolveTapBufferIndex`)
        // and publishes it via `tapBufferIndex`; prefer it, bounds-checking against
        // the live buffer count each callback (device topology could differ from the
        // setup snapshot). Only when it's unset (-1) or out of range do we fall back
        // to picking the highest-energy input buffer (a disconnected line-in is
        // silent, the tap carries signal). RT-safe: vDSP + pointer math, no
        // allocation/locks/ARC.
        var bestBuffer: AudioBuffer?
        var bestMeanSquare: Float = -1
        let tapIndex = Int(state.pointee.tapBufferIndex)
        if tapIndex >= 0, tapIndex < inBufs.count,
           let data = inBufs[tapIndex].mData, inBufs[tapIndex].mNumberChannels > 0 {
            let b = inBufs[tapIndex]
            let ch = Int(b.mNumberChannels)
            let frames = Int(b.mDataByteSize) / (MemoryLayout<Float>.size * ch)
            var ms: Float = 0
            if frames > 0 {
                vDSP_measqv(data.assumingMemoryBound(to: Float.self), 1, &ms,
                            vDSP_Length(min(ch * frames, 1024)))
            }
            bestMeanSquare = ms
            bestBuffer = b
        } else {
            for b in inBufs {
                guard let data = b.mData, b.mNumberChannels > 0 else { continue }
                let ch = Int(b.mNumberChannels)
                let frames = Int(b.mDataByteSize) / (MemoryLayout<Float>.size * ch)
                var ms: Float = 0
                if frames > 0 {
                    vDSP_measqv(data.assumingMemoryBound(to: Float.self), 1, &ms,
                                vDSP_Length(min(ch * frames, 1024)))
                }
                if ms > bestMeanSquare { bestMeanSquare = ms; bestBuffer = b }
            }
        }

        guard let inBuffer = bestBuffer, let inRaw = inBuffer.mData, inBuffer.mNumberChannels > 0 else {
            if routing {
                for ob in UnsafeMutableAudioBufferListPointer(outOutputData) where ob.mData != nil {
                    memset(ob.mData, 0, Int(ob.mDataByteSize))
                }
            }
            state.pointee.level = 0
            return
        }
        let inChannels = Int(inBuffer.mNumberChannels)
        let inFrames = Int(inBuffer.mDataByteSize) / (MemoryLayout<Float>.size * inChannels)
        let src = inRaw.assumingMemoryBound(to: Float.self)

        // Level: RMS of the chosen source (cheap, capped), scaled by gain for a post-gain feel.
        state.pointee.level = bestMeanSquare > 0 ? bestMeanSquare.squareRoot() * gain : 0

        // Raw source, before EQ/gain/mute, also works for unmuted meter-only taps.
        // POD ring + atomics only: no classifier, allocation, locks, or ARC on IO.
        if let ring = analysisRing, ring.isArmed {
            ring.write(src: src, inChannels: inChannels, frameCount: inFrames,
                       eqScratch: nil, planarStride: 0)
        }

        guard routing else { return }

        // Per-render snapshot of the control-published balance + EQ gate. Read once so a
        // mid-callback update can't split across channels. The EQ target coefficients are
        // snapshotted separately below, through the tear-free `eqTargetStore` read.
        let panL = state.pointee.panL
        let panR = state.pointee.panR
        let eqOn = state.pointee.eqEnabled != 0

        // EQ is stateful (each biquad carries delay memory), so a source channel written to
        // TWO output devices (a multi-output route, issue #27) must be filtered ONCE, not once
        // per device — filtering it per output write would advance that channel's delay memory
        // twice in a single callback and corrupt the filter. So when EQ is engaged, pre-filter
        // each source channel into the scratch buffer here, before the fan-out; the output walk
        // then reads the filtered value and applies only the stateless gain/pan. Gated on the
        // scratch fitting this callback's frame count (the IO buffer size is fixed per session,
        // so this holds in practice); if it somehow doesn't, EQ is skipped for the callback
        // rather than overrun the buffer. RT-safe: pointer + scalar math, no allocation/locks/ARC.
        let eqPrefiltered = eqOn && inFrames <= maxRenderFrames
        if eqPrefiltered {
            let scratch = eqScratch
            let cur = eqCoeffs
            // Refresh the render's target snapshot via the seqlock-style validated read
            // (issue #60): a copy the generation check invalidates is DISCARDED, so the cache
            // only ever holds an internally consistent (low, mid, high, snapGeneration) set —
            // no "rectangle corner" mix of two publishes can reach the interpolator. On the
            // (practically unreachable) bounded-retry failure the previous snapshot is simply
            // reused for this callback. RT-safe: atomic loads + POD copies, no locks/allocation/ARC.
            var fresh = EQTargets()
            if eqTargetStore.read(into: &fresh) { eqTargetCache.pointee.targets = fresh }
            let tgt = eqTargetCache.pointee.targets
            // Smooth the published TARGET coefficients toward the render-owned CURRENT set ONCE
            // per callback (coefficients are channel-independent — only the per-channel delay
            // memory differs) so a live EQ drag ramps instead of stepping: a hard coefficient
            // swap under persistent DF2T delay memory zippers on bass-heavy material (issue #37).
            // A snap-generation mismatch (EQ enable-transition, engine rebuild) snaps current =
            // target with no ramp; comparing generations — instead of the old clear-a-flag
            // handshake — means a fresh control-side request can never be lost to a racing
            // render-side clear (the render writes only its own consumed counter). RT-safe:
            // scalar float math + one `expf`, no allocation/locks/ARC.
            if tgt.snapGeneration != eqTargetCache.pointee.consumedSnapGeneration {
                cur[0] = tgt.low; cur[1] = tgt.mid; cur[2] = tgt.high
                eqTargetCache.pointee.consumedSnapGeneration = tgt.snapGeneration
            } else {
                // One-pole per-block step toward target; `a` derived from the block duration for
                // a ~20 ms wall-clock ramp regardless of buffer size. A non-positive sample rate
                // makes `a == 1` (an effective snap), which is safe.
                let a = sampleRate > 0
                    ? 1 - expf(-Float(inFrames) / (0.020 * Float(sampleRate)))
                    : 1
                cur[0] = lerpBiquad(cur[0], toward: tgt.low, a)
                cur[1] = lerpBiquad(cur[1], toward: tgt.mid, a)
                cur[2] = lerpBiquad(cur[2], toward: tgt.high, a)
            }
            let eqChannels = min(inChannels, maxEQChannels)
            var c = 0
            while c < eqChannels {
                let eqBase = c * eqBands
                let dstBase = c * maxRenderFrames
                var f = 0
                while f < inFrames {
                    var x = src[f * inChannels + c]
                    x = biquad(x, cur[0], &eqState[eqBase])
                    x = biquad(x, cur[1], &eqState[eqBase + 1])
                    x = biquad(x, cur[2], &eqState[eqBase + 2])
                    scratch[dstBase + f] = x
                    f += 1
                }
                // NaN/inf containment, kept as DEFENSE IN DEPTH: the generational publish
                // above (issue #60) closed the torn-target window that originally motivated
                // this scrub, but non-finite input samples (a misbehaving upstream tap) or any
                // future coefficient-path bug would still park inf/NaN in this channel's DF2T
                // delay memory (`z1`/`z2`), where it NEVER decays — the channel would output
                // NaN until an EQ off/on. So after filtering the channel, scrub any non-finite
                // delay pair back to zero. Cheap (per-band finite compares), no
                // allocation/locks/ARC.
                var band = 0
                while band < eqBands {
                    let st = eqState[eqBase + band]
                    if !st.z1.isFinite || !st.z2.isFinite { eqState[eqBase + band] = BiquadState() }
                    band += 1
                }
                c += 1
            }
        }

        // Route recording: when armed, copy the app's processed source — front
        // L/R, post-EQ, but BEFORE gain / pan / mute / duck — into the lock-free ring for the
        // writer thread to drain to disk. Capturing pre-gain means a muted or ducked route
        // still records what the app is actually playing (documented in the UI help). When the
        // EQ pre-filter ran this callback the post-EQ samples are in `eqScratch` (planar,
        // stride `maxRenderFrames`); otherwise the raw interleaved `src` is the source.
        // RT-safe: the ring write is relaxed/acquire loads, a release store, and pointer math.
        if let ring = recordingRing, ring.isArmed {
            ring.write(src: src, inChannels: inChannels, frameCount: inFrames,
                       eqScratch: eqPrefiltered ? eqScratch : nil, planarStride: maxRenderFrames)
        }

        // Fan the source's front channels onto the output. Handles BOTH interleaved output
        // (one buffer, N channels) and non-interleaved output (N mono buffers) by walking a
        // running global channel index across the buffer list. For a single-output route the
        // global channel IS the source channel. For a multi-output route the SECOND device's
        // channels begin at `secOff` (the primary device's output channel count, resolved
        // control-side) — those channels remap back to the source's front channels, so the same
        // audio plays on both devices. `secOff` is bounds-checked against the live output-channel
        // total each callback; if the topology shrank so it no longer fits, we fall back to a
        // primary-only write (secOff = 0). The (remapped) source channel selects the EQ scratch
        // slot and the balance multiplier (front L = 0 → panL, R = 1 → panR, others unity); gain
        // and pan are stateless, so applying them once per output write is safe.
        let outBufs = UnsafeMutableAudioBufferListPointer(outOutputData)
        var totalOutChannels = 0
        for ob in outBufs { totalOutChannels += Int(ob.mNumberChannels) }
        let rawSecOff = Int(state.pointee.secondaryChannelOffset)
        let secOff = (rawSecOff > 0 && rawSecOff < totalOutChannels) ? rawSecOff : 0

        var outChannelBase = 0
        for ob in outBufs {
            guard let outRaw = ob.mData, ob.mNumberChannels > 0 else { continue }
            let obChannels = Int(ob.mNumberChannels)
            let obFrames = Int(ob.mDataByteSize) / (MemoryLayout<Float>.size * obChannels)
            let dst = outRaw.assumingMemoryBound(to: Float.self)
            let frames = min(inFrames, obFrames)

            for localCh in 0..<obChannels {
                let globalCh = outChannelBase + localCh
                let sourceCh = (secOff > 0 && globalCh >= secOff) ? globalCh - secOff : globalCh
                if sourceCh < inChannels {
                    let pan: Float = sourceCh == 0 ? panL : (sourceCh == 1 ? panR : 1)
                    let useScratch = eqPrefiltered && sourceCh < maxEQChannels
                    let scratchBase = sourceCh * maxRenderFrames
                    var f = 0
                    while f < frames {
                        let x = useScratch ? eqScratch[scratchBase + f]
                                           : src[f * inChannels + sourceCh]
                        dst[f * obChannels + localCh] = x * gain * pan
                        f += 1
                    }
                    var z = frames // silence any frames the source didn't cover
                    while z < obFrames { dst[z * obChannels + localCh] = 0; z += 1 }
                } else {
                    var z = 0 // output channel with no matching source channel
                    while z < obFrames { dst[z * obChannels + localCh] = 0; z += 1 }
                }
            }
            outChannelBase += obChannels
        }
    }
}
