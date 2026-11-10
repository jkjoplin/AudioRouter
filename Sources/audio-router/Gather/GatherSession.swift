import Foundation
import Security
import os.log

/// One office the signed-in account can see. `lastVisited` picks the default when
/// the user hasn't chosen one.
struct GatherSpace: Identifiable, Equatable, Sendable {
    var id: String
    var name: String
    var lastVisited: Date?
}

/// A Firebase session adopted from the Gather desktop app. The refresh token is what
/// we keep; the ID token lasts about an hour.
struct GatherIdentity: Equatable, Sendable {
    var idToken: String
    var refreshToken: String
    var uid: String
    var email: String?
    var expiresAt: Date
}

enum GatherSessionError: LocalizedError {
    case noSession
    case rejected
    case keychain
    case unauthorized
    case api(Int)
    case noSpace

    var errorDescription: String? {
        switch self {
        case .noSession:
            return "Sign in to the Gather app on this Mac, then try again."
        case .rejected:
            return "Gather rejected the saved login. Open Gather and sign in, then try again."
        case .keychain:
            return "Couldn't save the Gather login to Keychain."
        case .unauthorized:
            return "The Gather login expired. Open Gather and sign in, then try again."
        case .api(let code):
            return "Gather didn't answer (HTTP \(code))."
        case .noSpace:
            return "This Gather account isn't in an office yet."
        }
    }
}

/// Keychain slot for the adopted Gather session. Same rules as `DiscordSecretStore`:
/// not in `routes.json`, readable after the first unlock so a login item can start.
enum GatherSecretStore {
    private static let service = "audio-router.gather"
    private static let logger = Logger(subsystem: "audio-router", category: "Gather")

    static let refreshToken = "refresh_token"
    static let idToken = "id_token"
    static let email = "email"

    @discardableResult
    static func set(_ value: String, account: String) -> Bool {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let status = upsert(value, query: base,
            update: { SecItemUpdate($0, $1) }, add: { SecItemAdd($0, nil) })
        if status != errSecSuccess {
            logger.error("Keychain set failed (\(status))")
            return false
        }
        return true
    }

