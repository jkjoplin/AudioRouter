import Foundation

/// Shared wire contract for the local control channel — the running menu-bar app serves
/// it, the CLI client speaks it. Newline-delimited JSON over a UNIX domain socket in the
/// same Application Support directory as `routes.json`. One request per connection: the
/// client connects, sends one line, reads one line, and closes.
///
///   Request line:  {"cmd": "status", "args": { … }}
///   Response line: {"ok": true,  "v": 1, "data":  … }
///              or: {"ok": false, "v": 1, "error": "…"}
///
/// Both halves compile into the single executable, so this one file is the source of
/// truth for the framing on either side.
enum ControlProtocol {
    /// Protocol version, echoed in every response so a future client can detect a server
    /// speaking a version it doesn't understand.
    static let version = 1

    /// `control.sock`, beside `routes.json` in the app-support directory. Reusing
    /// `AudioRouterConfig.configURL`'s parent keeps the socket next to the config (and
    /// reuses that path's directory-creation side effect).
    static var socketURL: URL {
        AudioRouterConfig.configURL
            .deletingLastPathComponent()
            .appendingPathComponent("control.sock")
    }

    static var socketPath: String { socketURL.path }

    /// Serialize a response as one newline-terminated JSON line. `data` may be any
    /// JSON-legal value (dict/array/scalar); `error` is set only on failure.
    static func encodeResponse(ok: Bool, data: Any? = nil, error: String? = nil) -> Data {
        var obj: [String: Any] = ["ok": ok, "v": version]
        if let data { obj["data"] = data }
        if let error { obj["error"] = error }
        var line = (try? JSONSerialization.data(withJSONObject: obj))
            ?? Data(#"{"ok":false,"v":1,"error":"encode failed"}"#.utf8)
        line.append(0x0A) // newline frames the response
        return line
    }
}
