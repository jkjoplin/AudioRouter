import Foundation
import os.log

/// The app-side server for the local control channel. Binds the UNIX domain socket at
/// `ControlProtocol.socketPath`, then answers one newline-delimited JSON request per
/// accepted connection by executing it against the live `AppStore`/`AudioRouter`.
///
/// Started only in UI mode (`AppStore.bootstrap`); the CLI process must NEVER bind it —
/// two servers would fight over the socket and each other's taps. Not `@MainActor`: it
/// owns `listenFD` and runs its accept/read loops on private dispatch queues, so it is
/// `@unchecked Sendable` (the same queue-confinement idiom as `DiscordIPCSocket`, where
/// the compiler can't prove confinement). Only socket I/O runs off-main; every request
/// hops to the MainActor to touch app state.
///
/// Note: POSIX `bind`/`accept`/`connect` collide with same-named Swift symbols, so they
/// are `Darwin.`-prefixed here.
final class ControlServer: @unchecked Sendable {
    private let log = Logger(subsystem: "audio-router", category: "Control")
    private let acceptQueue = DispatchQueue(label: "audio-router.control.accept")
    private let ioQueue = DispatchQueue(label: "audio-router.control.io", attributes: .concurrent)
    private let store: AppStore                 // @MainActor ⇒ Sendable; only touched on the main actor
    /// Guards `listenFD`/`running`: the accept loop reads them on `acceptQueue` while
    /// `stop()` mutates them from the main actor at termination — without the lock those
    /// cross-thread accesses are a data race, however shutdown-scoped.
    private let stateLock = NSLock()
    private var listenFD: Int32 = -1
    private var running = false                 // advisory; the real accept-loop exit is the closed fd

    init(store: AppStore) { self.store = store }

    // MARK: - Lifecycle

    func start() {
        acceptQueue.async { [weak self] in self?.bindAndListen() }
    }

    /// Stop listening and remove the socket file. Closing `listenFD` from here unblocks the
    /// blocking `accept()` on the accept queue (it returns an error and the loop exits).
    func stop() {
        stateLock.lock()
        running = false
        let fd = listenFD
        listenFD = -1
        stateLock.unlock()
        if fd >= 0 { Darwin.close(fd) }
        unlink(ControlProtocol.socketPath)
    }

    private var isRunning: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return running
    }

    private func bindAndListen() {
        let path = ControlProtocol.socketPath
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { log.error("control: socket() failed errno=\(errno)"); return }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let cap = MemoryLayout.size(ofValue: addr.sun_path)   // 104 on Darwin
        let bytes = Array(path.utf8)
        guard bytes.count < cap else { log.error("control: socket path too long"); Darwin.close(fd); return }
        writePath(bytes, into: &addr, cap: cap)

        unlink(path)   // clear a stale socket left by a previous run before binding
        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, len) }
        }
        guard bound == 0 else { log.error("control: bind failed errno=\(errno)"); Darwin.close(fd); return }
        chmod(path, 0o600)   // owner-only, like the rest of the app-support dir

        guard listen(fd, 8) == 0 else {
            log.error("control: listen failed errno=\(errno)"); Darwin.close(fd); unlink(path); return
        }
        stateLock.lock()
        listenFD = fd
        running = true
        stateLock.unlock()
        log.info("control: listening at \(path, privacy: .public)")
        acceptLoop(fd)
    }

    private func acceptLoop(_ listenFD: Int32) {
        while isRunning {
            let client = accept(listenFD, nil, nil)
            if client < 0 {
                if errno == EINTR { continue }
                if isRunning { log.error("control: accept failed errno=\(errno)") }
                break   // fd closed by stop(), or a hard error
            }
            configureClientSocket(client)
            // Each connection is independent (one request per connection); handle it on the
            // concurrent io queue so a slow client can't block the accept loop.
            ioQueue.async { [weak self] in self?.handleConnection(client) }
        }
    }

    /// Harden an accepted connection: no SIGPIPE on a write to a peer that already gave up
    /// (the CLI times out after 5 s — a slow MainActor command, e.g. pause-all blocked in an
    /// Automation prompt, would otherwise kill the whole app on the eventual reply write),
    /// and read/write deadlines so a silent or byte-dripping client can't pin a worker and
    /// its fd forever.
    private func configureClientSocket(_ fd: Int32) {
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    // MARK: - Per-connection handling (off-main read/write, on-main execute)

    private func handleConnection(_ fd: Int32) {
        guard let requestLine = readRequestLine(fd) else { Darwin.close(fd); return }
        let obj = try? JSONSerialization.jsonObject(with: requestLine)
        let dict = obj as? [String: Any]
        let args = dict?["args"] as? [String: Any] ?? [:]
        guard let cmd = dict?["cmd"] as? String else {
            writeAndClose(fd, ControlProtocol.encodeResponse(ok: false, error: "malformed request"))
            return
        }
        // Execute against live state on the main actor, then hop back to the io queue to
        // write the reply — no socket I/O ever runs on the main thread.
        Task { @MainActor [weak self] in
            guard let self else { Darwin.close(fd); return }
            let response = ControlCommands.execute(cmd: cmd, args: args, store: self.store)
            self.ioQueue.async { self.writeAndClose(fd, response) }
        }
    }

    // MARK: - Blocking socket I/O (io queue only)

    /// Read one newline-delimited line, byte at a time (requests are tiny), bounded so a
    /// misbehaving client can't force an unbounded read. Accepts a trailing EOF without a
    /// newline. nil on error or empty input.
    private func readRequestLine(_ fd: Int32, max: Int = 64 * 1024) -> Data? {
        var buf = Data()
        var byte: UInt8 = 0
        while buf.count < max {
            let n = read(fd, &byte, 1)
            if n == 1 {
                if byte == 0x0A { return buf }
                buf.append(byte)
            } else if n == 0 {
                return buf.isEmpty ? nil : buf   // EOF
            } else if errno == EINTR {
                continue
            } else {
                return nil
            }
        }
        return buf
    }

    private func writeAndClose(_ fd: Int32, _ data: Data) {
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            var off = 0
            while off < data.count {
                let n = write(fd, base + off, data.count - off)
                if n > 0 { off += n; continue }
                if n < 0 && errno == EINTR { continue }
                break   // peer closed / error — nothing more we can do
            }
        }
        Darwin.close(fd)
    }

    /// Copy a path's bytes into `sockaddr_un.sun_path` (NUL-terminated).
    private func writePath(_ bytes: [UInt8], into addr: inout sockaddr_un, cap: Int) {
        withUnsafeMutablePointer(to: &addr.sun_path) {
            $0.withMemoryRebound(to: CChar.self, capacity: cap) { dst in
                for (i, b) in bytes.enumerated() { dst[i] = CChar(bitPattern: b) }
                dst[bytes.count] = 0
            }
        }
    }
}
