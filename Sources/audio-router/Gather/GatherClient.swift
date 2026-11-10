import Foundation
import os.log

private struct GatherHandshakeError: Error {}

/// One read-only game-socket connection. `URLSessionWebSocketTask` stays inside the
/// actor so it never has to cross an isolation boundary.
private actor GatherSocket {
    private let session: URLSession
    private let task: URLSessionWebSocketTask

    init(url: URL) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.waitsForConnectivity = false
        let session = URLSession(configuration: configuration)
        self.session = session
        let task = session.webSocketTask(with: url)
        self.task = task
        task.resume()
    }

    func send(_ data: Data) async throws {
        try await task.send(.data(data))
    }

    func next() async throws -> Data {
        switch try await task.receive() {
        case .data(let data):
            return data
        case .string(let text):
            return Data(text.utf8)
        @unknown default:
            return Data()
        }
    }

    func close() {
        task.cancel(with: .goingAway, reason: nil)
        session.invalidateAndCancel()
    }
}

/// Watches the local user's Gather office and publishes how many people are in
/// their conversation.
///
/// The connection is an observer: it sends Authenticate, ConnectToSpace, Subscribe,
/// and `loadSpaceUser`, then heartbeats. It never sends `enterSpace`, so it does not
/// put an avatar in the room or increment the enter counter. A second connection on
/// the same account does not evict the desktop app (measured against Gather's
/// protocol in 2026; the server can still change it).
///
/// Auto-pause engages at occupancy ≥ 2. Gather's own audio is not a call signal —
/// the office makes sound all day — so this client is the only Gather trigger.
@MainActor
@Observable
final class GatherClient {
    /// Headcount auto-pause compares against 2. 0 when you're at your desk, alone
    /// in a bubble, or in a status that should leave music up (Busy, Away, Focus).
    private(set) var occupancy = 0
    private(set) var isConnected = false
    private(set) var statusText = "Disconnected"
    private(set) var spaces: [GatherSpace] = []
    private(set) var accountEmail: String?

    init(loadSavedAccount: Bool = true) {
        accountEmail = loadSavedAccount ? GatherSecretStore.get(account: GatherSecretStore.email) : nil
    }

    var onOccupancyChanged: ((Int) -> Void)?
    var onConnectionChanged: ((Bool) -> Void)?
    /// Fired when the office we actually joined is chosen, including the default.
    var onSpaceChosen: ((String) -> Void)?

    private let log = Logger(subsystem: "audio-router", category: "Gather")
    private var task: Task<Void, Never>?
    private var sideTasks: [Task<Void, Never>] = []
    private var socket: GatherSocket?
    private var preferredSpaceID = ""
    private var lastFrameAt = Date.distantPast

    func note(_ text: String) {
        statusText = text
    }

    func remember(_ identity: GatherIdentity) {
        accountEmail = identity.email ?? accountEmail
    }

    func start(preferredSpaceID: String) {
        stop()
        self.preferredSpaceID = preferredSpaceID
        task = Task { [weak self] in await self?.run() }
    }

    func stop() {
        task?.cancel()
        task = nil
        cancelSideTasks()
        let open = socket
        socket = nil
        if let open {
            Task { await open.close() }
        }
        setConnected(false)
        setOccupancy(0)
        statusText = "Disconnected"
    }

    // MARK: - Connection

