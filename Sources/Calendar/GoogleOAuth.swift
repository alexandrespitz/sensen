import CryptoKit
import Foundation

// Google sign-in, as an installed app: the system browser, a one-shot
// listener on 127.0.0.1, PKCE. No embedded web view, no Sensen server.
//
// This folder (Sources/Calendar) is the only code in Sensen that talks to
// Google, and it talks only to the three hosts in `GoogleHosts`. The audio,
// transcription, speaker and meeting code never references it; a test
// (CalendarIsolationTests) fails if that changes.

enum GoogleHosts {
    static let accounts = "accounts.google.com"
    static let oauth = "oauth2.googleapis.com"
    static let api = "www.googleapis.com"
    static let allowed: Set<String> = [accounts, oauth, api]

    static let authorize = URL(string: "https://accounts.google.com/o/oauth2/v2/auth")!
    static let token = URL(string: "https://oauth2.googleapis.com/token")!
    static let revoke = URL(string: "https://oauth2.googleapis.com/revoke")!
}

enum GoogleScopes {
    /// The calendars the account is subscribed to, sub-calendars included.
    static let calendarList = "https://www.googleapis.com/auth/calendar.calendarlist.readonly"
    /// Events, with attendees and conference links. Read-only.
    static let events = "https://www.googleapis.com/auth/calendar.events.readonly"
    /// Only to show which account is which.
    static let identity = ["openid", "email"]

    static var all: [String] { identity + [calendarList, events] }
    static let required: Set<String> = [calendarList, events]
}

/// The OAuth client this build was given (Config/Google.xcconfig → Info.plist).
struct GoogleClient: Equatable {
    var id: String
    var secret: String?

    static var configured: GoogleClient? {
        let info = Bundle.main.infoDictionary ?? [:]
        guard let id = (info["GOOGLE_OAUTH_CLIENT_ID"] as? String)?.trimmingCharacters(in: .whitespaces),
              id.hasSuffix(".apps.googleusercontent.com")
        else { return nil }
        let secret = (info["GOOGLE_OAUTH_CLIENT_SECRET"] as? String)?.trimmingCharacters(in: .whitespaces)
        return GoogleClient(id: id, secret: secret?.isEmpty == false ? secret : nil)
    }
}

enum Base64URL {
    static func encode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func decode(_ text: String) -> Data? {
        var s = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while s.count % 4 != 0 { s += "=" }
        return Data(base64Encoded: s)
    }

    static func random(bytes: Int) -> String {
        var b = [UInt8](repeating: 0, count: bytes)
        precondition(SecRandomCopyBytes(kSecRandomDefault, bytes, &b) == errSecSuccess)
        return encode(Data(b))
    }
}

/// RFC 7636, S256.
struct PKCE: Equatable {
    let verifier: String
    let challenge: String

    init(verifier: String = Base64URL.random(bytes: 32)) {
        self.verifier = verifier
        challenge = Self.challenge(for: verifier)
    }

    static func challenge(for verifier: String) -> String {
        Base64URL.encode(Data(SHA256.hash(data: Data(verifier.utf8))))
    }
}

enum GoogleAuthError: LocalizedError, Equatable {
    case notConfigured
    case denied(String)
    case stateMismatch
    case noCode
    case timedOut
    case missingScopes
    case http(Int, String)
    case badResponse
    case listener(String)
    case notSignedIn

    var errorDescription: String? {
        switch self {
        case .notConfigured: return "Google sign-in isn't configured in this build."
        case .denied(let why): return why == "access_denied" ? "Sign-in was cancelled." : "Google said: \(why)"
        case .stateMismatch: return "The sign-in reply didn't match the request, so Sensen ignored it."
        case .noCode: return "Google's reply had no authorization code."
        case .timedOut: return "Sign-in timed out. Try again."
        case .missingScopes:
            return "Sensen needs read-only access to your calendar list and events. "
                + "Sign in again and leave both calendar boxes ticked."
        case .http(let code, let body): return "Google returned \(code): \(body.prefix(200))"
        case .badResponse: return "Google's reply couldn't be read."
        case .listener(let why): return "Couldn't wait for the browser: \(why)"
        case .notSignedIn: return "This Google account needs to be signed in again."
        }
    }
}

