import XCTest

final class MeetingPageTests: XCTestCase {

    private func segment(_ start: Double, _ end: Double, _ channel: String, _ text: String,
                         speaker: String? = nil, cluster: String? = nil) -> MeetingReader.Segment {
        .init(start: start, end: end, channel: channel, speaker: speaker, text: text, cluster: cluster)
    }

    private func item(title: String = "Planning", status: String = "done", audio: Bool = true,
                      event: MeetingReader.Event? = nil, _ segments: [MeetingReader.Segment] = []) -> MeetingPage.Item {
        .init(meeting: .init(
            id: "2026-12-09_1500", start: Date(timeIntervalSince1970: 1_796_000_000), end: nil, durationSeconds: 208,
            title: title, transcriptStatus: status, transcriptError: nil, hasTranscript: status == "done",
            hasAudio: audio, keepAudio: false, event: event, speakers: []),
              turns: MeetingPage.turns(segments))
    }

    func testOneSpeakersLinesBecomeOneParagraph() {
        let turns = MeetingPage.turns([
            segment(0, 2, "them", "Hello.", speaker: "Dana", cluster: "S1"),
            segment(2.5, 4, "them", "How are you?", speaker: "Dana", cluster: "S1"),
            segment(5, 6, "me", " Good. "),
            segment(7, 8, "them", "   "),
            segment(8, 9, "them", "And me?", cluster: "S2"),
            segment(40, 41, "them", "Anyone?", cluster: "S2"),
        ])
        XCTAssertEqual(turns.map(\.text), ["Hello. How are you?", "Good.", "And me?", "Anyone?"])
        XCTAssertEqual(turns.map(\.speaker), ["Dana", "You", "Speaker 2", "Speaker 2"])
        XCTAssertEqual(turns.map(\.isNamed), [true, true, false, false])
        XCTAssertEqual(turns[0].end, 4)
        XCTAssertEqual(turns.map(\.id), [0, 1, 2, 3])
    }

    func testPeopleAreNamedVoicesThenInvitedWithoutMe() {
        let event = MeetingReader.Event(title: "Call", attendees: [
            .init(name: "Alex Example", email: "alex@example.com"), .init(name: nil, email: "ALEX@work.example"),
            .init(name: "dana", email: nil), .init(name: nil, email: "sam@example.com"),
        ])
        let call = item(event: event, [segment(0, 1, "them", "Hi", speaker: "Dana", cluster: "S1")])
        let mine: Set<String> = ["alex example", "alex@work.example"]
        XCTAssertEqual(MeetingPage.others(call, mine: mine), ["Dana", "sam"])
        XCTAssertTrue(MeetingPage.subtitle(call, mine: mine).hasSuffix(" · Dana, sam, you"))
    }

    func testStates() {
        XCTAssertTrue(item().nothingSaid)
        XCTAssertTrue(MeetingPage.subtitle(item(), mine: []).hasSuffix("nothing was said"))
        XCTAssertFalse(item(status: "pending").nothingSaid)
        XCTAssertTrue(item(status: "none").isPending)
        XCTAssertFalse(item(status: "failed").nothingSaid)
        XCTAssertNil(MeetingPage.title(item(title: "Meeting — December 9, 2026 at 3:00 PM").meeting))
        XCTAssertEqual(MeetingPage.title(item().meeting), "Planning")
        XCTAssertEqual(MeetingPage.fileName(item(title: "A/B: plan").meeting), "2026-12-09 A-B- plan.md")
    }

