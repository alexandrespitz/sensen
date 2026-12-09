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

    var link: URL? { MeetingLink.find(url: url, location: location, notes: notes) }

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
        if let url, service(of: url) != nil { return url }
        for text in [location, notes].compactMap({ $0 }) {
            if let found = links(in: text).first(where: { service(of: $0) != nil }) { return found }
        }
        return nil
    }

    /// Which service a URL joins, or nil if it isn't a meeting link.
    static func service(of url: URL) -> Service? {
        guard let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased() else { return nil }
        let path = url.path.lowercased()
        if scheme == "zoommtg" || scheme == "zoomus" { return .zoom }
        guard scheme == "https" || scheme == "http" else { return nil }
        func on(_ domain: String) -> Bool { host == domain || host.hasSuffix("." + domain) }
        if on("zoom.us") || on("zoomgov.com") {
            return path.hasPrefix("/j/") || path.hasPrefix("/my/") || path.hasPrefix("/w/")
                || path.contains("/wc/join/") ? .zoom : nil
        }
        if host == "meet.google.com" {
            // A meeting code like abc-defg-hij, or a lookup link.
            return path.count > 1 && !path.hasPrefix("/_meet") ? .meet : nil
        }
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

    static func pick(_ events: [CalendarEvent], now: Date) -> CalendarEvent? {
        candidates(events, now: now).first
    }

    private static func key(_ e: CalendarEvent, now: Date) -> [Double] {
        let offset = e.start.timeIntervalSince(now)
        let inWindow = offset >= -lookBehind && offset <= lookAhead
        return [inWindow ? 0 : 1, abs(offset), e.link == nil ? 1 : 0, e.end.timeIntervalSince1970]
    }
}
