import Foundation
import os.log

/// The one HTTPS hop in the Discord flow: exchanging the IPC-delivered authorization
/// code for an access/refresh token, and refreshing it later. Kept off the IPC frame
/// path so `DiscordRPCClient` stays focused on the socket.
///
/// Discord documents no PKCE / public-client flow, so the token exchange needs the
/// `client_secret` (sent via HTTP Basic). The secret is read from the Keychain by the
/// caller and passed in — never embedded in source.
enum DiscordOAuth {
    private static let logger = Logger(subsystem: "audio-router", category: "DiscordOAuth")
    private static let tokenURL = URL(string: "https://discord.com/api/oauth2/token")!

    struct TokenResponse: Decodable, Sendable {
        let access_token: String
        let refresh_token: String?
        let expires_in: Int?
        let token_type: String?
        let scope: String?
    }

    enum OAuthError: Error { case http(Int, String) }

    /// Authorization-code grant: exchange the `data.code` from the RPC AUTHORIZE reply.
    static func exchange(code: String, clientID: String, clientSecret: String,
                         redirectURI: String) async throws -> TokenResponse {
        try await post(form: [
            "grant_type": "authorization_code",
            "code": code,
            "redirect_uri": redirectURI,
        ], clientID: clientID, clientSecret: clientSecret)
    }

    /// Refresh grant: skip the in-client consent on subsequent runs.
    static func refresh(refreshToken: String, clientID: String,
                        clientSecret: String) async throws -> TokenResponse {
        try await post(form: [
            "grant_type": "refresh_token",
            "refresh_token": refreshToken,
        ], clientID: clientID, clientSecret: clientSecret)
    }

    private static func post(form: [String: String], clientID: String,
                             clientSecret: String) async throws -> TokenResponse {
        var req = URLRequest(url: tokenURL)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let basic = Data("\(clientID):\(clientSecret)".utf8).base64EncodedString()
        req.setValue("Basic \(basic)", forHTTPHeaderField: "Authorization")
        req.httpBody = Data(form.map { "\($0.key)=\(escape($0.value))" }.joined(separator: "&").utf8)

        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            let body = String(data: data, encoding: .utf8) ?? ""
            // Status code is safe to log openly; the body may echo request detail, so keep it private.
            logger.error("token endpoint HTTP \(code, privacy: .public): \(body, privacy: .private)")
            throw OAuthError.http(code, body)
        }
        return try JSONDecoder().decode(TokenResponse.self, from: data)
    }

    private static func escape(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? s
    }
}
