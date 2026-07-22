import Foundation

/// Synchronous CLI-side client for the local control channel. Connects to the running
/// app's UNIX socket, sends one request line, reads one reply line, closes. Blocking I/O
/// with deadlines — fine here because the CLI's `main` is synchronous.
///
/// `send` returns `nil` when nothing answered (the app isn't running / no server bound),
/// letting the CLI fall back to the config-file path where that makes sense. A non-nil
/// `Reply` (even one with `ok == false`) means the app answered.
///
/// Note: this is an `enum`, so its own `send` would shadow POSIX `send` and `connect`
/// would recurse — POSIX socket calls are `Darwin.`-prefixed throughout.
enum ControlClient {
    struct Reply {
        let ok: Bool
        let data: Any?
        let error: String?
    }

    /// Send one command. `nil` ⇒ couldn't connect (treat as "app not running"). A non-nil
    /// reply means the server answered — inspect `ok`/`error`.
    static func send(cmd: String, args: [String: Any] = [:], timeout: TimeInterval = 5.0) -> Reply? {
        guard let fd = openConnection(timeout: 0.25) else { return nil }
        defer { Darwin.close(fd) }
        setReadTimeout(fd, seconds: timeout)

        let request: [String: Any] = ["cmd": cmd, "args": args]
        guard var line = try? JSONSerialization.data(withJSONObject: request) else {
            return Reply(ok: false, data: nil, error: "encode failed")
        }
        line.append(0x0A)
        guard writeAll(fd, line) else { return Reply(ok: false, data: nil, error: "write failed") }

        guard let respData = readReplyLine(fd),
              let obj = (try? JSONSerialization.jsonObject(with: respData)) as? [String: Any] else {
            return Reply(ok: false, data: nil, error: "no response from app")
        }
        return Reply(ok: obj["ok"] as? Bool ?? false, data: obj["data"], error: obj["error"] as? String)
    }

    /// Quick probe: is the app's control server reachable? A bare connect with no exchange.
    static func isAvailable() -> Bool {
        guard let fd = openConnection(timeout: 0.25) else { return false }
        Darwin.close(fd)
        return true
    }

    // MARK: - Connection

    /// Non-blocking connect bounded by `timeout` so an absent/wedged server can't hang the
    /// CLI. Returns a blocking fd on success (blocking is convenient for the tiny
    /// request/reply that follows, which is separately capped by `SO_RCVTIMEO`).
    private static func openConnection(timeout: TimeInterval) -> Int32? {
        let path = ControlProtocol.socketPath
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let cap = MemoryLayout.size(ofValue: addr.sun_path)
        let bytes = Array(path.utf8)
        guard bytes.count < cap else { Darwin.close(fd); return nil }
        withUnsafeMutablePointer(to: &addr.sun_path) {
            $0.withMemoryRebound(to: CChar.self, capacity: cap) { dst in
                for (i, b) in bytes.enumerated() { dst[i] = CChar(bitPattern: b) }
                dst[bytes.count] = 0
            }
        }

        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let r = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, len) }
        }
        if r != 0 {
            guard errno == EINPROGRESS else { Darwin.close(fd); return nil }
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let ms = Int32((timeout * 1000).rounded())
            guard poll(&pfd, 1, ms) > 0, (pfd.revents & Int16(POLLOUT)) != 0 else { Darwin.close(fd); return nil }
            var soErr: Int32 = 0
            var l = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &l)
            guard soErr == 0 else { Darwin.close(fd); return nil }
        }
        _ = fcntl(fd, F_SETFL, flags)   // back to blocking for the exchange
        return fd
    }

    private static func setReadTimeout(_ fd: Int32, seconds: TimeInterval) {
        var tv = timeval(tv_sec: Int(seconds), tv_usec: Int32((seconds - floor(seconds)) * 1_000_000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        // A server that closed early (shutdown mid-request) must surface as a write error,
        // not a SIGPIPE that kills the CLI.
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
    }

    // MARK: - Blocking I/O

    private static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return false }
            var off = 0
            while off < data.count {
                let n = write(fd, base + off, data.count - off)
                if n > 0 { off += n; continue }
                if n < 0 && errno == EINTR { continue }
                return false
            }
            return true
        }
    }

    private static func readReplyLine(_ fd: Int32, max: Int = 1 << 20) -> Data? {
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
                return nil   // timeout (EAGAIN) or hard error
            }
        }
        return buf
    }
}
