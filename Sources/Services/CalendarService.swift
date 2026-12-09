import EventKit
import Foundation

/// Reads the Mac's calendars through EventKit: every account added in System
/// Settings › Internet Accounts (Google, iCloud, Exchange…), with no sign-in of
/// Sensen's own. Read-only; Sensen never creates or edits events.
///
/// Access is requested only when the user turns on "Use my calendar" or first
/// clicks the calendar row in the menu, never at launch.
final class CalendarService {

    struct CalendarInfo: Identifiable, Equatable {
        var id: String
        var title: String
        var source: String
    }

    enum Access: Equatable {
        case notDetermined, granted, denied
    }

    private let store = EKEventStore()
    private var changeObserver: NSObjectProtocol?

    /// Called on the main queue when calendars or events change.
    var onChange: (() -> Void)? {
        didSet {
            if let changeObserver { NotificationCenter.default.removeObserver(changeObserver) }
            changeObserver = NotificationCenter.default.addObserver(
                forName: .EKEventStoreChanged, object: store, queue: .main
            ) { [weak self] _ in self?.onChange?() }
        }
    }

    var access: Access {
        switch EKEventStore.authorizationStatus(for: .event) {
        case .notDetermined: return .notDetermined
        case .fullAccess: return .granted
        default: return .denied  // denied, restricted, or write-only
        }
    }

    /// Shows the system prompt the first time; afterwards returns the answer.
    func requestAccess() async -> Bool {
        if access == .granted { return true }
        do {
            let granted = try await store.requestFullAccessToEvents()
            if granted { store.refreshSourcesIfNecessary() }
            return granted
        } catch {
            Log.error("Calendar access request failed: \(error.localizedDescription)")
            return false
        }
    }

    func calendars() -> [CalendarInfo] {
        guard access == .granted else { return [] }
        return store.calendars(for: .event)
            .map { CalendarInfo(id: $0.calendarIdentifier, title: $0.title, source: $0.source.title) }
            .sorted { ($0.source, $0.title) < ($1.source, $1.title) }
    }

    /// Events overlapping [from, to] on every calendar not in `excluded`.
    func events(from: Date, to: Date, excluding excluded: Set<String>) -> [CalendarEvent] {
        guard access == .granted else { return [] }
        let calendars = store.calendars(for: .event).filter { !excluded.contains($0.calendarIdentifier) }
        guard !calendars.isEmpty else { return [] }
        let predicate = store.predicateForEvents(withStart: from, end: to, calendars: calendars)
        return store.events(matching: predicate).map(Self.convert)
    }

    private static func convert(_ e: EKEvent) -> CalendarEvent {
        let attendees = (e.attendees ?? [])
            .filter { $0.participantType != .room && $0.participantType != .resource }
            .map(person)
        let declined = (e.attendees ?? []).contains { $0.isCurrentUser && $0.participantStatus == .declined }
        let id = e.calendarItemExternalIdentifier.flatMap { $0.isEmpty ? nil : $0 }
            ?? e.eventIdentifier ?? e.calendarItemIdentifier
        return CalendarEvent(
            id: id, title: e.title?.isEmpty == false ? e.title! : "Untitled event",
            start: e.startDate, end: e.endDate, isAllDay: e.isAllDay,
            calendarID: e.calendar?.calendarIdentifier ?? "", calendarTitle: e.calendar?.title ?? "",
            organizer: e.organizer.map(person), attendees: attendees, declined: declined,
            url: e.url, location: e.location, notes: e.notes,
            iCalUID: e.calendarItemExternalIdentifier.flatMap { $0.isEmpty ? nil : $0 }, source: "mac")
    }

    /// EKParticipant only exposes an email as a mailto: URL.
    private static func person(_ p: EKParticipant) -> MeetingPerson {
        var email: String?
        if p.url.scheme?.lowercased() == "mailto" {
            email = String(p.url.absoluteString.dropFirst("mailto:".count)).removingPercentEncoding
        }
        return MeetingPerson(name: p.name, email: email)
    }
}
