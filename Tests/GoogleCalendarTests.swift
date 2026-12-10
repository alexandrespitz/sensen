import XCTest

final class GoogleCalendarTests: XCTestCase {

    // MARK: - PKCE and the authorization request

    func testPKCEMatchesRFC7636() {
        // RFC 7636, Appendix B.
        let pkce = PKCE(verifier: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk")
        XCTAssertEqual(pkce.challenge, "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
    }

    func testFreshVerifiersAreLongAndUnique() {
        let a = PKCE(), b = PKCE()
        XCTAssertNotEqual(a.verifier, b.verifier)
        XCTAssertGreaterThanOrEqual(a.verifier.count, 43)
        XCTAssertNil(a.verifier.rangeOfCharacter(from: CharacterSet(charactersIn: "+/=")))
    }

    func testAuthorizationURL() throws {
        let pkce = PKCE(verifier: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk")
        let url = GoogleAuth.authorizationURL(
            client: GoogleClient(id: "123-abc.apps.googleusercontent.com", secret: "s"),
            redirect: "http://127.0.0.1:51234", pkce: pkce, state: "xyz")
        XCTAssertEqual(url.host, "accounts.google.com")
        let q = Dictionary(uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [])
            .map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(q["redirect_uri"], "http://127.0.0.1:51234")
        XCTAssertEqual(q["code_challenge"], pkce.challenge)
        XCTAssertEqual(q["code_challenge_method"], "S256")
        XCTAssertEqual(q["state"], "xyz")
        XCTAssertEqual(q["access_type"], "offline")
        XCTAssertNil(q["client_secret"], "the secret never goes to the browser")
        let scopes = Set((q["scope"] ?? "").split(separator: " ").map(String.init))
        XCTAssertEqual(scopes, [
            "openid", "email",
            "https://www.googleapis.com/auth/calendar.calendarlist.readonly",
            "https://www.googleapis.com/auth/calendar.events.readonly",
        ])
        XCTAssertFalse(scopes.contains { $0.hasSuffix("/calendar") || $0.hasSuffix("calendar.events") },
                       "read-only scopes only")
    }

    // MARK: - Loopback

    func testLoopbackParser() {
        let ok = "GET /?state=s1&code=4/0Ab-xyz&scope=email%20openid HTTP/1.1\r\nHost: 127.0.0.1:5000\r\n\r\n"
        XCTAssertEqual(try LoopbackRedirect.parse(ok, expectedState: "s1").get(), .init(code: "4/0Ab-xyz", state: "s1"))
        XCTAssertEqual(LoopbackRedirect.parse(ok, expectedState: "other").failure, .stateMismatch)
        XCTAssertEqual(LoopbackRedirect.parse("GET /?error=access_denied&state=s1 HTTP/1.1", expectedState: "s1").failure,
                       .denied("access_denied"))
        XCTAssertEqual(LoopbackRedirect.parse("GET /?error=access_denied HTTP/1.1", expectedState: "s1").failure,
                       .stateMismatch, "an error without our state is someone else's")
        XCTAssertEqual(LoopbackRedirect.parse("GET /?state=s1 HTTP/1.1", expectedState: "s1").failure, .noCode)
        XCTAssertEqual(LoopbackRedirect.parse("", expectedState: "s1").failure, .noCode)
        XCTAssertTrue(LoopbackRedirect.isRedirect(ok))
        XCTAssertFalse(LoopbackRedirect.isRedirect("GET /favicon.ico HTTP/1.1"))
    }

    func testLoopbackListenerAnswersOnlyOnLoopback() async throws {
        let listener = LoopbackListener()
        try listener.start()
        defer { listener.stop() }
        XCTAssertGreaterThan(listener.port, 1023)
        let port = listener.port
        let waiting = Task { try await listener.awaitRedirect(timeout: 10, page: "done") }

        // A browser asking for the favicon first is answered 404 and ignored.
        XCTAssertTrue(Self.rawGET("/favicon.ico", port: port).hasPrefix("HTTP/1.1 404"))
        let reply = Self.rawGET("/?code=c&state=s", port: port)
        XCTAssertTrue(reply.hasPrefix("HTTP/1.1 200"))
        XCTAssertTrue(reply.hasSuffix("done"))
        let request = try await waiting.value
        XCTAssertEqual(try LoopbackRedirect.parse(request, expectedState: "s").get().code, "c")
    }

    func testCancellingTheListenerEndsTheWait() async throws {
        let listener = LoopbackListener()
        try listener.start()
        let waiting = Task { try await listener.awaitRedirect(timeout: 30, page: "") }
        try await Task.sleep(nanoseconds: 200_000_000)
        let started = Date()
        listener.stop()
        do {
            _ = try await waiting.value
            XCTFail("expected cancellation")
        } catch {
            XCTAssertLessThan(Date().timeIntervalSince(started), 3)
        }
    }

    private static func rawGET(_ path: String, port: UInt16) -> String {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = port.bigEndian
        let connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard connected == 0 else { return "" }
        let request = "GET \(path) HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
        _ = request.withCString { write(fd, $0, strlen($0)) }
        var out = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = read(fd, &buffer, buffer.count)
            if n <= 0 { break }
            out.append(contentsOf: buffer[0..<n])
        }
        return String(decoding: out, as: UTF8.self)
    }

    // MARK: - Tokens and identity

    func testTokenResponseAndIdentity() throws {
        let claims = #"{"sub":"10987","email":"alex@example.com","email_verified":true}"#
        let idToken = "eyJhbGciOiJSUzI1NiJ9." + Base64URL.encode(Data(claims.utf8)) + ".sig"
        let json = """
            {"access_token":"ya29.a","expires_in":3599,"refresh_token":"1//r","id_token":"\(idToken)",
             "scope":"openid https://www.googleapis.com/auth/calendar.events.readonly https://www.googleapis.com/auth/userinfo.email https://www.googleapis.com/auth/calendar.calendarlist.readonly","token_type":"Bearer"}
            """
        let response = try JSONDecoder().decode(GoogleTokenResponse.self, from: Data(json.utf8))
        XCTAssertTrue(GoogleScopes.required.isSubset(of: response.grantedScopes))
        XCTAssertEqual(GoogleIdentity.from(idToken: try XCTUnwrap(response.idToken)),
                       GoogleIdentity(subject: "10987", email: "alex@example.com"))
        XCTAssertNil(GoogleIdentity.from(idToken: "not-a-jwt"))

        // Unticking a calendar box on Google's consent screen is caught.
        let partial = try JSONDecoder().decode(GoogleTokenResponse.self, from: Data(
            #"{"access_token":"a","scope":"openid https://www.googleapis.com/auth/calendar.events.readonly"}"#.utf8))
        XCTAssertFalse(GoogleScopes.required.isSubset(of: partial.grantedScopes))
    }

    func testOnlyGooglesThreeHostsOverHTTPS() {
        XCTAssertTrue(GoogleHTTP.isAllowed(URL(string: "https://oauth2.googleapis.com/token")))
        XCTAssertTrue(GoogleHTTP.isAllowed(URL(string: "https://www.googleapis.com/calendar/v3/users/me/calendarList")))
        XCTAssertTrue(GoogleHTTP.isAllowed(URL(string: "https://accounts.google.com/o/oauth2/v2/auth")))
        XCTAssertFalse(GoogleHTTP.isAllowed(URL(string: "http://www.googleapis.com/calendar/v3")))
        XCTAssertFalse(GoogleHTTP.isAllowed(URL(string: "https://www.googleapis.com.evil.net/x")))
        XCTAssertFalse(GoogleHTTP.isAllowed(URL(string: "https://example.com/")))
        XCTAssertFalse(GoogleHTTP.isAllowed(nil))
    }

    func testFormEncodingEscapesTokens() throws {
        let request = GoogleHTTP.form(GoogleHosts.token, [("code", "4/0A b+c&d=e"), ("grant_type", "authorization_code")])
        XCTAssertEqual(String(data: try XCTUnwrap(request.httpBody), encoding: .utf8),
                       "code=4%2F0A%20b%2Bc%26d%3De&grant_type=authorization_code")
        XCTAssertEqual(request.httpMethod, "POST")
    }

    // MARK: - Token storage

    @MainActor
    func testAccountsWithoutATokenAreDropped() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "sensen-google-\(UUID().uuidString)"))
        let secrets = MemorySecretStore()
        let saved = [
            GoogleAccount(subject: "1", email: "a@example.com", calendars: []),
            GoogleAccount(subject: "2", email: "b@example.com", calendars: []),
        ]
        defaults.set(try JSONEncoder().encode(saved), forKey: GoogleAccounts.defaultsKey)
        try secrets.write("1//refresh", account: "1")
        XCTAssertEqual(GoogleAccounts(secrets: secrets, defaults: defaults).accounts.map(\.email), ["a@example.com"])
        // Preferences never hold a token.
        let raw = String(decoding: try XCTUnwrap(defaults.data(forKey: GoogleAccounts.defaultsKey)), as: UTF8.self)
        XCTAssertFalse(raw.contains("1//refresh"))
    }

    @MainActor
    func testRemovingAnAccountDeletesItsToken() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "sensen-google-\(UUID().uuidString)"))
        let secrets = MemorySecretStore()
        defaults.set(try JSONEncoder().encode([GoogleAccount(subject: "1", email: "a@example.com", calendars: [])]),
                     forKey: GoogleAccounts.defaultsKey)
        // No refresh token stored, so remove() has nothing to revoke and
        // makes no request.
        let accounts = GoogleAccounts(secrets: secrets, defaults: defaults)
        try secrets.write("", account: "1")
        secrets.delete(account: "1")
        await accounts.remove("1")
        XCTAssertTrue(accounts.accounts.isEmpty)
        XCTAssertTrue(secrets.accounts().isEmpty)
        XCTAssertEqual(GoogleAccounts(secrets: secrets, defaults: defaults).accounts, [])
    }

    /// The Keychain can ask for the Mac password on every read, so a token is
    /// read once per launch, also when two refreshes ask at the same time.
    @MainActor
    func testReadsTheKeychainOncePerLaunch() async throws {
        final class CountingStore: SecretStore, @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            var reads: Int { lock.withLock { count } }
            func read(account: String) -> String? {
                lock.withLock { count += 1 }
                Thread.sleep(forTimeInterval: 0.05)
                return "1//refresh"
            }
            func write(_ secret: String, account: String) throws {}
            func delete(account: String) {}
            func accounts() -> [String] { ["1"] }
        }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "sensen-google-\(UUID().uuidString)"))
        defaults.set(try JSONEncoder().encode([GoogleAccount(subject: "1", email: "a@example.com", calendars: [])]),
                     forKey: GoogleAccounts.defaultsKey)
        let store = CountingStore()
        let accounts = GoogleAccounts(secrets: store, defaults: defaults)
        async let first = accounts.readSecret("1")
        async let second = accounts.readSecret("1")
        let both = await [first, second]
        let later = await accounts.readSecret("1")
        XCTAssertEqual(both + [later], ["1//refresh", "1//refresh", "1//refresh"])
        XCTAssertEqual(store.reads, 1)
    }

    /// A Google Meet event as Google sends it today: both link fields, and a
    /// local time offset. It is the current event while it is on.
    func testAMeetEventIsPickedUpWhileItIsOn() throws {
        let json = """
            {"items":[{"id":"m1","iCalUID":"m1@google.com","status":"confirmed","summary":"Catch-up",
              "start":{"dateTime":"2026-12-09T16:00:00-05:00","timeZone":"America/New_York"},
              "end":{"dateTime":"2026-12-09T16:30:00-05:00","timeZone":"America/New_York"},
              "hangoutLink":"https://meet.google.com/abc-defg-hij",
              "conferenceData":{"entryPoints":[{"entryPointType":"video","uri":"https://meet.google.com/abc-defg-hij"}]}}]}
            """
        let events = try GoogleCalendarAPI.events(from: Data(json.utf8), calendar: calendar, accountEmail: "a@example.com").events
        func at(_ t: String) -> Date { ISO8601DateFormatter().date(from: t)! }
        XCTAssertEqual(EventPicker.current(events, now: at("2026-12-09T21:02:00Z"))?.link?.host, "meet.google.com")
        XCTAssertNotNil(EventPicker.current(events, now: at("2026-12-09T20:50:00Z")))
        XCTAssertNil(EventPicker.current(events, now: at("2026-12-09T20:49:00Z")))
        XCTAssertNil(EventPicker.current(events, now: at("2026-12-09T21:30:00Z")))
    }

    /// A Meet link that is only in the location, as someone typed it. The
    /// log line that helps explain a miss says which fields exist, not more.
    @MainActor
    func testAMeetLinkInTheLocationIsFound() throws {
        let json = """
            {"items":[{"id":"t1","summary":"Teacher call","location":"meet.google.com/abc-defg-hij",
              "start":{"dateTime":"2026-12-09T15:00:00-05:00"},"end":{"dateTime":"2026-12-09T15:30:00-05:00"}}]}
            """
        let event = try XCTUnwrap(
            GoogleCalendarAPI.events(from: Data(json.utf8), calendar: calendar, accountEmail: "a@example.com").events.first)
        XCTAssertNil(event.conferenceURL)
        XCTAssertEqual(event.link?.absoluteString, "https://meet.google.com/abc-defg-hij")
    }

    func testMemorySecretStore() throws {
        let store = MemorySecretStore()
        try store.write("a", account: "x")
        try store.write("b", account: "x")
        XCTAssertEqual(store.read(account: "x"), "b")
        store.delete(account: "x")
        XCTAssertNil(store.read(account: "x"))
    }

    // MARK: - Calendar list

    func testCalendarListKeepsChoicesAndFollowsGoogleForNewOnes() throws {
        let json = """
            {"items":[
              {"id":"alex@example.com","summary":"alex@example.com","primary":true,"selected":true},
              {"id":"team@group.calendar.google.com","summary":"Team","selected":true},
              {"id":"en.usa#holiday@group.v.calendar.google.com","summary":"Holidays"},
              {"id":"kids@group.calendar.google.com","summary":"Kids","summaryOverride":"Kids' school","selected":true},
              {"id":"gone@group.calendar.google.com","summary":"Old","deleted":true}
            ]}
            """
        let previous = [GoogleCalendarInfo(id: "kids@group.calendar.google.com", title: "Kids", primary: false, enabled: false)]
        let list = try GoogleCalendarAPI.calendars(from: Data(json.utf8), previous: previous).list
        XCTAssertEqual(list.map(\.title), ["alex@example.com", "Team", "Holidays", "Kids' school"])
        XCTAssertEqual(list.map(\.enabled), [true, true, false, false], "new ones follow Google; Kids keeps the user's choice")
        XCTAssertEqual(list.first?.primary, true)
    }

    // MARK: - Events

    private let calendar = GoogleCalendarInfo(id: "alex@example.com", title: "Alex", primary: true, enabled: true)

    private let eventsJSON = """
        {"items":[
          {"id":"e1","iCalUID":"e1@google.com","status":"confirmed","summary":"Weekly planning",
           "start":{"dateTime":"2026-12-10T15:00:00-08:00"},"end":{"dateTime":"2026-12-10T15:30:00-08:00"},
           "organizer":{"email":"dana@example.com","displayName":"Dana Lee"},
           "attendees":[
             {"email":"dana@example.com","displayName":"Dana Lee","organizer":true,"responseStatus":"accepted"},
             {"email":"alex@example.com","self":true,"responseStatus":"accepted"},
             {"email":"room-4@resource.calendar.google.com","displayName":"Room 4","resource":true}],
           "conferenceData":{"entryPoints":[
             {"entryPointType":"phone","uri":"tel:+1-555-0100"},
             {"entryPointType":"video","uri":"https://meet.google.com/abc-defg-hij"}]},
           "description":"Notes: https://zoom.us/j/999"},
          {"id":"e2","iCalUID":"e2@zoom","summary":"Customer call",
           "start":{"dateTime":"2026-12-10T17:00:00.000Z"},"end":{"dateTime":"2026-12-10T17:45:00.000Z"},
           "description":"Join Zoom Meeting<br><a href=\\"https://us02web.zoom.us/j/81234567890?pwd=x\\">https://us02web.zoom.us/j/81234567890?pwd=x</a>",
           "attendees":[{"email":"alex@example.com","self":true,"responseStatus":"declined"}]},
          {"id":"e3","summary":"Old Meet","hangoutLink":"https://meet.google.com/old-link-xyz",
           "start":{"dateTime":"2026-12-10T19:00:00Z"},"end":{"dateTime":"2026-12-10T19:30:00Z"}},
          {"id":"e4","summary":"Offsite","start":{"date":"2026-12-11"},"end":{"date":"2026-12-12"}},
          {"id":"e5","status":"cancelled"}
        ],"nextPageToken":"p2"}
        """

    func testEventMapping() throws {
        let parsed = try GoogleCalendarAPI.events(from: Data(eventsJSON.utf8), calendar: calendar, accountEmail: "alex@example.com")
        XCTAssertEqual(parsed.next, "p2")
        XCTAssertEqual(parsed.events.map(\.title), ["Weekly planning", "Customer call", "Old Meet", "Offsite"])
        let planning = parsed.events[0]
        XCTAssertEqual(planning.link?.absoluteString, "https://meet.google.com/abc-defg-hij",
                       "conferenceData wins over a link in the description")
        XCTAssertEqual(planning.start, ISO8601DateFormatter().date(from: "2026-12-10T23:00:00Z"))
        XCTAssertEqual(planning.attendees.map(\.email), ["dana@example.com", "alex@example.com"], "rooms dropped")
        XCTAssertEqual(planning.organizer?.name, "Dana Lee")
        XCTAssertEqual(planning.iCalUID, "e1@google.com")
        XCTAssertEqual(planning.id, "e1@google.com")
        XCTAssertEqual(planning.source, "google:alex@example.com")
        XCTAssertEqual(planning.calendarTitle, "Alex")
        XCTAssertFalse(planning.declined)
        XCTAssertEqual(planning.meetingEvent.attendees.count, 2)

        let customer = parsed.events[1]
        XCTAssertTrue(customer.declined)
        XCTAssertEqual(customer.link?.host, "us02web.zoom.us", "falls back to the link in the description")

        XCTAssertEqual(parsed.events[2].link?.absoluteString, "https://meet.google.com/old-link-xyz")
        XCTAssertEqual(parsed.events[2].id, "e3", "no iCalUID: Google's own id")
        XCTAssertTrue(parsed.events[3].isAllDay)
        XCTAssertNil(parsed.events[3].link)
    }

    func testEventsURL() throws {
        let url = GoogleCalendarAPI.eventsURL(
            calendarID: "en.usa#holiday@group.v.calendar.google.com",
            from: Date(timeIntervalSince1970: 0), to: Date(timeIntervalSince1970: 86_400), pageToken: "p2")
        XCTAssertTrue(GoogleHTTP.isAllowed(url))
        XCTAssertTrue(url.absoluteString.contains("/calendars/en.usa%23holiday%40group.v.calendar.google.com/events"))
        let q = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(q.first { $0.name == "singleEvents" }?.value, "true")
        XCTAssertEqual(q.first { $0.name == "pageToken" }?.value, "p2")
        XCTAssertEqual(q.first { $0.name == "timeMin" }?.value, "1970-01-01T00:00:00Z")
    }

    // MARK: - Merging sources

    private func event(_ id: String, uid: String?, source: String, start: Double = 0, link: Bool = false,
                       declined: Bool = false) -> CalendarEvent {
        CalendarEvent(
            id: id, title: id, start: Date(timeIntervalSince1970: start), end: Date(timeIntervalSince1970: start + 1800),
            isAllDay: false, calendarID: "c", calendarTitle: "C", organizer: nil, attendees: [], declined: declined,
            url: nil, location: nil, notes: nil,
            conferenceURL: link ? URL(string: "https://meet.google.com/abc-defg-hij") : nil, iCalUID: uid, source: source)
    }

    func testMergeKeepsOneCopyOfEachEvent() {
        let merged = CalendarMerge.merge([
            [event("g-work", uid: "ABC@google.com", source: "google:work@x.com", link: true),
             event("g-series-1", uid: "S@google.com", source: "google:work@x.com", start: 0),
             event("g-series-2", uid: "S@google.com", source: "google:work@x.com", start: 86_400)],
            [event("g-personal", uid: "abc@google.com", source: "google:me@gmail.com", declined: true)],
            [event("mac-copy", uid: "ABC@google.com", source: "mac"),
             event("mac-only", uid: nil, source: "mac", start: 100),
             event("mac-only-2", uid: nil, source: "mac", start: 100)],
        ])
        XCTAssertEqual(merged.map(\.id).sorted(), ["g-series-1", "g-series-2", "g-work", "mac-only", "mac-only-2"])
        let kept = merged.first { $0.id == "g-work" }!
        XCTAssertNotNil(kept.conferenceURL, "the copy with the call link wins")
        XCTAssertTrue(kept.declined, "declined in one account means declined")
    }

    func testMergePrefersGoogleOverTheMacCopy() {
        let merged = CalendarMerge.merge([
            [event("mac", uid: "U", source: "mac")],
            [event("google", uid: "U", source: "google:a@x.com")],
        ])
        XCTAssertEqual(merged.map(\.id), ["google"])
    }
}

private extension Result {
    var failure: Failure? {
        if case .failure(let e) = self { return e }
        return nil
    }
}
