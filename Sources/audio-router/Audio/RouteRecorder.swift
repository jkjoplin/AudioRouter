import Foundation
import AudioToolbox
import os.log

/// Drains a route's `RouteRecordingRing` off the real-time thread and writes it to a
/// `.caf` file. The RT render thread fills the ring; this owns the *consumer*
/// side: a serial dispatch queue with a ~100 ms repeating timer copies whatever frames are
/// available into a scratch chunk and appends them via `ExtAudioFileWrite`.
///
/// The file is 32-bit float LPCM stereo at the engine's render sample rate — the exact
/// format the ring carries, so there is no sample-rate conversion or client-format juggling.
/// CAF has no practical size cap and takes float PCM natively (AAC/`.m4a` could be layered on
/// later via a client format, but LPCM keeps the writer trivial and lossless).
///
/// Not an actor and thread-confined to `queue`: `start`/`stop` and the timer body all run
/// there, so the `ExtAudioFileRef` is only ever touched from one thread.
final class RouteRecorder {
    private let log = Logger(subsystem: "audio-router", category: "RouteRecorder")

    private let ring: RouteRecordingRing
    let fileURL: URL
    /// Wall-clock start, for the UI's elapsed readout.
    let startedAt = Date()

    private let queue = DispatchQueue(label: "audio-router.recorder", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var file: ExtAudioFileRef?
    /// Guards `stop()` so a stray second call can't double-free `chunk` or re-drain a
    /// closed file (only `finalizeRecording` calls it today, but that's a caller contract
    /// this flag makes local).
    private var stopped = false

    /// How long the writer waits, on its own queue, after disarming the ring before the final
    /// drain — long enough for an in-flight RT producer callback that already observed
    /// `armed == 1` to finish publishing its frames. One IO cycle is ~10 ms; 100 ms is ample.
    private static let quiesce: TimeInterval = 0.1

    /// Invoked once on the **main** queue if a disk write fails and the recording self-aborts,
    /// so the owner can drop this recorder and surface the error. Set by the owner right after
    /// init. `@Sendable` so the drain (on the writer queue) can hand it to `main.async` without
    /// sending the recorder itself; the owner's closure captures its non-Sendable `self` weakly
    /// (the accepted capture-warning contract, like `RouteEngine.onNeedsRestart`).
    var onWriteFailure: (@Sendable () -> Void)?

    /// Interleaved-stereo scratch the drain copies ring frames into before writing. Sized for
    /// a generous slice per tick (0.5 s at 48 kHz ⇒ 24k frames), reused every drain.
    private let chunkCapacityFrames = 24_000
    private let chunk: UnsafeMutablePointer<Float>

    /// Creates the output file and begins draining. Throws if the file can't be created
    /// (bad path / permissions) so the caller can surface the failure and not arm a recording
    /// that writes nowhere.
    init(ring: RouteRecordingRing, sampleRate: Double, fileURL: URL) throws {
        self.ring = ring
        self.fileURL = fileURL
        self.chunk = UnsafeMutablePointer<Float>.allocate(capacity: chunkCapacityFrames * 2)

        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8,
            mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)

        var newFile: ExtAudioFileRef?
        let createStatus = ExtAudioFileCreateWithURL(
            fileURL as CFURL, kAudioFileCAFType, &asbd, nil,
            AudioFileFlags.eraseFile.rawValue, &newFile)
        guard createStatus == noErr, let newFile else {
            chunk.deallocate()
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(createStatus),
                          userInfo: [NSLocalizedDescriptionKey: "Couldn't create recording file (\(createStatus))"])
        }
        // The data we hand ExtAudioFileWrite is already the file's format, so the client
        // format is the same ASBD — no conversion.
        _ = ExtAudioFileSetProperty(newFile, kExtAudioFileProperty_ClientDataFormat,
                                    UInt32(MemoryLayout<AudioStreamBasicDescription>.size), &asbd)
        file = newFile

        // Empty the ring, then arm the producer. The reset runs on this recorder's writer
        // queue while the ring is still disarmed, so it can't race this recorder's drain (same
        // queue) or a producer write (gated on `armed`). The RT producer is already quiesced on
        // an immediate restart: the only teardown path, `finalizeRecording`, calls the previous
        // recorder's `stop()` synchronously — which disarms and then blocks through the quiesce
        // window — so no callback from a prior recording can still be writing when we reset here.
        queue.sync { ring.reset() }
        ring.arm()

        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(100))
        t.setEventHandler { [weak self] in self?.drain() }
        timer = t
        t.resume()
    }

    /// Stops draining, flushes whatever is still buffered, and closes the file. Idempotent.
    /// Blocks until the final drain + dispose complete (synchronous on `queue`) so the file
    /// is fully written by the time this returns and the caller can reveal it in Finder.
    func stop() {
        guard !stopped else { return }
        stopped = true
        // Disarm the producer FIRST, then quiesce on the writer queue before the final drain:
        // a callback that already observed `armed == 1` may still be mid-write, so we wait one
        // IO cycle so its frames land in the ring and get flushed here rather than being lost
        // (or, worse, overwriting a reset on an immediate restart).
        ring.disarm()
        timer?.cancel()
        timer = nil
        queue.sync {
            Thread.sleep(forTimeInterval: Self.quiesce)
            self.drain()                 // final flush of anything the producer left behind
            if let file = self.file {
                ExtAudioFileDispose(file)
                self.file = nil
            }
        }
        chunk.deallocate()
    }

    /// Frames dropped on overflow so far (the writer fell behind the RT producer).
    var droppedFrames: Int { ring.droppedFrames() }

    // MARK: - Drain (queue only)

    /// Copies every available ring frame into the file, a chunk at a time. Runs on `queue`.
    private func drain() {
        guard let file else { return }
        while true {
            let n = ring.read(into: chunk, maxFrames: chunkCapacityFrames)
            guard n > 0 else { break }
            var abl = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 2,
                                      mDataByteSize: UInt32(n * 2 * MemoryLayout<Float>.size),
                                      mData: chunk))
            let status = ExtAudioFileWrite(file, UInt32(n), &abl)
            if status != noErr {
                log.error("ExtAudioFileWrite failed (\(status)) — stopping this recording's writes")
                // Disarm the producer so the RT thread stops filling a ring nobody drains, close
                // the file, and tell the owner (on main) to drop this recorder and surface the
                // error — otherwise the route stays armed and the UI stuck red. Fires once: with
                // the file now nil, subsequent drains early-return before reaching this branch.
                ring.disarm()
                ExtAudioFileDispose(file)
                self.file = nil
                // Hop to main and fire the owner's handler. Snapshot the `@Sendable` closure
                // into a local so `main.async` captures only that Sendable value, not `self`.
                if let onWriteFailure {
                    DispatchQueue.main.async { onWriteFailure() }
                }
                break
            }
        }
    }
}
