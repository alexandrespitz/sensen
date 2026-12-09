import Foundation

/// A signed-in Google account. Only labels and calendar choices are kept in
/// preferences; the refresh token is in the Keychain under `subject`.
struct GoogleAccount: Codable, Equatable, Identifiable {
    var subject: String
    var email: String
    var calendars: [GoogleCalendarInfo]
    var id: String { subject }
}

/// Signs accounts in and out, and reads their events. One instance, used
/// from the main actor; the network work happens in its async methods.
@MainActor
final class GoogleAccounts {

    private(set) var accounts: [GoogleAccount]
    private let secrets: SecretStore
    private let defaults: UserDefaults
    private let http = GoogleHTTP()
    private var accessTokens: [String: (token: String, expiry: Date)] = [:]
    /// Refresh tokens already read, kept in memory until Sensen quits. The
    /// access token runs out every hour, and going back to the Keychain each
    /// time can bring macOS's password prompt back each time.
    private var refreshTokens: [String: String] = [:]
    private var pendingReads: [String: Task<String?, Never>] = [:]
    /// URL → (ETag, events) so an unchanged calendar costs a 304.
    private var cache: [URL: (etag: String, events: [CalendarEvent], next: String?)] = [:]
    private var listener: LoopbackListener?

    static let defaultsKey = "googleAccounts"