    /// Preserve the item's access controls and the previous credential on failure.
    /// Injected operations let the duplicate/denied paths be tested without Keychain access.
    static func upsert(_ value: String, query: [String: Any],
                       update: (CFDictionary, CFDictionary) -> OSStatus,
                       add: (CFDictionary) -> OSStatus) -> OSStatus {
        let attributes = [kSecValueData as String: Data(value.utf8)] as CFDictionary
        let status = update(query as CFDictionary, attributes)
        guard status == errSecItemNotFound else { return status }
        var item = query
        item[kSecValueData as String] = Data(value.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let added = add(item as CFDictionary)
        // Another refresh can insert between our update and add. Update it once;
        // never delete an existing credential to resolve the collision.
        return added == errSecDuplicateItem ? update(query as CFDictionary, attributes) : added
    }

    static func get(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func delete(account: String) {
        SecItemDelete([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ] as CFDictionary)
    }
}

/// Adopts the Gather desktop app's Firebase session and talks to Gather's REST API.
///
/// There is no public presence API for Gather 2.0. The desktop app stores its
/// Firebase refresh token in IndexedDB; reading it once is enough to mint our own
/// ID tokens after that. The token is the user's own login on this Mac.
enum GatherSession {
    /// Public Firebase web key shipped in Gather's client. It identifies the project;
    /// it does not grant access without a user's refresh token.
    static let firebaseKey = "AIzaSyDPwTbXLMPbIkg6UKr49VrHWwkrOdRh__E"
    static let apiBase = URL(string: "https://api.v2.gather.town/api/v2")!
    private static let logger = Logger(subsystem: "audio-router", category: "Gather")

    static func indexedDBDirectory() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/GatherV2/IndexedDB/https_app.v2.gather.town_0.indexeddb.leveldb", isDirectory: true)
    }

    static func gameSocketURL(spaceID: String, uid: String) -> URL? {
        var components = URLComponents(string: "wss://game-router.v2.gather.town/gather-game-v2")
        components?.queryItems = [
            URLQueryItem(name: "spaceId", value: spaceID),
            URLQueryItem(name: "authUserId", value: uid),
        ]
        return components?.url
    }

    /// Saved id wins when it is still in the list. Otherwise the office visited last.
    static func preferredSpace(in spaces: [GatherSpace], savedID: String) -> GatherSpace? {
        if !savedID.isEmpty, let match = spaces.first(where: { $0.id == savedID }) {
            return match
        }
        return spaces.sorted { lhs, rhs in
            let left = lhs.lastVisited ?? .distantPast
            let right = rhs.lastVisited ?? .distantPast
            if left != right { return left > right }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }.first
    }

    /// Copies the desktop app's current session into the Keychain. Tries the newest
    /// IndexedDB candidates first; Gather rotates the refresh token, and older copies
    /// linger in the `.ldb` table after a `.log` write.
    static func adoptDesktopSession() async throws -> GatherIdentity {
        let directory = indexedDBDirectory()
        let tokens = await Task.detached(priority: .utility) {
            scanDesktopRefreshTokens(in: directory)
        }.value
        guard !tokens.isEmpty else { throw GatherSessionError.noSession }

        var tried = 0
        for token in tokens.prefix(5) {
            tried += 1
            do {
                let identity = try await exchange(refreshToken: token)
                guard store(identity) else { throw GatherSessionError.keychain }
                return identity
            } catch GatherSessionError.keychain {
                throw GatherSessionError.keychain
            } catch {
                logger.error("Gather login candidate \(tried) was rejected")
            }
        }
        throw GatherSessionError.rejected
    }

    /// An ID token that is still valid for at least two minutes, refreshing if needed.
    static func validIdentity(forceRefresh: Bool = false) async throws -> GatherIdentity {
        guard let refresh = GatherSecretStore.get(account: GatherSecretStore.refreshToken) else {
            throw GatherSessionError.noSession
        }
        if !forceRefresh, let cached = GatherSecretStore.get(account: GatherSecretStore.idToken),
           let identity = identity(idToken: cached, refreshToken: refresh),
           identity.expiresAt.timeIntervalSinceNow > 120 {
            return identity
        }
        let identity = try await exchange(refreshToken: refresh)
        guard store(identity) else { throw GatherSessionError.keychain }
        return identity
    }

    static func recentSpaces(idToken: String) async throws -> [GatherSpace] {
        var request = URLRequest(url: apiBase.appendingPathComponent("users/me/recent-spaces"))
        request.setValue("Bearer \(idToken)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 15
        let (data, response) = try await URLSession.shared.data(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? -1
        if code == 401 || code == 403 { throw GatherSessionError.unauthorized }
        guard code == 200 else { throw GatherSessionError.api(code) }
        return parseSpaces(data)
    }

    // MARK: - IndexedDB scan

    /// Newest-first refresh tokens found in a Gather IndexedDB directory.
    static func scanDesktopRefreshTokens(in directory: URL) -> [String] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else { return [] }
        let files = names.filter { $0.hasSuffix(".log") || $0.hasSuffix(".ldb") }
            .sorted { lhs, rhs in
                let leftLog = lhs.hasSuffix(".log")
                let rightLog = rhs.hasSuffix(".log")
                if leftLog != rightLog { return leftLog && !rightLog }
                return lhs < rhs
            }
        var found: [String] = []
        for name in files {
            guard let data = try? Data(contentsOf: directory.appendingPathComponent(name)) else { continue }
            found.append(contentsOf: refreshTokens(in: data).reversed())
        }
        var seen = Set<String>()
        return found.filter { seen.insert($0).inserted }
    }

    /// Refresh tokens in file order. The LevelDB value is a Blink structured-clone
    /// blob: the bytes after `refreshToken` are tag `0x22`, a LEB128 length, then
    /// the string. Firebase refresh tokens are long and base64url.
    static func refreshTokens(in data: Data) -> [String] {
        let needle = Data("refreshToken".utf8)
        guard !needle.isEmpty, data.count > needle.count + 8 else { return [] }
        var tokens: [String] = []
        var index = 0
        while index + needle.count < data.count {
            if data[index..<(index + needle.count)] == needle {
                if let token = blinkString(data, at: index + needle.count),
                   token.count > 100,
                   token.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }) {
                    tokens.append(token)
                }
                index += needle.count
            } else {
                index += 1
            }
        }
        return tokens
    }

