import AppKit
import AuthenticationServices
import CryptoKit
import Foundation
import LocalAuthentication
import ObjectiveC
import Security

struct SpotifyQueue: Equatable {
    let currentlyPlaying: SpotifyTrack?
    let upcoming: [SpotifyTrack]
}

enum SpotifyAPI {
    static let redirectURI = "local-controltrack-tracker://spotify-callback"
    static let scopes = "user-read-playback-state"
    static let dashboardURL = URL(string: "https://developer.spotify.com/dashboard")!
    private static let clientIDKey = "spotifyClientID"
    private static let tokenService = "local.controltrack.tracker.spotify"
    private static let tokenAccount = "oauth"

    struct AuthError: LocalizedError {
        let message: String
        var invalidGrant = false
        var errorDescription: String? { message }
    }

    struct Tokens: Codable, Equatable {
        var accessToken: String
        var refreshToken: String
        var expiresAt: Date

        var isExpired: Bool { expiresAt.timeIntervalSinceNow < 60 }
    }

    static var clientID: String {
        get { UserDefaults.standard.string(forKey: clientIDKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }
        set { UserDefaults.standard.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: clientIDKey) }
    }

    static var isSignedIn: Bool { loadTokens() != nil }

    static func signOut() throws {
        try saveTokens(nil)
    }

    static func makeCodeVerifier() -> String {
        var bytes = [UInt8](repeating: 0, count: 64)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return base64URL(Data(bytes))
    }

    static func codeChallenge(for verifier: String) -> String {
        let digest = SHA256.hash(data: Data(verifier.utf8))
        return base64URL(Data(digest))
    }