    init(secrets: SecretStore = KeychainSecretStore(), defaults: UserDefaults = .standard) {
        self.secrets = secrets
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.defaultsKey),
           let saved = try? JSONDecoder().decode([GoogleAccount].self, from: data) {
            // An account whose token is gone (deleted in Keychain Access) is
            // not signed in any more.
            let tokens = Set(secrets.accounts())
            accounts = saved.filter { tokens.contains($0.subject) }
        } else {
            accounts = []
        }
    }

    var client: GoogleClient? { GoogleClient.configured }

    private func save() {
        defaults.set(try? JSONEncoder().encode(accounts), forKey: Self.defaultsKey)
    }

    // MARK: - Sign in / out

    /// Opens Google's sign-in page with `open` (the system browser) and waits
    /// for it to come back to 127.0.0.1.
    func signIn(open: (URL) -> Void) async throws -> GoogleAccount {
        guard let client else { throw GoogleAuthError.notConfigured }
        listener?.stop()
        let listener = LoopbackListener()
        self.listener = listener
        defer {
            listener.stop()
            if self.listener === listener { self.listener = nil }
        }
        try listener.start()
        let redirect = "http://127.0.0.1:\(listener.port)"
        let pkce = PKCE()
        let state = Base64URL.random(bytes: 16)
        open(GoogleAuth.authorizationURL(client: client, redirect: redirect, pkce: pkce, state: state))

        let request = try await listener.awaitRedirect(page: GoogleAuth.browserPage)
        let reply = try LoopbackRedirect.parse(request, expectedState: state).get()
        let tokens = try await GoogleAuth.exchange(
            code: reply.code, client: client, redirect: redirect, pkce: pkce, http: http)

        guard GoogleScopes.required.isSubset(of: tokens.grantedScopes) else {
            if let r = tokens.refreshToken { await GoogleAuth.revoke(r, http: http) }
            throw GoogleAuthError.missingScopes
        }
        guard let refresh = tokens.refreshToken,
              let identity = tokens.idToken.flatMap(GoogleIdentity.from(idToken:))
        else { throw GoogleAuthError.badResponse }

        try secrets.write(refresh, account: identity.subject)
        refreshTokens[identity.subject] = refresh
        accessTokens[identity.subject] = (tokens.accessToken, Date().addingTimeInterval((tokens.expiresIn ?? 3600) - 60))
        var account = accounts.first { $0.subject == identity.subject }
            ?? GoogleAccount(subject: identity.subject, email: identity.email, calendars: [])
        account.email = identity.email
        upsert(account)
        try await refreshCalendars(identity.subject)
        return accounts.first { $0.subject == identity.subject } ?? account
    }

    /// Cancels a sign-in that is waiting for the browser.
    func cancelSignIn() {
        listener?.stop()
        listener = nil
    }

    /// Revokes the token at Google, then deletes it and the account here.
    func remove(_ subject: String) async {
        if let refresh = await readSecret(subject) { await GoogleAuth.revoke(refresh, http: http) }
        secrets.delete(account: subject)
        refreshTokens[subject] = nil
        accessTokens[subject] = nil
        accounts.removeAll { $0.subject == subject }
        // The ETag cache is keyed by URL, which doesn't say whose it is.
        cache = [:]
        save()
    }

    func setCalendar(_ calendarID: String, enabled: Bool, account subject: String) {
        guard let a = accounts.firstIndex(where: { $0.subject == subject }),
              let c = accounts[a].calendars.firstIndex(where: { $0.id == calendarID })
        else { return }
        accounts[a].calendars[c].enabled = enabled
        save()
    }

    private func upsert(_ account: GoogleAccount) {
        if let i = accounts.firstIndex(where: { $0.subject == account.subject }) {
            accounts[i] = account
        } else {
            accounts.append(account)
        }
        save()
    }

    // MARK: - Reading

    func refreshCalendars(_ subject: String) async throws {
        guard var account = accounts.first(where: { $0.subject == subject }) else { return }
        var all: [GoogleCalendarInfo] = []
        var page: String?
        repeat {
            let data = try await get(GoogleCalendarAPI.calendarListURL(pageToken: page), subject: subject).data
            let parsed = try GoogleCalendarAPI.calendars(from: data, previous: account.calendars)
            all += parsed.list
            page = parsed.next
        } while page != nil
        account.calendars = all.sorted { ($0.primary ? 0 : 1, $0.title.lowercased()) < ($1.primary ? 0 : 1, $1.title.lowercased()) }
        upsert(account)
    }

    /// Events of every ticked calendar in every account, between the two
    /// dates. An account that fails is reported and skipped.
    func events(from: Date, to: Date) async -> (events: [CalendarEvent], problems: [String: String]) {
        var events: [CalendarEvent] = []
        var problems: [String: String] = [:]
        for account in accounts {
            do {
                if account.calendars.isEmpty { try await refreshCalendars(account.subject) }
                let current = accounts.first { $0.subject == account.subject } ?? account
                for calendar in current.calendars where calendar.enabled {
                    events += try await calendarEvents(calendar, account: current, from: from, to: to)
                }
            } catch {
                problems[account.email] = error.localizedDescription
            }
        }
        return (events, problems)
    }

    private func calendarEvents(_ calendar: GoogleCalendarInfo, account: GoogleAccount, from: Date, to: Date)
        async throws -> [CalendarEvent]
    {
        var events: [CalendarEvent] = []
        var page: String?
        repeat {
            let url = GoogleCalendarAPI.eventsURL(calendarID: calendar.id, from: from, to: to, pageToken: page)
            let cached = cache[url]
            let (data, response) = try await get(url, subject: account.subject, etag: cached?.etag)
            if response.statusCode == 304, let cached {
                events += cached.events
                page = cached.next
                continue
            }
            let parsed = try GoogleCalendarAPI.events(from: data, calendar: calendar, accountEmail: account.email)
            if let etag = response.value(forHTTPHeaderField: "ETag") { cache[url] = (etag, parsed.events, parsed.next) }
            events += parsed.events
            page = parsed.next
        } while page != nil
        return events
    }

    /// Keychain reads run off the main thread: after an update macOS may ask
    /// for the password before handing the token over, and that wait must
    /// only hold up the calendar, never dictation or the window. One read at
    /// a time per account, so a prompt left waiting doesn't stack up more.
    func readSecret(_ subject: String) async -> String? {
        if let known = refreshTokens[subject] { return known }
        if let pending = pendingReads[subject] { return await pending.value }
        let secrets = self.secrets
        let read = Task.detached(priority: .utility) { secrets.read(account: subject) }
        pendingReads[subject] = read
        let token = await read.value
        pendingReads[subject] = nil
        // Signed out while the prompt was up: don't bring the token back.
        if let token, accounts.contains(where: { $0.subject == subject }) { refreshTokens[subject] = token }
        return token
    }

    private func accessToken(_ subject: String) async throws -> String {
        if let t = accessTokens[subject], t.expiry > Date() { return t.token }
        guard let client else { throw GoogleAuthError.notConfigured }
        guard let refresh = await readSecret(subject) else { throw GoogleAuthError.notSignedIn }
        let response = try await GoogleAuth.refresh(refresh, client: client, http: http)
        accessTokens[subject] = (response.accessToken, Date().addingTimeInterval((response.expiresIn ?? 3600) - 60))
        if let rotated = response.refreshToken, rotated != refresh {
            refreshTokens[subject] = rotated
            let secrets = self.secrets
            await Task.detached { try? secrets.write(rotated, account: subject) }.value
        }
        return response.accessToken
    }

    private func get(_ url: URL, subject: String, etag: String? = nil) async throws -> (data: Data, response: HTTPURLResponse) {
        var request = URLRequest(url: url)
        request.setValue("Bearer \(try await accessToken(subject))", forHTTPHeaderField: "Authorization")
        if let etag { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        var (data, response) = try await http.send(request)
        if response.statusCode == 401 {
            // The access token expired early: refresh once and retry.
            accessTokens[subject] = nil
            request.setValue("Bearer \(try await accessToken(subject))", forHTTPHeaderField: "Authorization")
            (data, response) = try await http.send(request)
        }
        guard response.statusCode == 200 || response.statusCode == 304 else {
            throw GoogleAuthError.http(response.statusCode, String(decoding: data.prefix(300), as: UTF8.self))
        }
        return (data, response)
    }
}
