import Atomics

/// A lock-free single-producer / single-consumer ring of interleaved **stereo** `Float`
/// frames, used to hand a route's clean post-tap audio off the real-time IO render thread
/// ("record this Spotify session").
///
///   - Producer = the RT render thread (`RouteEngine.render`). It only ever *writes* samples
///     and advances `tail`. It must never block, allocate, lock, or touch ARC — so writing a
///     chunk here is pure pointer math plus two relaxed loads and one release store.
///   - Consumer = the recorder's non-RT writer thread (`RouteRecorder`). It only ever *reads*
///     samples and advances `head`, then writes them to disk with `ExtAudioFile`.
///
/// `head`/`tail` are monotonically-increasing frame counters (never wrapped); the physical
/// slot is `counter & mask`. Because exactly one thread writes each counter, the classic
/// SPSC discipline holds: the producer publishes samples-then-tail with **release** ordering,
/// the consumer reads tail-then-samples with **acquire** ordering, so the consumer can never
/// observe an advanced `tail` before the sample writes that preceded it. Swift's own
/// `Synchronization.Atomic` would do, but it is macOS 15+; our target is 14.2, hence
/// `swift-atomics`.
///
/// `@unchecked Sendable`: the type is a flat bag of `Unsafe*` pointers into one fixed heap
/// allocation, with no Swift-managed references. Sharing it across the producer and consumer
/// threads is safe *by the SPSC contract above*, which the compiler can't prove — the same
/// reason `RouteEngine` captures raw `UnsafeMutablePointer`s into its render block rather than
/// `self`. It is a value type (copying it copies the pointers, not the buffer), so the render
/// block captures it by value with zero ARC.
struct RouteRecordingRing: @unchecked Sendable {
    /// Interleaved stereo sample storage: `capacityFrames * channels` floats.
    let samples: UnsafeMutablePointer<Float>
    /// Capacity in frames — always a power of two so `& mask` replaces a modulo.
    let capacityFrames: Int
    /// `capacityFrames - 1`.
    let mask: Int
    /// Fixed at 2 (stereo) — the recording captures a front L/R pair.
    let channels = 2

    /// Next frame the consumer will read. Written only by the consumer.
    let head: UnsafeAtomic<Int>
    /// Next frame the producer will write. Written only by the producer.
    let tail: UnsafeAtomic<Int>
    /// Total frames the producer dropped because the ring was full. Bumped only by the
    /// producer; read by the UI. Relaxed is fine — it's a diagnostic counter, not a fence.
    let dropped: UnsafeAtomic<Int>
    /// 1 while a recording is armed. The RT producer reads it **relaxed** each callback and
    /// only writes into the ring when it's 1; the writer thread flips it (`arm`/`disarm`).
    /// It lives here — not in `RouteEngine.Shared` — so the flip is a real atomic the render
    /// thread observes coherently: an `arm` after a `disarm`+quiesce can't be reordered ahead
    /// of a late producer callback that already saw 0, and vice-versa. Relaxed ordering is
    /// sufficient because it gates nothing but its own value (the samples/tail hand-off has its
    /// own release/acquire fence); a one-callback-late arm/disarm is inaudible.
    let armed: UnsafeAtomic<Int>

    /// Allocates a ring holding at least `minimumFrames` frames, rounded up to a power of two.
    /// Off-RT only (called from `RouteEngine.start`). Pair with `deallocate()`.
    static func allocate(minimumFrames: Int) -> RouteRecordingRing {
        var cap = 1
        while cap < minimumFrames { cap <<= 1 }
        let samples = UnsafeMutablePointer<Float>.allocate(capacity: cap * 2)
        samples.initialize(repeating: 0, count: cap * 2)
        return RouteRecordingRing(samples: samples, capacityFrames: cap, mask: cap - 1,
                                  head: .create(0), tail: .create(0), dropped: .create(0),
                                  armed: .create(0))
    }

    /// Releases the backing storage + atomics. Off-RT only, and — like `RouteEngine`'s other
    /// render buffers — only once the IOProc (the producer) can no longer fire.
    func deallocate() {
        samples.deallocate()
        head.destroy()
        tail.destroy()
        dropped.destroy()
        armed.destroy()
    }

    // MARK: - Arm / disarm (writer thread)