/// What the browser sends back to the loopback listener.
enum LoopbackRedirect {

    struct Reply: Equatable {
        var code: String
        var state: String
    }

    /// Reads "GET /?code=…&state=… HTTP/1.1" (the first line of the request).
    static func parse(_ request: String, expectedState: String) -> Result<Reply, GoogleAuthError> {
        guard let line = request.split(whereSeparator: \.isNewline).first else { return .failure(.noCode) }
        let parts = line.split(separator: " ")
        guard parts.count >= 2, parts[0] == "GET",
              let url = URLComponents(string: "http://127.0.0.1" + parts[1])
        else { return .failure(.noCode) }
        var q: [String: String] = [:]
        for item in url.queryItems ?? [] { q[item.name] = item.value ?? "" }
        // The state is checked first: a reply to someone else's request is
        // ignored, error or not.
        guard q["state"] == expectedState else { return .failure(.stateMismatch) }
        if let error = q["error"] { return .failure(.denied(error)) }
        guard let code = q["code"], !code.isEmpty else { return .failure(.noCode) }
        return .success(Reply(code: code, state: expectedState))
    }

    /// Requests that aren't the redirect (a browser asking for /favicon.ico).
    static func isRedirect(_ request: String) -> Bool {
        guard let line = request.split(whereSeparator: \.isNewline).first else { return false }
        return line.hasPrefix("GET /?")
    }
}

/// A one-request HTTP listener on 127.0.0.1, on a port the system picks.
/// Only loopback: nothing on the network can reach it.
final class LoopbackListener: @unchecked Sendable {
    private var fd: Int32 = -1
    private(set) var port: UInt16 = 0

    func start() throws {
        fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw GoogleAuthError.listener("socket") }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(fd, 4) == 0 else { stop(); throw GoogleAuthError.listener("bind") }
        var out = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &out) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        port = UInt16(bigEndian: out.sin_port)
    }

    /// Waits for the redirect, answers the browser, and returns the request.
    func awaitRedirect(timeout: TimeInterval = 300, page: String) async throws -> String {
        let fd = self.fd
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let deadline = Date().addingTimeInterval(timeout)
                while Date() < deadline {
                    var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                    let ready = poll(&p, 1, 500)
                    if ready < 0 || p.revents & Int16(POLLNVAL) != 0 {
                        // stop() closed the socket: sign-in was cancelled.
                        continuation.resume(throwing: GoogleAuthError.listener("cancelled"))
                        return
                    }
                    guard ready > 0 else { continue }
                    let client = accept(fd, nil, nil)
                    guard client >= 0 else { continue }
                    var buffer = [UInt8](repeating: 0, count: 8192)
                    let n = read(client, &buffer, buffer.count)
                    let request = n > 0 ? String(decoding: buffer[0..<n], as: UTF8.self) : ""
                    let isRedirect = LoopbackRedirect.isRedirect(request)
                    let body = isRedirect ? page : ""
                    let response = "HTTP/1.1 \(isRedirect ? "200 OK" : "404 Not Found")\r\n"
                        + "Content-Type: text/html; charset=utf-8\r\nContent-Length: \(body.utf8.count)\r\n"
                        + "Connection: close\r\n\r\n" + body
                    _ = response.withCString { write(client, $0, strlen($0)) }
                    close(client)
                    if isRedirect { continuation.resume(returning: request); return }
                }
                continuation.resume(throwing: GoogleAuthError.timedOut)
            }
        }
    }

    func stop() {
        if fd >= 0 { close(fd) }
        fd = -1
    }

    deinit { stop() }
}

/// What the token endpoint returns.
struct GoogleTokenResponse: Decodable {
    var accessToken: String
    var expiresIn: Double?
    var refreshToken: String?
    var idToken: String?
    var scope: String?

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token", expiresIn = "expires_in", refreshToken = "refresh_token"
        case idToken = "id_token", scope
    }

    var grantedScopes: Set<String> { Set((scope ?? "").split(separator: " ").map(String.init)) }
}

/// Who signed in, from the ID token. It came straight from Google's token
/// endpoint over TLS, so its signature needn't be checked (OpenID Connect
/// Core §3.1.3.7); it only labels the account anyway.
struct GoogleIdentity: Equatable {
    var subject: String
    var email: String

