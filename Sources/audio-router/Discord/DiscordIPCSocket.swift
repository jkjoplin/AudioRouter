import Foundation
import os.log

/// A decoded Discord IPC frame: an 8-byte little-endian `(opcode, length)` header
/// followed by a UTF-8 JSON body. A value type so it can cross the reader-queue →
/// `@MainActor` boundary safely.
struct DiscordFrame: Sendable {
    /// 0=HANDSHAKE 1=FRAME 2=CLOSE 3=PING 4=PONG.
    enum Opcode: UInt32, Sendable { case handshake = 0, frame = 1, close = 2, ping = 3, pong = 4 }
    let opcode: Opcode
    let payload: Data
    func json() -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any]
    }
}

enum DiscordIPCError: Error { case noSocketFound, pathTooLong, closedByPeer }

/// Raw `AF_UNIX` client for Discord's local IPC socket (`$TMPDIR/discord-ipc-0…9`),
/// with the exact 8-byte little-endian framing the RPC protocol uses.
///
/// Deliberately a POSIX socket + `DispatchIO` rather than `Network.framework`:
/// `NWConnection`'s client-side Unix-socket connect is the under-documented path
/// (`NWEndpoint.unix` is authoritatively the *bind/listen* endpoint), and the framing
/// here demands byte-exact buffering across partial reads — BSD sockets give precise
/// control. Per Apple/Quinn: when `Network.framework` can't cleanly serve a Unix-socket
/// need, use BSD sockets.
///
/// NOT `@MainActor`: it owns `fd` / `io` / `inbox`, all confined to one private serial
/// queue, so it is `@unchecked Sendable` — the compiler can't prove the queue
/// confinement (same idiom as `nonisolated(unsafe)` in `Permissions`). Never read
/// `inbox`/`fd` off `queue`. It never touches Core Audio or the RT render thread.
final class DiscordIPCSocket: @unchecked Sendable {
    private let log = Logger(subsystem: "audio-router", category: "DiscordIPC")
    private let queue = DispatchQueue(label: "audio-router.discord.ipc")
    private var fd: Int32 = -1
    private var io: DispatchIO?
    private var inbox = Data()   // accumulates partial reads; only touched on `queue`

    // MARK: connect / probe

    /// Probe `discord-ipc-0` … `-9` across every plausible temp dir; keep the first that
    /// connects. Throws if none.
    ///
    /// The Discord desktop client puts the socket in the **real per-user Darwin temp dir**
    /// (`confstr(_CS_DARWIN_USER_TEMP_DIR)` → `/var/folders/.../T/`). We probe that FIRST,
    /// because the `$TMPDIR` env var can be overridden or unset depending on how *we* were
    /// launched (e.g. a login item, or a tool that exports its own `TMPDIR`) and would then
    /// point somewhere the socket isn't. Then fall back to the documented env-var order and
    /// `/tmp`. (Without the confstr probe, an app launched with a stray `TMPDIR` silently
    /// fails to find a running Discord.)
    static func connect() throws -> DiscordIPCSocket {
        var bases: [String] = []
        var buf = [CChar](repeating: 0, count: 1024)
        let n = confstr(_CS_DARWIN_USER_TEMP_DIR, &buf, buf.count)
        if n > 0, n <= buf.count { bases.append(String(cString: buf)) }

        let env = ProcessInfo.processInfo.environment
        for key in ["XDG_RUNTIME_DIR", "TMPDIR", "TMP", "TEMP"] {
            if let v = env[key], !v.isEmpty { bases.append(v) }
        }
        bases.append("/tmp")

        var seen = Set<String>()
        for raw in bases {
            let base = raw.hasSuffix("/") ? raw : raw + "/"
            guard seen.insert(base).inserted else { continue }
            for i in 0...9 {
                if let s = try? DiscordIPCSocket(path: base + "discord-ipc-\(i)") { return s }
            }
        }
        throw DiscordIPCError.noSocketFound
    }