    func testDaysAndNames() {
        struct Entry: Identifiable { var id: Int; var date: Date }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 9, hour: 0, minute: 30))!
        let entries = [0.2, 1, 2, 25].enumerated().map { Entry(id: $0.offset, date: now - $0.element * 3600) }
        let days = MeetingPage.days(entries, calendar: calendar, date: \.date)
        XCTAssertEqual(days.map { $0.entries.map(\.id) }, [[0], [1, 2], [3]])
        XCTAssertEqual(MeetingPage.dayName(now, now: now, calendar: calendar), "Today")
        XCTAssertEqual(MeetingPage.dayName(days[1].date, now: now, calendar: calendar), "Yesterday")
        XCTAssertEqual(MeetingPage.dayName(days[2].date, now: now, calendar: calendar),
                       days[2].date.formatted(.dateTime.weekday(.wide)))
        let week = calendar.date(byAdding: .day, value: -7, to: now)!
        XCTAssertEqual(MeetingPage.dayName(week, now: now, calendar: calendar), week.formatted(.dateTime.month(.wide).day()))
    }

    func testWords() {
        XCTAssertEqual([6, 180, 208, 3900, 7200].map { MeetingPage.length($0) },
                       ["6 s", "3 min", "3 min 28 s", "1 h 5 min", "2 h"])
        XCTAssertEqual(["Dana Lee", "Ms. Alvarez", "sam", "", "Ana Maria de Souza"].map(MeetingPage.initials),
                       ["DL", "A", "S", "?", "AS"])
        let now = Date()
        XCTAssertEqual(MeetingPage.daysLeft(from: now, days: 30, now: now), 30)
        XCTAssertEqual(MeetingPage.daysLeft(from: now - 29.5 * 86_400, days: 30, now: now), 1)
        XCTAssertEqual(MeetingPage.daysLeft(from: now - 40 * 86_400, days: 30, now: now), 0)
    }

    func testColorsAreStableAndDifferWithinAMeeting() {
        let alone = MeetingPage.colors(["Dana Lee"], of: 6)["Dana Lee"]
        XCTAssertEqual(MeetingPage.colors(["Dana Lee", "Sam"], of: 6)["Dana Lee"], alone)
        let six = MeetingPage.colors(["a", "b", "c", "d", "e", "f"], of: 6)
        XCTAssertEqual(Set(six.values).count, 6)
        XCTAssertEqual(MeetingPage.colors(["a", "b", "c", "d", "e", "f", "g"], of: 6).count, 7)
    }

    func testSearch() {
        let call = item(title: "Café", [segment(0, 1, "them", "The résumé is on the second page.", speaker: "Dana", cluster: "S1")])
        XCTAssertEqual(MeetingPage.search("RESUME", in: [call], mine: []).first?.snippet, "The résumé is on the second page.")
        XCTAssertNotNil(MeetingPage.search("cafe", in: [call], mine: []).first)
        XCTAssertNil(MeetingPage.search("cafe", in: [call], mine: []).first?.snippet)
        XCTAssertNotNil(MeetingPage.search("dana", in: [call], mine: []).first)
        XCTAssertTrue(MeetingPage.search("budget", in: [call], mine: []).isEmpty)
        let long = String(repeating: "word ", count: 20) + "needle" + String(repeating: " tail", count: 30)
        let snippet = MeetingPage.snippet("needle", in: long)!
        XCTAssertTrue(snippet.hasPrefix("…word"))
        XCTAssertLessThan(snippet.count, 100)
    }
}

final class MeetingTitleTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("sensen-title-\(UUID().uuidString)", isDirectory: true)
        AppPaths.rootOverride = root
        AppPaths.ensure()
    }

    override func tearDownWithError() throws {
        AppPaths.rootOverride = nil
        try? FileManager.default.removeItem(at: root)
    }

    func testRenamingWinsEverywhereAndEmptyGoesBack() throws {
        let event = MeetingEvent(title: "Weekly", calendarEventID: "x", attendees: [])
        let folder = try MeetingStore.finish(MeetingStore.begin(event: event), end: Date(), durationSeconds: 5)
        let model = TranscriptModel(name: "m", version: "1", hash: "h")
        try MeetingStore.writeTranscript(
            .init(model: model, transcribedAt: Date(), segments: [.init(start: 0, end: 1, channel: .me, text: "Hi")]),
            title: "Weekly", in: folder)
        func read() throws -> (title: String, heading: Substring?) {
            let reader = MeetingReader(root: root), m = try XCTUnwrap(reader.list().first)
            return (m.title, try reader.markdown(id: m.id).split(separator: "\n").first)
        }
        XCTAssertTrue(MeetingStore.setTitle("  Budget\ntalk ", in: folder))
        XCTAssertEqual(try read().title, "Budget talk")
        XCTAssertEqual(try read().heading, "# Budget talk")
        XCTAssertTrue(MeetingStore.setTitle(" ", in: folder))
        XCTAssertNil(MeetingStore.readMeta(in: folder)?.title)
        XCTAssertEqual(try read().title, "Weekly")
        XCTAssertEqual(try read().heading, "# Weekly")
    }
}