    static func from(idToken: String) -> GoogleIdentity? {
        let parts = idToken.split(separator: ".")
        guard parts.count >= 2, let data = Base64URL.decode(String(parts[1])),
              let claims = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sub = claims["sub"] as? String
        else { return nil }
        return GoogleIdentity(subject: sub, email: claims["email"] as? String ?? sub)
    }
}

/// The only HTTP client in the Calendar module. Ephemeral (no cookies, no
/// cache on disk), and it refuses any host but Google's three.
final class GoogleHTTP: @unchecked Sendable {
    private let session: URLSession

    init() {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 20
        config.httpAdditionalHeaders = ["User-Agent": "Sensen"]
        session = URLSession(configuration: config)
    }

    static func isAllowed(_ url: URL?) -> Bool {
        guard let url, url.scheme == "https", let host = url.host?.lowercased() else { return false }
        return GoogleHosts.allowed.contains(host)
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard Self.isAllowed(request.url) else { throw GoogleAuthError.badResponse }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw GoogleAuthError.badResponse }
        return (data, http)
    }

    static func form(_ url: URL, _ fields: [(String, String)]) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        request.httpBody = fields
            .map { "\($0.0)=\($0.1.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")" }
            .joined(separator: "&").data(using: .utf8)
        return request
    }
}

/// The OAuth steps, each a single request.
enum GoogleAuth {

    static func authorizationURL(client: GoogleClient, redirect: String, pkce: PKCE, state: String) -> URL {
        var c = URLComponents(url: GoogleHosts.authorize, resolvingAgainstBaseURL: false)!
        c.queryItems = [
            URLQueryItem(name: "client_id", value: client.id),
            URLQueryItem(name: "redirect_uri", value: redirect),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: GoogleScopes.all.joined(separator: " ")),
            URLQueryItem(name: "code_challenge", value: pkce.challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: state),
            // A refresh token, so Sensen doesn't ask again every hour.
            URLQueryItem(name: "access_type", value: "offline"),
            URLQueryItem(name: "prompt", value: "consent select_account"),
        ]
        return c.url!
    }

    static func exchange(
        code: String, client: GoogleClient, redirect: String, pkce: PKCE, http: GoogleHTTP
    ) async throws -> GoogleTokenResponse {
        var fields = [
            ("code", code), ("client_id", client.id), ("code_verifier", pkce.verifier),
            ("grant_type", "authorization_code"), ("redirect_uri", redirect),
        ]
        if let secret = client.secret { fields.append(("client_secret", secret)) }
        return try await tokenRequest(fields, http: http)
    }

    static func refresh(_ refreshToken: String, client: GoogleClient, http: GoogleHTTP) async throws -> GoogleTokenResponse {
        var fields = [("refresh_token", refreshToken), ("client_id", client.id), ("grant_type", "refresh_token")]
        if let secret = client.secret { fields.append(("client_secret", secret)) }
        do {
            return try await tokenRequest(fields, http: http)
        } catch GoogleAuthError.http(400, let body) where body.contains("invalid_grant") {
            // Revoked, expired, or the password changed.
            throw GoogleAuthError.notSignedIn
        }
    }

    /// Best effort: the token is deleted locally whatever Google answers.
    static func revoke(_ token: String, http: GoogleHTTP) async {
        _ = try? await http.send(GoogleHTTP.form(GoogleHosts.revoke, [("token", token)]))
    }

    private static func tokenRequest(_ fields: [(String, String)], http: GoogleHTTP) async throws -> GoogleTokenResponse {
        let (data, response) = try await http.send(GoogleHTTP.form(GoogleHosts.token, fields))
        guard response.statusCode == 200 else {
            throw GoogleAuthError.http(response.statusCode, String(decoding: data, as: UTF8.self))
        }
        guard let decoded = try? JSONDecoder().decode(GoogleTokenResponse.self, from: data) else {
            throw GoogleAuthError.badResponse
        }
        return decoded
    }

    static let browserPage = """
        <!doctype html><meta charset="utf-8"><title>Sensen</title>
        <body style="font: 15px -apple-system, sans-serif; margin: 4em; color: #333">
        <h2>Signed in to Sensen</h2><p>You can close this tab and go back to Sensen.</p></body>
        """
}
