import XCTest

final class CalendarMeetingTests: XCTestCase {

    // MARK: - Links

    private func service(_ string: String) -> MeetingLink.Service? {
        MeetingLink.service(of: URL(string: string)!)
    }

    func testRecognizesCallLinks() {
        XCTAssertEqual(service("https://us02web.zoom.us/j/81234567890?pwd=abc"), .zoom)
        XCTAssertEqual(service("https://zoom.us/j/81234567890"), .zoom)
        XCTAssertEqual(service("https://acme.zoom.us/my/dana"), .zoom)
        XCTAssertEqual(service("zoommtg://zoom.us/join?confno=123"), .zoom)
        XCTAssertEqual(service("https://meet.google.com/abc-defg-hij"), .meet)
        XCTAssertEqual(service("https://teams.microsoft.com/l/meetup-join/19%3ameeting_abc%40thread.v2/0?context=x"), .teams)
        XCTAssertEqual(service("https://teams.live.com/meet/9876543210"), .teams)
        XCTAssertEqual(service("https://acme.webex.com/meet/dana"), .webex)
        XCTAssertEqual(service("https://acme.webex.com/acme/j.php?MTID=m123"), .webex)
    }

    func testIgnoresLookalikes() {
        XCTAssertNil(service("https://zoom.us/pricing"))
        XCTAssertNil(service("https://notzoom.us/j/123"))
        XCTAssertNil(service("https://zoom.us.evil.com/j/123"))
        XCTAssertNil(service("https://meet.google.com/"))
        XCTAssertNil(service("https://teams.microsoft.com/downloads"))
        XCTAssertNil(service("https://www.webex.com/pricing"))
        XCTAssertNil(service("https://docs.google.com/document/d/1"))
        XCTAssertNil(service("ftp://zoom.us/j/1"))
    }

    func testFindChecksURLThenLocationThenNotes() {
        let meet = URL(string: "https://meet.google.com/abc-defg-hij")!
        XCTAssertEqual(MeetingLink.find(url: meet, location: "https://zoom.us/j/1", notes: nil), meet)
        XCTAssertEqual(
            MeetingLink.find(url: URL(string: "https://example.com/agenda"), location: "Room 4 / https://zoom.us/j/555",
                             notes: "https://meet.google.com/xyz-abcd-efg")?.absoluteString,
            "https://zoom.us/j/555")
        let notes = """
            Agenda: https://docs.google.com/document/d/1
            ──────────
            Join Zoom Meeting
            https://us06web.zoom.us/j/84012345678?pwd=Zm9v
            Meeting ID: 840 1234 5678
            """
        XCTAssertEqual(MeetingLink.find(url: nil, location: nil, notes: notes)?.absoluteString,
                       "https://us06web.zoom.us/j/84012345678?pwd=Zm9v")
        XCTAssertNil(MeetingLink.find(url: nil, location: "Café downstairs", notes: "Bring the slides"))
    }

    /// Call links as people write them in an event's location.
    func testFindsALinkInTheLocationHoweverItIsWritten() {
        let meet = "https://meet.google.com/abc-defg-hij"
        for text in [meet, "meet.google.com/abc-defg-hij", "Google Meet: meet.google.com/abc-defg-hij (PIN 123)",
                     "Link:meet.google.com/abc-defg-hij", "<\(meet)>", "School office\n\(meet).",
                     "https://www.google.com/url?q=\(meet)&sa=D"] {
            XCTAssertEqual(MeetingLink.find(url: nil, location: text, notes: nil)?.absoluteString, meet, text)
        }
        func find(_ t: String) -> String? { MeetingLink.find(url: nil, location: t, notes: nil)?.absoluteString }
        XCTAssertEqual(find("us02web.zoom.us/j/123?pwd=x"), "https://us02web.zoom.us/j/123?pwd=x")
        XCTAssertEqual(find("https://us02web.zoom.us/s/123"), "https://us02web.zoom.us/s/123")
        XCTAssertEqual(find("https://g.co/meet/leo"), "https://g.co/meet/leo")
        XCTAssertNil(find("https://www.google.com/url?q=https://example.com"))
        XCTAssertNil(find("Leo's school: meet at the front door"))
    }

    // MARK: - Picking the event

    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func event(_ id: String, startsIn minutes: Double, lasts length: Double = 30,
                       allDay: Bool = false, declined: Bool = false, link: Bool = true) -> CalendarEvent {
        let start = now.addingTimeInterval(minutes * 60)
        return CalendarEvent(
            id: id, title: id, start: start, end: start.addingTimeInterval(length * 60), isAllDay: allDay,
            calendarID: "c", calendarTitle: "Work", organizer: nil, attendees: [], declined: declined,
            url: link ? URL(string: "https://zoom.us/j/\(abs(id.hashValue))") : nil, location: nil, notes: nil)
    }

    func testPicksTheNearestEventInTheWindow() {
        let events = [event("later", startsIn: 45), event("soon", startsIn: 5), event("tomorrow", startsIn: 24 * 60)]
        XCTAssertEqual(EventPicker.pick(events, now: now)?.id, "soon")
        XCTAssertEqual(EventPicker.candidates(events, now: now).map(\.id), ["soon", "later"])
    }

    func testJustStartedBeatsLongRunning() {
        let events = [event("all-afternoon", startsIn: -120, lasts: 240), event("standup", startsIn: -3, lasts: 15)]
        XCTAssertEqual(EventPicker.pick(events, now: now)?.id, "standup")
    }