    private init(path: String) throws {
        let s = socket(AF_UNIX, SOCK_STREAM, 0)
        guard s >= 0 else { throw DiscordIPCError.noSocketFound }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let cap = MemoryLayout.size(ofValue: addr.sun_path)   // 104 on Darwin
        let bytes = Array(path.utf8)
        guard bytes.count < cap else { Darwin.close(s); throw DiscordIPCError.pathTooLong }
        withUnsafeMutablePointer(to: &addr.sun_path) {
            $0.withMemoryRebound(to: CChar.self, capacity: cap) { dst in
                for (j, b) in bytes.enumerated() { dst[j] = CChar(bitPattern: b) }
                dst[bytes.count] = 0
            }
        }
        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let r = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(s, $0, len) }
        }
        guard r == 0 else { Darwin.close(s); throw DiscordIPCError.noSocketFound }
        self.fd = s
    }

    // MARK: write — framed send, enqueued on the IPC queue (never blocks the caller)

    /// Encodes the frame on the caller's thread (so a malformed payload throws
    /// synchronously) then enqueues the actual `write()` on the serial IPC queue —
    /// **non-blocking**, so a caller on the main actor never stalls on socket I/O. A
    /// write failure tears down the socket, which the read loop observes as EOF and the
    /// client turns into a reconnect. The serial queue preserves send order.
    func send(opcode: DiscordFrame.Opcode, json: [String: Any]) throws {
        let body = try JSONSerialization.data(withJSONObject: json)
        var header = Data(capacity: 8)
        var op = opcode.rawValue.littleEndian
        var len = UInt32(body.count).littleEndian
        withUnsafeBytes(of: &op)  { header.append(contentsOf: $0) }
        withUnsafeBytes(of: &len) { header.append(contentsOf: $0) }
        let frame = header + body
        queue.async { [weak self] in try? self?.writeAll(frame) }
    }

    private func writeAll(_ data: Data) throws {
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            var off = 0
            while off < data.count {
                let n = write(fd, base + off, data.count - off)
                if n > 0 { off += n; continue }
                if n < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) { continue }
                throw DiscordIPCError.closedByPeer
            }
        }
    }

    // MARK: async read loop — yields decoded frames; runs entirely off-main

    /// A single `DispatchIO` read of unbounded length streams chunks (with `done==false`)
    /// until EOF/error (`done==true`); partial reads are buffered in `inbox` until a full
    /// header+body is present, so one `read` covers the whole connection.
    ///
    /// `setLimit(lowWater: 1)` is REQUIRED: without it, `DispatchIO` buffers incoming data
    /// against its (large, unspecified) default low-water mark and won't invoke the handler
    /// until that many bytes accumulate — so a small frame like Discord's `READY` reply
    /// sits undelivered and the whole handshake stalls silently. `lowWater: 1` delivers
    /// bytes as soon as any arrive.
    func frames() -> AsyncThrowingStream<DiscordFrame, Error> {
        AsyncThrowingStream { continuation in
            let theFD = fd
            let channel = DispatchIO(type: .stream, fileDescriptor: theFD, queue: queue) { _ in
                Darwin.close(theFD)   // cleanup: close the fd once DispatchIO releases it
            }
            channel.setLimit(lowWater: 1)   // deliver bytes as they arrive (see note above)
            self.io = channel
            channel.read(offset: 0, length: Int.max, queue: queue) { [weak self] done, data, error in
                guard let self else { continuation.finish(throwing: DiscordIPCError.closedByPeer); return }
                if let data, !data.isEmpty {
                    data.enumerateBytes { buffer, _, _ in self.inbox.append(contentsOf: buffer) }
                    self.drain(into: continuation)
                }
                if error != 0 || done {
                    continuation.finish(throwing: DiscordIPCError.closedByPeer)  // hard error or EOF
                }
            }
            continuation.onTermination = { @Sendable _ in self.close() }
        }
    }

    /// Pull every complete frame out of `inbox`, leaving any partial tail buffered.
    private func drain(into c: AsyncThrowingStream<DiscordFrame, Error>.Continuation) {
        while inbox.count >= 8 {
            let opRaw = inbox.subdata(in: 0..<4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.littleEndian
            let len   = inbox.subdata(in: 4..<8).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.littleEndian
            let total = 8 + Int(len)
            guard inbox.count >= total else { return }   // header present, body not yet
            let body = inbox.subdata(in: 8..<total)
            inbox.removeSubrange(0..<total)
            if let op = DiscordFrame.Opcode(rawValue: opRaw) {
                c.yield(DiscordFrame(opcode: op, payload: body))
            }
        }
    }

    func close() {
        queue.sync {
            io?.close(flags: .stop)   // cleanup handler closes the fd
            io = nil
            fd = -1
        }
    }

    deinit {
        // If frames() never created the DispatchIO (which owns the fd), close it here.
        if io == nil, fd >= 0 { Darwin.close(fd) }
    }
}