    static func blinkString(_ data: Data, at start: Int) -> String? {
        guard start < data.count, data[start] == 0x22 else { return nil }
        var length = 0
        var shift = 0
        var j = start + 1
        while j < data.count && shift <= 28 {
            let byte = data[j]
            length |= Int(byte & 0x7f) << shift
            j += 1
            if byte & 0x80 == 0 { break }
            shift += 7
        }
        guard length > 0, length <= 4096, j + length <= data.count else { return nil }
        return String(data: data.subdata(in: j..<(j + length)), encoding: .isoLatin1)
    }

    // MARK: - Token exchange

    private static func exchange(refreshToken: String) async throws -> GatherIdentity {
        guard let url = URL(string: "https://securetoken.googleapis.com/v1/token?key=\(firebaseKey)") else {
            throw GatherSessionError.rejected
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let encoded = percentEncode(refreshToken)
        request.httpBody = "grant_type=refresh_token&refresh_token=\(encoded)".data(using: .utf8)
        let (data, response) = try await URLSession.shared.data(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard code == 200,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let idToken = obj["id_token"] as? String,
              let identity = identity(idToken: idToken, refreshToken: (obj["refresh_token"] as? String) ?? refreshToken)
        else {
            logger.error("Gather token exchange failed (HTTP \(code))")
            throw GatherSessionError.rejected
        }
        return identity
    }

    static func identity(idToken: String, refreshToken: String) -> GatherIdentity? {
        guard let claims = jwtClaims(idToken) else { return nil }
        let uid = (claims["user_id"] as? String) ?? (claims["sub"] as? String)
        guard let uid, !uid.isEmpty else { return nil }
        let exp = (claims["exp"] as? NSNumber)?.doubleValue ?? (claims["exp"] as? Double) ?? 0
        guard exp > 0 else { return nil }
        return GatherIdentity(
            idToken: idToken,
            refreshToken: refreshToken,
            uid: uid,
            email: claims["email"] as? String,
            expiresAt: Date(timeIntervalSince1970: exp)
        )
    }

    static func parseSpaces(_ data: Data) -> [GatherSpace] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        var spaces: [GatherSpace] = []
        for (key, value) in obj {
            guard let row = value as? [String: Any] else { continue }
            let id = (row["id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? key
            guard !id.isEmpty else { continue }
            let name = (row["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Office"
            spaces.append(GatherSpace(id: id, name: name, lastVisited: date(row["lastVisited"])))
        }
        return spaces
    }

    private static func store(_ identity: GatherIdentity) -> Bool {
        guard GatherSecretStore.set(identity.refreshToken, account: GatherSecretStore.refreshToken),
              GatherSecretStore.set(identity.idToken, account: GatherSecretStore.idToken) else { return false }
        if let email = identity.email {
            _ = GatherSecretStore.set(email, account: GatherSecretStore.email)
        }
        return true
    }

    private static func jwtClaims(_ token: String) -> [String: Any]? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var payload = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let pad = (4 - payload.count % 4) % 4
        payload += String(repeating: "=", count: pad)
        guard let data = Data(base64Encoded: payload) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private static func date(_ value: Any?) -> Date? {
        if let s = value as? String {
            let plain = ISO8601DateFormatter()
            if let date = plain.date(from: s) { return date }
            let fractional = ISO8601DateFormatter()
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return fractional.date(from: s)
        }
        if let n = value as? NSNumber {
            let raw = n.doubleValue
            if raw > 1_000_000_000_000 { return Date(timeIntervalSince1970: raw / 1000) }
            if raw > 1_000_000_000 { return Date(timeIntervalSince1970: raw) }
        }
        return nil
    }

    private static func percentEncode(_ token: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-_")
        return token.addingPercentEncoding(withAllowedCharacters: allowed) ?? token
    }
}