    static func authorizationURL(clientID: String, verifier: String, state: String) -> URL? {
        var components = URLComponents(string: "https://accounts.spotify.com/authorize")!
        components.queryItems = [
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "scope", value: scopes),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "code_challenge", value: codeChallenge(for: verifier)),
        ]
        return components.url
    }

    @MainActor
    static func signIn(anchor: ASPresentationAnchor) async throws {
        let id = clientID
        guard !id.isEmpty else { throw AuthError(message: "Add your Spotify Client ID first.") }
        let verifier = makeCodeVerifier()
        let state = makeCodeVerifier()
        guard let url = authorizationURL(clientID: id, verifier: verifier, state: state) else {
            throw AuthError(message: "Could not start Spotify sign-in.")
        }
        let callback = try await authenticate(url: url, anchor: anchor)
        guard let components = URLComponents(url: callback, resolvingAgainstBaseURL: false) else {
            throw AuthError(message: "Spotify returned an invalid redirect.")
        }
        let items = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).compactMap { item in
            item.value.map { (item.name, $0) }
        })
        if let error = items["error"] {
            throw AuthError(message: error == "access_denied" ? "Spotify sign-in was canceled." : "Spotify sign-in failed (\(error)).")
        }
        guard items["state"] == state, let code = items["code"], !code.isEmpty else {
            throw AuthError(message: "Spotify sign-in could not be verified. Try again.")
        }
        let tokens = try await exchangeCode(code, verifier: verifier, clientID: id)
        try saveTokens(tokens)
    }

    static func queue() async throws -> SpotifyQueue {
        try await loadQueue(allowRefresh: true)
    }

    private static func loadQueue(allowRefresh: Bool) async throws -> SpotifyQueue {
        let token = try await accessToken()
        var request = URLRequest(url: URL(string: "https://api.spotify.com/v1/me/player/queue")!, timeoutInterval: 12)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        switch (response as? HTTPURLResponse)?.statusCode ?? 0 {
        case 200:
            return try parseQueue(data)
        case 204, 404:
            return SpotifyQueue(currentlyPlaying: nil, upcoming: [])
        case 401:
            guard allowRefresh, var tokens = loadTokens() else {
                try? saveTokens(nil)
                throw AuthError(message: "Spotify sign-in expired. Sign in again to see the queue.")
            }
            tokens.expiresAt = .distantPast
            let refreshed = try await refresh(tokens)
            try saveTokens(refreshed)
            return try await loadQueue(allowRefresh: false)
        case 403:
            throw AuthError(message: "This Spotify account can’t read the queue. Check the app’s API access.")
        case 429:
            throw AuthError(message: "Spotify rate limited the queue request. Try again shortly.")
        default:
            throw AuthError(message: "Could not load the Spotify queue.")
        }
    }

    static func parseQueue(_ data: Data) throws -> SpotifyQueue {
        let decoded = try JSONDecoder().decode(QueueResponse.self, from: data)
        return SpotifyQueue(
            currentlyPlaying: decoded.currently_playing.flatMap(track(from:)),
            upcoming: decoded.queue.compactMap(track(from:))
        )
    }

    private static func track(from item: QueueItem) -> SpotifyTrack? {
        guard item.type == "track" || item.type == nil else { return nil }
        let title = item.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !title.isEmpty else { return nil }
        let artists = (item.artists ?? []).compactMap { $0.name?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let artwork = (item.album?.images ?? []).compactMap(\.url).compactMap(URL.init(string:)).first
        return SpotifyTrack(
            title: title,
            artist: artists.joined(separator: ", "),
            album: item.album?.name ?? "",
            uri: item.uri ?? "",
            artwork: artwork,
            duration: Double(item.duration_ms ?? 0) / 1000
        )
    }

    private static func accessToken() async throws -> String {
        guard var tokens = loadTokens() else {
            throw AuthError(message: "Sign in with Spotify to see the queue.")
        }
        if !tokens.isExpired { return tokens.accessToken }
        tokens = try await refresh(tokens)
        try saveTokens(tokens)
        return tokens.accessToken
    }

    private static func exchangeCode(_ code: String, verifier: String, clientID: String) async throws -> Tokens {
        try await tokenRequest([
            "grant_type": "authorization_code",
            "code": code,
            "redirect_uri": redirectURI,
            "client_id": clientID,
            "code_verifier": verifier,
        ])
    }

    private static func refresh(_ tokens: Tokens) async throws -> Tokens {
        let id = clientID
        guard !id.isEmpty else { throw AuthError(message: "Add your Spotify Client ID first.") }
        do {
            var refreshed = try await tokenRequest([
                "grant_type": "refresh_token",
                "refresh_token": tokens.refreshToken,
                "client_id": id,
            ])
            if refreshed.refreshToken.isEmpty { refreshed.refreshToken = tokens.refreshToken }
            return refreshed
        } catch let error as AuthError where error.invalidGrant {
            try? saveTokens(nil)
            throw AuthError(message: "Spotify sign-in expired. Sign in again to see the queue.")
        } catch let error as AuthError {
            throw error
        } catch {
            throw AuthError(message: "Could not refresh Spotify sign-in. Check your connection and try again.")
        }
    }

    private static func tokenRequest(_ fields: [String: String]) async throws -> Tokens {
        var request = URLRequest(url: URL(string: "https://accounts.spotify.com/api/token")!, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = formBody(fields)
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            let body = String(data: data, encoding: .utf8) ?? ""
            if status == 400 && body.contains("invalid_grant") {
                throw AuthError(message: "Spotify sign-in expired. Sign in again to see the queue.", invalidGrant: true)
            }
            throw AuthError(message: "Spotify could not issue an access token. Check the Client ID and redirect URI.")
        }
        let payload = try JSONDecoder().decode(TokenResponse.self, from: data)
        guard !payload.access_token.isEmpty else { throw AuthError(message: "Spotify returned an empty access token.") }
        return Tokens(
            accessToken: payload.access_token,
            refreshToken: payload.refresh_token ?? "",
            expiresAt: Date().addingTimeInterval(TimeInterval(max(60, payload.expires_in)))
        )
    }

    @MainActor
    private static func authenticate(url: URL, anchor: ASPresentationAnchor) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            let session = ASWebAuthenticationSession(url: url, callbackURLScheme: "local-controltrack-tracker") { callback, error in
                if let error {
                    let cancelled = (error as NSError).code == ASWebAuthenticationSessionError.canceledLogin.rawValue
                    continuation.resume(throwing: AuthError(message: cancelled ? "Spotify sign-in was canceled." : error.localizedDescription))
                } else if let callback {
                    continuation.resume(returning: callback)
                } else {
                    continuation.resume(throwing: AuthError(message: "Spotify sign-in failed."))
                }
            }
            let presenter = AuthPresenter(anchor: anchor)
            session.presentationContextProvider = presenter
            session.prefersEphemeralWebBrowserSession = false
            objc_setAssociatedObject(session, &Associated.presenter, presenter, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            guard session.start() else {
                continuation.resume(throwing: AuthError(message: "Could not open the Spotify sign-in window."))
                return
            }
            objc_setAssociatedObject(session, &Associated.session, session, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
    }

    private static func formBody(_ fields: [String: String]) -> Data {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        let body = fields.map { key, value in
            "\(key)=\(value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")"
        }.joined(separator: "&")
        return Data(body.utf8)
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    // Each helper install is ad-hoc signed, so a Keychain item named
    // local.controltrack.tracker.spotify loses its Allow entry every time.
    // The session file stays put across those installs.
    private static var sessionURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Focus Ledger/spotify-session.json")
    }

    private static func loadTokens() -> Tokens? {
        if let tokens = readSessionFile() { return tokens }
        guard let tokens = loadKeychainTokens() else { return nil }
        if writeSessionFile(tokens) { deleteKeychainTokens() }
        return tokens
    }

    private static func saveTokens(_ tokens: Tokens?) throws {
        if let tokens {
            guard writeSessionFile(tokens) else {
                throw AuthError(message: "Could not save Spotify sign-in. Check available disk space and file permissions, then try again.")
            }
        } else {
            if FileManager.default.fileExists(atPath: sessionURL.path) {
                do {
                    try FileManager.default.removeItem(at: sessionURL)
                } catch {
                    throw AuthError(message: "Could not remove the saved Spotify sign-in: \(error.localizedDescription)")
                }
            }
        }
        deleteKeychainTokens()
    }

    private static func readSessionFile() -> Tokens? {
        guard let data = try? Data(contentsOf: sessionURL),
              let tokens = try? JSONDecoder().decode(Tokens.self, from: data),
              !tokens.accessToken.isEmpty,
              !tokens.refreshToken.isEmpty else { return nil }
        return tokens
    }

    private static func writeSessionFile(_ tokens: Tokens) -> Bool {
        guard let data = try? JSONEncoder().encode(tokens) else { return false }
        do {
            try FileManager.default.createDirectory(at: sessionURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: sessionURL, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: sessionURL.path)
            return true
        } catch {
            return false
        }
    }

    private static func keychainQuery() -> [String: Any] {
        let context = LAContext()
        context.interactionNotAllowed = true
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: tokenService,
            kSecAttrAccount as String: tokenAccount,
            kSecUseAuthenticationContext as String: context,
        ]
    }

    private static func loadKeychainTokens() -> Tokens? {
        var query = keychainQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let tokens = try? JSONDecoder().decode(Tokens.self, from: data),
              !tokens.accessToken.isEmpty,
              !tokens.refreshToken.isEmpty else { return nil }
        return tokens
    }

    private static func deleteKeychainTokens() {
        SecItemDelete(keychainQuery() as CFDictionary)
    }

    private struct TokenResponse: Decodable {
        let access_token: String
        let expires_in: Int
        let refresh_token: String?
    }

    private struct QueueResponse: Decodable {
        let currently_playing: QueueItem?
        let queue: [QueueItem]
    }

    private struct QueueItem: Decodable {
        let type: String?
        let name: String?
        let uri: String?
        let duration_ms: Int?
        let artists: [Named]?
        let album: Album?

        struct Named: Decodable { let name: String? }
        struct Album: Decodable {
            let name: String?
            let images: [Image]?
        }
        struct Image: Decodable { let url: String? }
    }

    private final class AuthPresenter: NSObject, ASWebAuthenticationPresentationContextProviding {
        let anchor: ASPresentationAnchor
        init(anchor: ASPresentationAnchor) { self.anchor = anchor }
        func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor { anchor }
    }

    private enum Associated {
        static var presenter: UInt8 = 0
        static var session: UInt8 = 0
    }
}