    private func run() async {
        while !Task.isCancelled {
            var opened: GatherSocket?
            var retryStatus = "Reconnecting…"
            var stopRetrying = false
            do {
                var identity = try await GatherSession.validIdentity()
                remember(identity)
                let spaces: [GatherSpace]
                do {
                    spaces = try await GatherSession.recentSpaces(idToken: identity.idToken)
                } catch GatherSessionError.unauthorized {
                    identity = try await GatherSession.validIdentity(forceRefresh: true)
                    remember(identity)
                    spaces = try await GatherSession.recentSpaces(idToken: identity.idToken)
                }
                guard !Task.isCancelled else { break }
                self.spaces = spaces.sorted { ($0.lastVisited ?? .distantPast) > ($1.lastVisited ?? .distantPast) }
                guard let space = GatherSession.preferredSpace(in: spaces, savedID: preferredSpaceID) else {
                    statusText = GatherSessionError.noSpace.localizedDescription
                    stopRetrying = true
                    break
                }
                onSpaceChosen?(space.id)
                guard let url = GatherSession.gameSocketURL(spaceID: space.id, uid: identity.uid) else {
                    statusText = "Couldn't open a Gather connection."
                    stopRetrying = true
                    break
                }
                let sock = GatherSocket(url: url)
                opened = sock
                socket = sock
                statusText = "Connecting to \(space.name)…"
                log.info("observer connecting to \(space.name, privacy: .public)")
                try await sendHandshake(on: sock, token: identity.idToken, spaceID: space.id)
                armWatchdogs(on: sock)
                try await read(from: sock, authUserId: identity.uid, spaceName: space.name)
            } catch GatherSessionError.noSession {
                statusText = GatherSessionError.noSession.localizedDescription
                stopRetrying = true
            } catch GatherSessionError.keychain {
                statusText = "Gather login couldn't be saved to Keychain. Reconnect in Settings → Calls."
                log.error("Gather credential update failed; waiting for an explicit reconnect")
                stopRetrying = true
            } catch is GatherHandshakeError {
                retryStatus = "Gather didn't accept the session. Open Gather, sign in, then connect again."
                log.error("handshake produced heartbeats but no office state")
            } catch {
                if !Task.isCancelled {
                    log.error("Gather connection ended: \(String(describing: error), privacy: .public)")
                }
            }
            cancelSideTasks()
            if let mine = opened {
                await mine.close()
                if let current = socket, current === mine { socket = nil }
            }
            setConnected(false)
            setOccupancy(0)
            if Task.isCancelled || stopRetrying { break }
            statusText = retryStatus
            try? await Task.sleep(for: .seconds(3))
        }
        if !Task.isCancelled {
            setConnected(false)
        }
    }

    private func sendHandshake(on sock: GatherSocket, token: String, spaceID: String) async throws {
        let frames: [GatherValue] = [
            .map([
                "type": .string("Authenticate"),
                "credential": .map([
                    "type": .string("JWT"),
                    "jwt": .string(token),
                ]),
            ]),
            .map([
                "type": .string("ConnectToSpace"),
                "spaceId": .string(spaceID),
            ]),
            .map(["type": .string("Subscribe")]),
            .map([
                "type": .string("Action"),
                "txnId": .string(UUID().uuidString),
                "action": .string("loadSpaceUser"),
                "args": .array([
                    .string("SpaceUser"),
                    .null,
                    .map([
                        "connectionTarget": .string("OfficeView"),
                        "clientPlatform": .string("Desktop"),
                    ]),
                ]),
            ]),
        ]
        for frame in frames {
            try await sock.send(try GatherMsgpack.encode(frame))
        }
    }

    private func armWatchdogs(on sock: GatherSocket) {
        lastFrameAt = Date()
        let heartbeat = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                guard !Task.isCancelled else { return }
                let stamp = Int64(Date().timeIntervalSince1970 * 1000)
                let frame = GatherValue.map([
                    "type": .string("Heartbeat"),
                    "timestamp": .int(stamp),
                    "origin": .string("Client"),
                ])
                guard let data = try? GatherMsgpack.encode(frame) else { return }
                try? await sock.send(data)
            }
        }
        let silence = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard let self, !Task.isCancelled else { return }
                if Date().timeIntervalSince(self.lastFrameAt) > 45 {
                    self.log.error("Gather socket went silent; reconnecting")
                    await sock.close()
                    return
                }
            }
        }
        sideTasks = [heartbeat, silence]
    }

    private func read(from sock: GatherSocket, authUserId: String, spaceName: String) async throws {
        var office = GatherOffice(authUserId: authUserId)
        let started = Date()
        var sawFrame = false
        while !Task.isCancelled {
            let data = try await sock.next()
            lastFrameAt = Date()
            if data.isEmpty { continue }
            sawFrame = true
            let frame = try GatherMsgpack.decode(data)
            let changed = office.ingest(frame)
            if office.selfId != nil, changed || !isConnected {
                if !isConnected {
                    setConnected(true)
                    log.info("observer ready")
                }
                publish(office, fallbackSpace: spaceName)
            } else if office.selfId == nil, sawFrame, Date().timeIntervalSince(started) > 20 {
                throw GatherHandshakeError()
            }
        }
    }

    private func publish(_ office: GatherOffice, fallbackSpace: String) {
        let presence = office.presence
        statusText = presence.statusLine(space: fallbackSpace)
        setOccupancy(presence.occupancy)
    }

    private func cancelSideTasks() {
        sideTasks.forEach { $0.cancel() }
        sideTasks.removeAll()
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
        onOccupancyChanged?(n)
    }
}