    /// Whether the producer should be writing. Read by the RT producer (relaxed) each callback.
    var isArmed: Bool { armed.load(ordering: .relaxed) != 0 }

    /// Arms the producer. Writer thread only, and only after `reset()` on a quiesced ring.
    func arm() { armed.store(1, ordering: .relaxed) }

    /// Disarms the producer. Writer thread only. After this store is visible, a producer
    /// callback that hasn't yet started will skip the ring; one already mid-write finishes
    /// (the writer waits ≥ one IO cycle before its final drain to cover that in-flight case).
    func disarm() { armed.store(0, ordering: .relaxed) }

    /// Resets the ring to empty. Off-RT, and only while `armed` is 0 (so no producer write
    /// races the reset). Called at record-start on the writer queue.
    func reset() {
        head.store(0, ordering: .relaxed)
        tail.store(0, ordering: .relaxed)
        dropped.store(0, ordering: .relaxed)
    }

    // MARK: - Producer (RT render thread)

    /// Writes `frameCount` frames of the route's processed source (front L/R) into the ring.
    /// The left channel is source channel 0; the right is source channel 1, or channel 0 again
    /// for mono content. Samples come from `eqScratch` (post-EQ, per-channel planar at
    /// `channel * planarStride + frame`) when the EQ pre-filter ran this callback, else from
    /// the interleaved `src` directly. Either way this is the app's audio *before* gain / pan /
    /// mute / duck, so a muted or ducked route still records what the app is playing.
    ///
    /// On overflow (the consumer fell behind) the whole callback's frames are dropped and the
    /// dropped counter is bumped — never a block or a partial write. RT-safe: relaxed/acquire
    /// loads, a release store, and pointer math only.
    @inline(__always)
    func write(src: UnsafePointer<Float>, inChannels: Int, frameCount: Int,
               eqScratch: UnsafeMutablePointer<Float>?, planarStride: Int) {
        let t = tail.load(ordering: .relaxed)          // producer owns tail
        let h = head.load(ordering: .acquiring)        // observe the consumer's progress
        guard capacityFrames - (t - h) >= frameCount else {
            dropped.wrappingIncrement(by: frameCount, ordering: .relaxed)
            return
        }
        let rightChannel = inChannels > 1 ? 1 : 0
        var f = 0
        while f < frameCount {
            let l: Float
            let r: Float
            if let eq = eqScratch {
                l = eq[f]                               // channel 0 lives at planar base 0
                r = eq[rightChannel * planarStride + f]
            } else {
                l = src[f * inChannels]
                r = src[f * inChannels + rightChannel]
            }
            let slot = ((t + f) & mask) * 2
            samples[slot] = l
            samples[slot + 1] = r
            f += 1
        }
        tail.store(t + frameCount, ordering: .releasing)   // publish samples-then-tail
    }

    // MARK: - Consumer (non-RT writer thread)

    /// Frames currently available to drain (acquire-loads the producer's `tail`).
    func availableFrames() -> Int {
        tail.load(ordering: .acquiring) - head.load(ordering: .relaxed)
    }

    /// Consumer-only discard when starting a new analysis session. Never resets the
    /// producer's counter, so an in-flight write remains safe and can publish normally.
    func discardAvailable() {
        head.store(tail.load(ordering: .acquiring), ordering: .releasing)
    }

    /// Copies up to `maxFrames` available frames into `dst` (interleaved stereo, so it must
    /// hold `maxFrames * 2` floats), advances `head`, and returns the frame count copied.
    /// Consumer thread only.
    func read(into dst: UnsafeMutablePointer<Float>, maxFrames: Int) -> Int {
        let h = head.load(ordering: .relaxed)          // consumer owns head
        let t = tail.load(ordering: .acquiring)        // observe the producer's samples
        let count = min(t - h, maxFrames)
        guard count > 0 else { return 0 }
        var i = 0
        while i < count {
            let slot = ((h + i) & mask) * 2
            dst[i * 2] = samples[slot]
            dst[i * 2 + 1] = samples[slot + 1]
            i += 1
        }
        head.store(h + count, ordering: .releasing)    // free the slots
        return count
    }

    /// Total frames dropped on overflow so far (diagnostic).
    func droppedFrames() -> Int { dropped.load(ordering: .relaxed) }
}
