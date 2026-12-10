import Foundation

/// The calendar side of meetings, kept free of EventKit so it can be tested:
/// the event a recording belongs to, finding its video-call link, and
/// choosing which event the menu bar offers. Services/CalendarService.swift
/// turns EKEvents into `CalendarEvent`s.

/// A person on a calendar invite.
struct MeetingPerson: Codable, Equatable, Hashable {
    var name: String?
    var email: String?

    /// What to call them: the name, else the part of the email before "@".
    var displayName: String {
        if let name, !name.trimmingCharacters(in: .whitespaces).isEmpty { return name }
        if let email { return String(email.split(separator: "@").first ?? Substring(email)) }
        return "Unknown"
    }
}

/// The calendar event a meeting was recorded for, as saved in meta.json.
struct MeetingEvent: Codable, Equatable {
    var title: String
    /// EventKit's calendarItemExternalIdentifier when there is one (stable
    /// across devices), else its local event id.
    var calendarEventID: String
    var calendar: String?
    var start: Date?
    var end: Date?
    var organizer: MeetingPerson?
    var attendees: [MeetingPerson]
    var link: URL?

    enum CodingKeys: String, CodingKey {
        case title
        case calendarEventID = "calendar_event_id"
        case calendar, start, end, organizer, attendees, link
    }
}

/// One event as the calendar reports it.
struct CalendarEvent: Equatable, Identifiable {
    var id: String
    var title: String
    var start: Date
    var end: Date
    var isAllDay: Bool
    var calendarID: String
    var calendarTitle: String
    var organizer: MeetingPerson?
    var attendees: [MeetingPerson]
    /// True when the current user declined it.
    var declined: Bool
    var url: URL?
    var location: String?
    var notes: String?
    /// The call link the calendar itself provides (Google's conferenceData),
    /// trusted ahead of anything parsed from the text.
    var conferenceURL: URL? = nil
    /// The iCalendar UID, the same in every app that shows this event: how an
    /// event seen through both Google and this Mac's calendars is recognised.
    var iCalUID: String? = nil
    /// Where it came from: "google:<email>" or "mac".
    var source: String = "mac"

    var link: URL? { conferenceURL ?? MeetingLink.find(url: url, location: location, notes: notes) }

    var meetingEvent: MeetingEvent {
        MeetingEvent(
            title: title, calendarEventID: id, calendar: calendarTitle, start: start, end: end,
            organizer: organizer, attendees: attendees, link: link)
    }
}

/// Finds the video-call link in an event: Zoom, Google Meet, Microsoft Teams
/// or Webex. Looks at the URL field, then the location, then the notes.
enum MeetingLink {

    enum Service: String {
        case zoom = "Zoom", meet = "Google Meet", teams = "Microsoft Teams", webex = "Webex"
    }

    static func find(url: URL?, location: String?, notes: String?) -> URL? {
        if let url, let call = callLink(url) { return call }
        for text in [location, notes].compactMap({ $0 }) {
            if let found = links(in: text).lazy.compactMap(callLink).first { return found }
        }
        return nil
    }

    /// The call a link leads to: the link itself, or the one inside Google's
    /// redirect (`google.com/url?q=…`). Always https: a location typed as
    /// "meet.google.com/abc-defg-hij" is detected as plain http.
    private static func callLink(_ url: URL) -> URL? {
        var url = url
        if let host = url.host?.lowercased(), host == "google.com" || host == "www.google.com", url.path == "/url",
           let target = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .first(where: { $0.name == "q" || $0.name == "url" })?.value.flatMap(URL.init(string:)) {
            url = target
        }
        guard service(of: url) != nil else { return nil }
        guard url.scheme?.lowercased() == "http",
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        parts.scheme = "https"
        return parts.url ?? url
    }

    /// Which service a URL joins, or nil if it isn't a meeting link.
    static func service(of url: URL) -> Service? {
        guard let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased() else { return nil }
        let path = url.path.lowercased()
        if scheme == "zoommtg" || scheme == "zoomus" { return .zoom }
        guard scheme == "https" || scheme == "http" else { return nil }
        func on(_ domain: String) -> Bool { host == domain || host.hasSuffix("." + domain) }
        if on("zoom.us") || on("zoomgov.com") {
            return path.hasPrefix("/j/") || path.hasPrefix("/my/") || path.hasPrefix("/w/") || path.hasPrefix("/s/")
                || path.contains("/wc/join/") ? .zoom : nil
        }
        if host == "meet.google.com" {
            // A meeting code like abc-defg-hij, or a lookup link.
            return path.count > 1 && !path.hasPrefix("/_meet") ? .meet : nil
        }
        if host == "g.co" { return path.hasPrefix("/meet/") && path.count > 6 ? .meet : nil }
        if on("teams.microsoft.com") || on("teams.live.com") {
            return path.contains("meetup-join") || path.hasPrefix("/meet/") || path.hasPrefix("/l/meet") ? .teams : nil
        }
        if on("webex.com") {
            return path.hasPrefix("/meet/") || path.contains("j.php") || path.contains("/wbxmjs/") ? .webex : nil
        }
        return nil
    }

