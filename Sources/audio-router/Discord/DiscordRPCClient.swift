import Foundation
import os.log

/// Reads Discord voice-channel **occupancy** over the local RPC/IPC socket and exposes
/// it as an observable `occupancy` count, so auto-pause can trigger on "≥2 people in my
/// current voice channel" instead of the coarse "a comms app is emitting audio"
/// heuristic. See `docs/discord-rpc-integration-plan.md`.
///
/// macOS / Discord expose no per-app voice signal to a third party except this local
/// IPC socket, and its `rpc` / `rpc.voice.read` scopes are approved-partner gated — an
/// unapproved app only works when the authorizing user is on the app's **tester list**.
/// So this is an opt-in, **read-only**, team-only enhancement, layered on top of the
/// audio heuristic which stays as the universal fallback.
///
/// `@MainActor @Observable`, like `HotkeyEngine`/`AppStore`. The socket reader
/// (`DiscordIPCSocket`) runs off-main on its own queue and only yields `Sendable`
/// `DiscordFrame`s; because `runWithReconnect()` is an `async` method on a `@MainActor`
/// type, each `for try await frame` iteration resumes on the main actor, so `handle(_:)`
/// mutates state while main-actor-isolated — no manual hop needed. This subsystem never
/// touches Core Audio or the RT render thread.
@MainActor
@Observable
final class DiscordRPCClient {
    /// Humans in the user's current voice channel (bots excluded; **includes self**).
    /// Auto-pause engages at `>= 2` — i.e. me + at least one other. See the plan doc.
    private(set) var occupancy = 0
    /// True once an authenticated RPC session is live.
    private(set) var isConnected = false
    /// Human-readable status for the Settings UI.
    private(set) var statusText = "Disconnected"
    /// Called (on the main actor) whenever `occupancy` changes — `AppStore` hooks this.
    var onOccupancyChanged: ((Int) -> Void)?
    /// Called (on the main actor) whenever `isConnected` flips — `AppStore` hooks this to
    /// re-arm/park the auto-pause heuristic and poll cadence, which otherwise only react
    /// to occupancy changes (a connect that seeds occupancy at its current value fires no
    /// occupancy callback at all).
    var onConnectionChanged: ((Bool) -> Void)?

    private let log = Logger(subsystem: "audio-router", category: "Discord")
    /// Must match a redirect URI registered on the Discord application. Never actually
    /// navigated (AUTHORIZE returns the code over IPC); only validated at token exchange.
    private static let redirectURI = "http://localhost"
    private static let scopes = ["rpc", "rpc.voice.read"]
    private static let voiceStateEvents = ["VOICE_STATE_CREATE", "VOICE_STATE_UPDATE", "VOICE_STATE_DELETE"]

    private var task: Task<Void, Never>?
    private var socket: DiscordIPCSocket?
    private var clientID = ""
    private var clientSecret = ""

    // Per-connection roster state.
    private var currentChannelID: String?
    private var members: [String: Bool] = [:]   // user.id -> isBot
    // Per-connection auth guards, so a gated/declined auth can't loop forever. Reset at
    // the top of each reconnect iteration. Safe as plain instance vars because all frame
    // handling for the single live connection is serialized on the main actor (one
    // `runWithReconnect` task; the `for try await` processes frames one at a time, fully
    // awaiting any HTTPS hop before the next frame) — they are NOT per-socket identities.
    private var didRefresh = false
    private var didAuthorize = false

    // MARK: - Lifecycle

    func start(clientID: String, clientSecret: String) {
        stop()
        self.clientID = clientID
        self.clientSecret = clientSecret
        task = Task { [weak self] in await self?.runWithReconnect() }
    }

    func stop() {
        task?.cancel()
        task = nil
        socket?.close()
        socket = nil
        setConnected(false)
        members.removeAll()
        currentChannelID = nil
        setOccupancy(0)
        statusText = "Disconnected"
    }

    private func runWithReconnect() async {
        while !Task.isCancelled {
            didRefresh = false
            didAuthorize = false
            do {
                let sock = try DiscordIPCSocket.connect()
                socket = sock
                statusText = "Connecting…"
                log.info("IPC socket connected; sending handshake (client_id=\(self.clientID, privacy: .public))")
                try sock.send(opcode: .handshake, json: ["v": 1, "client_id": clientID])
                for try await frame in sock.frames() {
                    if Task.isCancelled { break }
                    await handle(frame, on: sock)
                }
            } catch {
                log.debug("Discord IPC closed: \(String(describing: error), privacy: .public)")
            }
            socket?.close()
            socket = nil
            setConnected(false)
            members.removeAll()
            currentChannelID = nil
            setOccupancy(0)
            if Task.isCancelled { break }
            statusText = "Discord not running"
            try? await Task.sleep(for: .seconds(3))   // back off, then re-probe from slot 0
        }
    }

    // MARK: - Frame handling

