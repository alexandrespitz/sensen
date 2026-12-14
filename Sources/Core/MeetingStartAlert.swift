import Foundation

/// Which calendar meetings get a "starting now — Join & Record?" notification.
/// Only meetings with a call link (Zoom, Meet, Teams, Webex): a dinner or a
/// focus block on the calendar is not a call. Each meeting is announced once,
/// from a minute before it starts until five minutes after.
enum MeetingStartAlert {

    static let lead: TimeInterval = 60
    static let grace: TimeInterval = 5 * 60

    /// Names one occurrence of an event, the same whichever calendar it came from.
    static func key(_ event: CalendarEvent) -> String {
        "\(event.iCalUID ?? event.id)@\(Int(event.start.timeIntervalSince1970))"
    }

    /// The meetings to announce now, latest start first.
    static func due(_ events: [CalendarEvent], now: Date, announced: Set<String>) -> [CalendarEvent] {
        events
            .filter { event in
                !event.isAllDay && !event.declined && event.link != nil
                    && event.start - lead <= now && now < event.start + grace && now < event.end
                    && !announced.contains(key(event))
            }
            .sorted { $0.start > $1.start }
    }
}