    /// 20 minutes into a meeting, the next one at the top of the hour must
    /// not take its place.
    func testTheNextMeetingDoesNotHideTheOneUnderWay() {
        let events = [event("on-now", startsIn: -20, lasts: 60), event("next", startsIn: 40)]
        XCTAssertEqual(EventPicker.current(events, now: now)?.id, "on-now")
        XCTAssertEqual(EventPicker.pick(events, now: now)?.id, "on-now")
        XCTAssertNil(EventPicker.current([event("next", startsIn: 11)], now: now))
        XCTAssertEqual(EventPicker.current([event("next", startsIn: 10)], now: now)?.id, "next")
    }

    func testTodayListsTheNextThreeInOrder() {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!   // `now` is 08:00 UTC
        let events = [event("d", startsIn: 300), event("b", startsIn: 60), event("over", startsIn: -60),
                      event("a", startsIn: -5), event("c", startsIn: 200), event("no", startsIn: 30, declined: true),
                      event("all-day", startsIn: -480, lasts: 1440, allDay: true)]
        XCTAssertEqual(EventPicker.today(events, now: now, calendar: utc).map(\.id), ["a", "b", "c"])
        XCTAssertEqual(EventPicker.today([event("tomorrow", startsIn: 17 * 60)], now: now, calendar: utc), [])
    }

    func testAnOngoingMeetingIsStillOffered() {
        XCTAssertEqual(EventPicker.pick([event("late-join", startsIn: -25, lasts: 60)], now: now)?.id, "late-join")
    }

    func testSkipsAllDayDeclinedEndedAndFarAway() {
        let events = [
            event("holiday", startsIn: -600, lasts: 1440, allDay: true),
            event("declined", startsIn: 5, declined: true),
            event("over", startsIn: -60, lasts: 30),
            event("too-far", startsIn: 61),
        ]
        XCTAssertNil(EventPicker.pick(events, now: now))
    }

    func testPrefersTheOneWithALinkWhenTied() {
        let events = [event("room", startsIn: 10, link: false), event("call", startsIn: 10)]
        XCTAssertEqual(EventPicker.pick(events, now: now)?.id, "call")
    }

    func testPersonDisplayName() {
        XCTAssertEqual(MeetingPerson(name: "Dana Lee", email: "d@x.com").displayName, "Dana Lee")
        XCTAssertEqual(MeetingPerson(name: " ", email: "sam.k@x.com").displayName, "sam.k")
        XCTAssertEqual(MeetingPerson(name: nil, email: nil).displayName, "Unknown")
    }

    // MARK: - meta.json

    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("sensen-cal-\(UUID().uuidString)")
        AppPaths.rootOverride = root
        AppPaths.ensure()
    }

    override func tearDownWithError() throws {
        AppPaths.rootOverride = nil
        try? FileManager.default.removeItem(at: root)
    }

    private var sampleEvent: MeetingEvent {
        event("Weekly planning", startsIn: 0).meetingEvent
    }

    func testEventIsSavedAtStartAndKeptAtFinish() throws {
        var ev = sampleEvent
        ev.organizer = MeetingPerson(name: "Dana Lee", email: "dana@example.com")
        ev.attendees = [ev.organizer!, MeetingPerson(name: nil, email: "sam@example.com")]
        let session = try MeetingStore.begin(at: now, event: ev)
        XCTAssertEqual(MeetingStore.readMeta(in: session.folder)?.event, ev)

        let folder = try MeetingStore.finish(session, end: now.addingTimeInterval(90), durationSeconds: 90)
        let meta = try XCTUnwrap(MeetingStore.readMeta(in: folder))
        XCTAssertEqual(meta.event, ev)
        XCTAssertEqual(meta.durationSeconds, 90)

        // The on-disk shape the docs promise, read back by the reader.
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(
            with: Data(contentsOf: folder.appendingPathComponent("meta.json"))) as? [String: Any])
        let event = try XCTUnwrap(json["event"] as? [String: Any])
        XCTAssertEqual(event["title"] as? String, "Weekly planning")
        XCTAssertNotNil(event["calendar_event_id"] as? String)
        XCTAssertEqual((event["attendees"] as? [[String: Any]])?.count, 2)
        XCTAssertEqual((event["organizer"] as? [String: Any])?["email"] as? String, "dana@example.com")

        let listed = try XCTUnwrap(MeetingReader(root: root).list().first)
        XCTAssertEqual(listed.title, "Weekly planning")
        XCTAssertEqual(listed.event?.attendees?.map(\.email), ["dana@example.com", "sam@example.com"])
        XCTAssertEqual(listed.event?.link, ev.link?.absoluteString)
    }

    func testMeetingWithoutAnEventHasNoEventKey() throws {
        let session = try MeetingStore.begin(at: now)
        let folder = try MeetingStore.finish(session, end: now.addingTimeInterval(5), durationSeconds: 5)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(
            with: Data(contentsOf: folder.appendingPathComponent("meta.json"))) as? [String: Any])
        XCTAssertNil(json["event"])
        XCTAssertNil(json["keep_audio"])
    }

    func testKeepAudioPinRoundTrips() throws {
        let session = try MeetingStore.begin(at: now)
        let folder = try MeetingStore.finish(session, end: now.addingTimeInterval(5), durationSeconds: 5)
        XCTAssertTrue(MeetingStore.setKeepAudio(true, in: folder))
        XCTAssertEqual(MeetingStore.readMeta(in: folder)?.keepAudio, true)
        XCTAssertEqual(MeetingReader(root: root).list().first?.keepAudio, true)
        XCTAssertTrue(MeetingStore.setKeepAudio(false, in: folder))
        XCTAssertNil(MeetingStore.readMeta(in: folder)?.keepAudio)
    }
}
