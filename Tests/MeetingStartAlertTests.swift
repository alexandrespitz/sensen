import XCTest

final class MeetingStartAlertTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func event(_ id: String, startsIn minutes: Double, lasts length: Double = 30,
                       allDay: Bool = false, declined: Bool = false, link: Bool = true) -> CalendarEvent {
        let start = now.addingTimeInterval(minutes * 60)
        return CalendarEvent(
            id: id, title: id, start: start, end: start.addingTimeInterval(length * 60), isAllDay: allDay,
            calendarID: "c", calendarTitle: "Work", organizer: nil, attendees: [], declined: declined,
            url: link ? URL(string: "https://zoom.us/j/123456789") : nil, location: nil, notes: nil)
    }

    private func due(_ events: [CalendarEvent], announced: Set<String> = []) -> [String] {
        MeetingStartAlert.due(events, now: now, announced: announced).map(\.id)
    }

    func testFromAMinuteBeforeToFiveMinutesAfter() {
        XCTAssertEqual(due([event("a", startsIn: 0.5)]), ["a"])
        XCTAssertEqual(due([event("a", startsIn: 1)]), ["a"])
        XCTAssertEqual(due([event("a", startsIn: -4)]), ["a"])
        XCTAssertEqual(due([event("a", startsIn: 2)]), [])
        XCTAssertEqual(due([event("a", startsIn: -5)]), [])
    }

    func testOnlyCallsWeWouldJoin() {
        XCTAssertEqual(due([event("dinner", startsIn: 0, link: false)]), [])
        XCTAssertEqual(due([event("holiday", startsIn: 0, allDay: true)]), [])
        XCTAssertEqual(due([event("no", startsIn: 0, declined: true)]), [])
        XCTAssertEqual(due([event("short", startsIn: -2, lasts: 1)]), [])
    }

    func testOncePerMeeting() {
        let standup = event("standup", startsIn: 0)
        XCTAssertEqual(due([standup], announced: [MeetingStartAlert.key(standup)]), [])
        // The same series the next day is a new occurrence.
        var tomorrow = standup
        tomorrow.start += 86_400
        XCTAssertNotEqual(MeetingStartAlert.key(standup), MeetingStartAlert.key(tomorrow))
    }

    func testLatestStartFirst() {
        XCTAssertEqual(due([event("early", startsIn: -3), event("now", startsIn: 0)]), ["now", "early"])
    }
}
