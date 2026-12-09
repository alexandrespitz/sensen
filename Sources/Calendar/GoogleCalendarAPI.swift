import Foundation

/// A calendar in a Google account (the main one and any sub-calendars).
struct GoogleCalendarInfo: Codable, Equatable, Identifiable {
    var id: String
    var title: String
    var primary: Bool
    var enabled: Bool
}

/// The Calendar API's JSON, and how it becomes Sensen's `CalendarEvent`.
/// Read-only: Sensen never sends anything but GETs to www.googleapis.com.
enum GoogleCalendarAPI {

    // MARK: - JSON

    struct CalendarList: Decodable {
        struct Item: Decodable {
            var id: String
            var summary: String?
            var summaryOverride: String?
            var primary: Bool?
            var selected: Bool?
            var hidden: Bool?
            var deleted: Bool?
        }
        var items: [Item]?
        var nextPageToken: String?
    }

    struct EventList: Decodable {
        var items: [Event]?
        var nextPageToken: String?
    }

    struct Event: Decodable {
        struct When: Decodable {
            var dateTime: String?
            var date: String?
        }
        struct Person: Decodable {
            var email: String?
            var displayName: String?
            var `self`: Bool?
            var resource: Bool?
            var responseStatus: String?
        }
        struct Conference: Decodable {
            struct EntryPoint: Decodable {
                var entryPointType: String?
                var uri: String?
            }
            var entryPoints: [EntryPoint]?
        }
        var id: String
        var iCalUID: String?
        var status: String?
        var summary: String?
        var description: String?
        var location: String?
        var start: When?
        var end: When?
        var organizer: Person?
        var attendees: [Person]?
        var conferenceData: Conference?
        var hangoutLink: String?
    }

    // MARK: - Mapping

    static func calendars(from data: Data, previous: [GoogleCalendarInfo]) throws -> (list: [GoogleCalendarInfo], next: String?) {
        let list = try JSONDecoder().decode(CalendarList.self, from: data)
        let known = Dictionary(uniqueKeysWithValues: previous.map { ($0.id, $0) })
        let items = (list.items ?? []).filter { $0.deleted != true }
        return (items.map { item in
            // A calendar keeps the user's choice; a new one starts as it is
            // shown in Google Calendar (ticked there → ticked here).
            let enabled = known[item.id]?.enabled ?? ((item.selected ?? false) || (item.primary ?? false))
            return GoogleCalendarInfo(
                id: item.id, title: item.summaryOverride ?? item.summary ?? item.id,
                primary: item.primary ?? false, enabled: enabled && item.hidden != true)
        }, list.nextPageToken)
    }

    static func events(from data: Data, calendar: GoogleCalendarInfo, accountEmail: String) throws
        -> (events: [CalendarEvent], next: String?)
    {
        let list = try JSONDecoder().decode(EventList.self, from: data)
        let events = (list.items ?? []).compactMap { convert($0, calendar: calendar, accountEmail: accountEmail) }
        return (events, list.nextPageToken)
    }

    static func convert(_ e: Event, calendar: GoogleCalendarInfo, accountEmail: String) -> CalendarEvent? {
        guard e.status != "cancelled",
              let start = e.start.flatMap(date), let end = e.end.flatMap(date)
        else { return nil }
        let people = (e.attendees ?? []).filter { $0.resource != true }
        let declined = (e.attendees ?? []).contains { $0.`self` == true && $0.responseStatus == "declined" }
        return CalendarEvent(
            id: e.iCalUID ?? e.id,
            title: (e.summary?.isEmpty == false ? e.summary! : "Untitled event"),
            start: start, end: end, isAllDay: e.start?.date != nil,
            calendarID: "google:\(accountEmail):\(calendar.id)", calendarTitle: calendar.title,
            organizer: e.organizer.map(person), attendees: people.map(person), declined: declined,
            url: nil, location: e.location, notes: e.description,
            conferenceURL: conferenceLink(e), iCalUID: e.iCalUID, source: "google:\(accountEmail)")
    }

    /// The video entry point Google attached (Meet, or Zoom/Teams through
    /// their add-ons), else the classic Meet link.
    static func conferenceLink(_ e: Event) -> URL? {
        let video = e.conferenceData?.entryPoints?.first { $0.entryPointType == "video" }?.uri
        for candidate in [video, e.hangoutLink].compactMap({ $0 }) {
            if let url = URL(string: candidate), url.scheme == "https" || url.scheme == "http" { return url }
        }
        return nil
    }

    private static func person(_ p: Event.Person) -> MeetingPerson {
        MeetingPerson(name: p.displayName, email: p.email)
    }

    private static func date(_ w: Event.When) -> Date? {
        if let t = w.dateTime {
            return rfc3339Fractional.date(from: t) ?? rfc3339.date(from: t)
        }
        if let d = w.date { return allDay.date(from: d) }
        return nil
    }

    private static let rfc3339: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private static let rfc3339Fractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    /// An all-day date is a day in the user's own time zone.
    private static let allDay: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        f.timeZone = .current
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    // MARK: - Requests

    static func calendarListURL(pageToken: String?) -> URL {
        var c = URLComponents(string: "https://www.googleapis.com/calendar/v3/users/me/calendarList")!
        c.queryItems = [
            URLQueryItem(name: "maxResults", value: "250"),
            URLQueryItem(name: "fields", value: "items(id,summary,summaryOverride,primary,selected,hidden,deleted),nextPageToken"),
        ] + (pageToken.map { [URLQueryItem(name: "pageToken", value: $0)] } ?? [])
        return c.url!
    }

    static func eventsURL(calendarID: String, from: Date, to: Date, pageToken: String?) -> URL {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/@#?")
        let id = calendarID.addingPercentEncoding(withAllowedCharacters: allowed) ?? calendarID
        var c = URLComponents(string: "https://www.googleapis.com/calendar/v3/calendars/\(id)/events")!
        let f = ISO8601DateFormatter()
        c.queryItems = [
            URLQueryItem(name: "timeMin", value: f.string(from: from)),
            URLQueryItem(name: "timeMax", value: f.string(from: to)),
            URLQueryItem(name: "singleEvents", value: "true"),
            URLQueryItem(name: "orderBy", value: "startTime"),
            URLQueryItem(name: "maxResults", value: "250"),
            URLQueryItem(name: "fields", value: "items(id,iCalUID,status,summary,description,location,start,end,"
                + "organizer(email,displayName,self),attendees(email,displayName,self,resource,responseStatus),"
                + "conferenceData(entryPoints(entryPointType,uri)),hangoutLink),nextPageToken"),
        ] + (pageToken.map { [URLQueryItem(name: "pageToken", value: $0)] } ?? [])
        // URLComponents leaves "+" alone in a query; in a time offset it must be %2B.
        c.percentEncodedQuery = c.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return c.url!
    }
}