    private func handle(_ frame: DiscordFrame, on sock: DiscordIPCSocket) async {
        switch frame.opcode {
        case .ping:
            try? sock.send(opcode: .pong, json: frame.json() ?? [:])
            return
        case .close:
            log.debug("Discord sent CLOSE frame")
            sock.close()   // finishes the stream → reconnect
            return
        case .handshake, .pong:
            return
        case .frame:
            break
        }

        guard let obj = frame.json() else { log.debug("RPC frame: non-JSON op1 body"); return }
        let cmd = obj["cmd"] as? String
        let evt = obj["evt"] as? String
        let data = obj["data"] as? [String: Any]
        log.debug("RPC frame cmd=\(cmd ?? "-", privacy: .public) evt=\(evt ?? "-", privacy: .public)")

        if evt == "ERROR" {
            let msg = (data?["message"] as? String) ?? "unknown error"
            log.error("Discord RPC error: \(msg, privacy: .public)")
            if !isConnected { await recoverFromAuthError(on: sock) }
            else { statusText = "Discord error: \(msg)" }
            return
        }

        if cmd == "DISPATCH" {
            await handleDispatch(evt: evt, data: data, on: sock)
            return
        }

        // Command responses (cmd != DISPATCH).
        switch cmd {
        case "AUTHORIZE":
            if let code = data?["code"] as? String { await exchangeAndAuthenticate(code: code, on: sock) }
        case "AUTHENTICATE":
            setConnected(true)
            statusText = "Connected"
            log.info("authenticated — connected; seeding voice channel")
            sendCmd("GET_SELECTED_VOICE_CHANNEL", on: sock)   // seed
            sendCmd("SUBSCRIBE", evt: "VOICE_CHANNEL_SELECT", on: sock)
            sendCmd("SUBSCRIBE", evt: "VOICE_CONNECTION_STATUS", on: sock)
        case "GET_SELECTED_VOICE_CHANNEL":
            applySeed(channel: obj["data"] as? [String: Any], on: sock)
        default:
            break   // SUBSCRIBE / UNSUBSCRIBE acks
        }
    }

    private func handleDispatch(evt: String?, data: [String: Any]?, on sock: DiscordIPCSocket) async {
        switch evt {
        case "READY":
            await beginAuth(on: sock)
        case "VOICE_CHANNEL_SELECT":
            channelChanged(to: data?["channel_id"] as? String, on: sock)
        case "VOICE_STATE_CREATE", "VOICE_STATE_UPDATE":
            if let m = data, let id = memberID(m) { members[id] = isBot(m); recompute() }
        case "VOICE_STATE_DELETE":
            if let m = data, let id = memberID(m) { members.removeValue(forKey: id); recompute() }
        case "VOICE_CONNECTION_STATUS":
            if let state = data?["state"] as? String, state == "DISCONNECTED" || state == "VOICE_DISCONNECTED" {
                members.removeAll(); currentChannelID = nil; recompute()
            }
        default:
            break
        }
    }

    // MARK: - Auth

    private func beginAuth(on sock: DiscordIPCSocket) async {
        if let token = DiscordSecretStore.get(account: DiscordSecretStore.accessToken) {
            log.info("READY — re-authenticating with stored token")
            sendCmd("AUTHENTICATE", args: ["access_token": token], on: sock)
        } else if let refresh = DiscordSecretStore.get(account: DiscordSecretStore.refreshToken) {
            log.info("READY — refreshing stored token")
            didRefresh = true
            await refreshAndAuthenticate(refresh: refresh, on: sock)
        } else {
            log.info("READY — sending AUTHORIZE (approve the consent dialog in Discord)")
            didAuthorize = true
            statusText = "Approve audio-router in Discord…"
            sendCmd("AUTHORIZE", args: ["client_id": clientID, "scopes": Self.scopes], on: sock)
        }
    }

    /// After an auth-phase ERROR: drop the stale token, then try refresh, then a fresh
    /// AUTHORIZE — each gated by a per-connection flag so a gated/declined app can't loop.
    private func recoverFromAuthError(on sock: DiscordIPCSocket) async {
        DiscordSecretStore.delete(account: DiscordSecretStore.accessToken)
        if !didRefresh, let refresh = DiscordSecretStore.get(account: DiscordSecretStore.refreshToken) {
            didRefresh = true
            await refreshAndAuthenticate(refresh: refresh, on: sock)
        } else if !didAuthorize {
            didAuthorize = true
            sendCmd("AUTHORIZE", args: ["client_id": clientID, "scopes": Self.scopes], on: sock)
        } else {
            statusText = "Couldn't authorize — check the client secret and that the app's redirect URI is http://localhost"
        }
    }

    private func exchangeAndAuthenticate(code: String, on sock: DiscordIPCSocket) async {
        do {
            let tok = try await DiscordOAuth.exchange(code: code, clientID: clientID,
                                                      clientSecret: clientSecret, redirectURI: Self.redirectURI)
            storeTokens(tok)
            sendCmd("AUTHENTICATE", args: ["access_token": tok.access_token], on: sock)
        } catch {
            log.error("OAuth token exchange failed")   // DiscordOAuth already logged the HTTP detail
            statusText = "Discord sign-in failed — check the client secret and that the app's redirect URI is http://localhost"
        }
    }