    /// Every http(s) link in a piece of text, in order.
    static func links(in text: String) -> [URL] {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else {
            return []
        }
        // "Link:meet.google.com/…" reads as one odd word without the space.
        let text = text.replacingOccurrences(of: #":(?=[A-Za-z])"#, with: ": ", options: .regularExpression)
        let range = NSRange(text.startIndex..., in: text)
        return detector.matches(in: text, range: range).compactMap { $0.url }
    }
}

/// Picks the event the menu bar offers to join and record.
enum EventPicker {

    /// How early an event shows up, and how long after its start it still
    /// counts as "the meeting you're joining".
    static let lookAhead: TimeInterval = 60 * 60
    static let lookBehind: TimeInterval = 10 * 60

    /// Timed events (not all-day, not declined, not over) that start within
    /// the next hour or started in the last 10 minutes, plus events already
    /// under way. Best first: those starting in the window, nearest start,
    /// then those with a call link.
    static func candidates(_ events: [CalendarEvent], now: Date) -> [CalendarEvent] {
        events
            .filter { !$0.isAllDay && !$0.declined && $0.end > now && $0.start <= now + lookAhead }
            .sorted { a, b in
                let ka = key(a, now: now), kb = key(b, now: now)
                return ka.lexicographicallyPrecedes(kb)
            }
    }

    /// The meeting on now or about to start (within `lookBehind`), else the
    /// next one in the hour. A meeting you are in is never hidden by the
    /// next one on the calendar.
    static func pick(_ events: [CalendarEvent], now: Date) -> CalendarEvent? {
        current(events, now: now) ?? candidates(events, now: now).first
    }

    /// The event a recording or a call started now belongs to.
    static func current(_ events: [CalendarEvent], now: Date) -> CalendarEvent? {
        candidates(events, now: now).first { $0.start <= now + lookBehind }
    }

    /// Today's meetings still on or to come, in order, for the window.
    static func today(_ events: [CalendarEvent], now: Date, calendar: Calendar = .current, limit: Int = 3) -> [CalendarEvent] {
        Array(events
            .filter {
                !$0.isAllDay && !$0.declined && $0.end > now
                    && ($0.start <= now || calendar.isDate($0.start, inSameDayAs: now))
            }
            .sorted { ($0.start, $0.end) < ($1.start, $1.end) }
            .prefix(limit))
    }

    private static func key(_ e: CalendarEvent, now: Date) -> [Double] {
        let offset = e.start.timeIntervalSince(now)
        let inWindow = offset >= -lookBehind && offset <= lookAhead
        return [inWindow ? 0 : 1, abs(offset), e.link == nil ? 1 : 0, e.end.timeIntervalSince1970]
    }
}

/// Events from several sources (Google accounts, this Mac's calendars) as one
/// list: an event that shows up twice, because two accounts are invited or
/// Google is also added to the Mac, is kept once.
enum CalendarMerge {

    static func merge(_ lists: [[CalendarEvent]]) -> [CalendarEvent] {
        var byKey: [String: CalendarEvent] = [:]
        var order: [String] = []
        for event in lists.flatMap({ $0 }) {
            let key = dedupKey(event)
            if let existing = byKey[key] {
                byKey[key] = preferred(existing, event)
            } else {
                byKey[key] = event
                order.append(key)
            }
        }
        return order.compactMap { byKey[$0] }.sorted { $0.start < $1.start }
    }

    /// The iCalUID plus the start time: a recurring series shares one UID
    /// across all its occurrences.
    static func dedupKey(_ event: CalendarEvent) -> String {
        guard let uid = event.iCalUID?.lowercased(), !uid.isEmpty else { return "id:\(event.source):\(event.id)" }
        return "uid:\(uid)@\(Int(event.start.timeIntervalSince1970))"
    }

    /// Google's copy carries the call link and attendee answers; between two
    /// copies, keep the one that knows more, and a decline anywhere wins.
    private static func preferred(_ a: CalendarEvent, _ b: CalendarEvent) -> CalendarEvent {
        func score(_ e: CalendarEvent) -> Int {
            (e.conferenceURL != nil ? 4 : 0) + (e.source.hasPrefix("google:") ? 2 : 0) + (e.attendees.isEmpty ? 0 : 1)
        }
        var winner = score(b) > score(a) ? b : a
        winner.declined = a.declined || b.declined
        return winner
    }
}