    private func refreshAndAuthenticate(refresh: String, on sock: DiscordIPCSocket) async {
        do {
            let tok = try await DiscordOAuth.refresh(refreshToken: refresh, clientID: clientID,
                                                     clientSecret: clientSecret)
            storeTokens(tok)
            sendCmd("AUTHENTICATE", args: ["access_token": tok.access_token], on: sock)
        } catch {
            log.error("OAuth refresh failed")   // DiscordOAuth already logged the HTTP detail
            if !didAuthorize {
                didAuthorize = true
                sendCmd("AUTHORIZE", args: ["client_id": clientID, "scopes": Self.scopes], on: sock)
            } else {
                statusText = "Couldn't authorize — check the client secret and that the app's redirect URI is http://localhost"
            }
        }
    }

    private func storeTokens(_ tok: DiscordOAuth.TokenResponse) {
        DiscordSecretStore.set(tok.access_token, account: DiscordSecretStore.accessToken)
        if let r = tok.refresh_token { DiscordSecretStore.set(r, account: DiscordSecretStore.refreshToken) }
    }

    // MARK: - Occupancy roster

    /// Rebuild the roster from a `GET_SELECTED_VOICE_CHANNEL` response and (re)subscribe
    /// the channel-scoped voice-state deltas. `data == null` means "not in any channel".
    private func applySeed(channel: [String: Any]?, on sock: DiscordIPCSocket) {
        if let old = currentChannelID { unsubscribeVoiceStates(channelID: old, on: sock) }
        members.removeAll()
        guard let channel, let chID = channel["id"] as? String else {
            currentChannelID = nil
            recompute()
            return
        }
        currentChannelID = chID
        let states = (channel["voice_states"] as? [[String: Any]]) ?? []
        for m in states { if let id = memberID(m) { members[id] = isBot(m) } }
        log.info("seeded channel; \(states.count) voice_states, \(self.members.count) members")
        subscribeVoiceStates(channelID: chID, on: sock)
        recompute()
    }

    /// The local user moved channels (or left): drop the old channel's subscriptions and
    /// re-seed the new one. Channel-scoped subscriptions do NOT follow the user.
    private func channelChanged(to newID: String?, on sock: DiscordIPCSocket) {
        if let old = currentChannelID { unsubscribeVoiceStates(channelID: old, on: sock) }
        currentChannelID = nil
        members.removeAll()
        recompute()   // reset to 0 now (keeps occupancy == roster); applySeed repopulates
        if newID != nil {
            sendCmd("GET_SELECTED_VOICE_CHANNEL", on: sock)   // applySeed sets channel + subscribes
        }
    }

    private func subscribeVoiceStates(channelID: String, on sock: DiscordIPCSocket) {
        for e in Self.voiceStateEvents { sendCmd("SUBSCRIBE", args: ["channel_id": channelID], evt: e, on: sock) }
    }

    private func unsubscribeVoiceStates(channelID: String, on sock: DiscordIPCSocket) {
        for e in Self.voiceStateEvents { sendCmd("UNSUBSCRIBE", args: ["channel_id": channelID], evt: e, on: sock) }
    }

    private func recompute() {
        setOccupancy(members.values.filter { !$0 }.count)   // exclude bots; includes self
    }

    private func setConnected(_ connected: Bool) {
        guard isConnected != connected else { return }
        isConnected = connected
        onConnectionChanged?(connected)
    }

    private func setOccupancy(_ n: Int) {
        guard n != occupancy else { return }
        occupancy = n
        log.info("occupancy=\(n) (engages auto-pause at >= 2)")
        if isConnected {
            statusText = n >= 2 ? "In a Discord call (\(n))" : (n == 0 ? "Not in a call" : "Alone in channel")
        }
        onOccupancyChanged?(n)
    }

    // MARK: - Helpers

    /// Sends an op-1 command frame. `evt` is a TOP-LEVEL sibling of `cmd` (a common trap
    /// is nesting it in `args`, which silently fails). Every command carries a unique nonce.
    private func sendCmd(_ cmd: String, args: [String: Any] = [:], evt: String? = nil, on sock: DiscordIPCSocket) {
        var payload: [String: Any] = ["cmd": cmd, "args": args, "nonce": UUID().uuidString]
        if let evt { payload["evt"] = evt }
        do { try sock.send(opcode: .frame, json: payload) }
        catch { log.error("send \(cmd, privacy: .public) failed: \(String(describing: error), privacy: .public)") }
    }

    private func memberID(_ m: [String: Any]) -> String? {
        (m["user"] as? [String: Any])?["id"] as? String
    }

    private func isBot(_ m: [String: Any]) -> Bool {
        ((m["user"] as? [String: Any])?["bot"] as? Bool) ?? false
    }
}
