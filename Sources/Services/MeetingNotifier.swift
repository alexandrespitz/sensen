import Foundation
import UserNotifications

/// Sensen's notifications: "Record <meeting>?" when a call starts, and
/// "Who is this?" when a meeting has a voice Sensen doesn't know. Every action
/// only does something when the user clicks it; nothing starts on its own.
final class MeetingNotifier: NSObject, UNUserNotificationCenterDelegate {

    static let recordCategory = "sensen.record-offer"
    static let recordAction = "sensen.record"
    static let speakerCategory = "sensen.unknown-speaker"
    static let meetingStartCategory = "sensen.meeting-start"
    static let joinAction = "sensen.join-and-record"
    private static let meetingStartID = "sensen.meeting-start"

    /// The user clicked the Record button on a record offer.
    var onRecord: (() -> Void)?
    /// The user clicked Join & Record on a meeting-start notification;
    /// carries the event's MeetingStartAlert key.
    var onJoinAndRecord: ((String) -> Void)?
    /// The user clicked a "Who is this?" notification; carries the meeting id.
    var onOpenMeeting: ((String) -> Void)?

    private var center: UNUserNotificationCenter { .current() }
    private var configured = false

    func configure() {
        guard !configured else { return }
        configured = true
        center.delegate = self
        let record = UNNotificationAction(identifier: Self.recordAction, title: "Record", options: [.foreground])
        let join = UNNotificationAction(identifier: Self.joinAction, title: "Join & Record", options: [.foreground])
        center.setNotificationCategories([
            UNNotificationCategory(identifier: Self.meetingStartCategory, actions: [join], intentIdentifiers: []),
            UNNotificationCategory(identifier: Self.recordCategory, actions: [record], intentIdentifiers: []),
            UNNotificationCategory(identifier: Self.speakerCategory, actions: [], intentIdentifiers: []),
        ])
    }

    /// Asks for permission the first time a notification is needed.
    private func authorized() async -> Bool {
        configure()
        let settings = await center.notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional: return true
        case .notDetermined:
            return (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
        default: return false
        }
    }

    /// True when macOS has been told not to show Sensen's notifications.
    func isBlocked() async -> Bool {
        await center.notificationSettings().authorizationStatus == .denied
    }

    /// `blocked` runs on the main actor when macOS won't show the offer, so
    /// it is never dropped without a trace.
    func offerToRecord(title: String?, app: String?, blocked: @escaping @MainActor () -> Void) {
        Task {
            guard await authorized() else { return await blocked() }
            let content = UNMutableNotificationContent()
            content.title = "Record \(title ?? "this meeting")?"
            content.body = app.map { "\($0) is using the microphone. Sensen won't record unless you say so." }
                ?? "Another app is using the microphone. Sensen won't record unless you say so."
            content.categoryIdentifier = Self.recordCategory
            // One offer at a time: a new one replaces the last, and the call
            // being on makes a "meeting is starting" one out of date.
            withdrawMeetingStart()
            let request = UNNotificationRequest(identifier: "sensen.record-offer", content: content, trigger: nil)
            try? await center.add(request)
        }
    }

    /// "<Meeting> is starting" with a Join & Record button.
    func offerMeetingStart(title: String, key: String, blocked: @escaping @MainActor () -> Void) {
        Task {
            guard await authorized() else { return await blocked() }
            let content = UNMutableNotificationContent()
            content.title = "\(title) is starting"
            content.body = "Join the call and record it with Sensen. Nothing records unless you click Join & Record."
            content.categoryIdentifier = Self.meetingStartCategory
            content.userInfo = ["event": key]
            content.sound = .default
            let request = UNNotificationRequest(identifier: Self.meetingStartID, content: content, trigger: nil)
            try? await center.add(request)
        }
    }

    func withdrawMeetingStart() {
        center.removeDeliveredNotifications(withIdentifiers: [Self.meetingStartID])
    }

    func withdrawRecordOffer() {
        center.removeDeliveredNotifications(withIdentifiers: ["sensen.record-offer"])
    }

    func askWhoIsThis(meetingID: String, meetingTitle: String, unknownCount: Int) {
        Task {
            guard await authorized() else { return }
            let content = UNMutableNotificationContent()
            content.title = unknownCount == 1 ? "Who is this?" : "Who are these \(unknownCount) people?"
            content.body = "\(meetingTitle) has voices Sensen doesn't know yet. Click to name them."
            content.categoryIdentifier = Self.speakerCategory
            content.userInfo = ["meeting": meetingID]
            let request = UNNotificationRequest(
                identifier: "sensen.speakers.\(meetingID)", content: content, trigger: nil)
            try? await center.add(request)
        }
    }

    // MARK: - UNUserNotificationCenterDelegate

    func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        let content = response.notification.request.content
        switch content.categoryIdentifier {
        case Self.recordCategory:
            // Only the explicit Record button records; clicking the banner
            // itself or dismissing it does nothing.
            guard response.actionIdentifier == Self.recordAction else { return }
            await MainActor.run { onRecord?() }
        case Self.meetingStartCategory:
            guard response.actionIdentifier == Self.joinAction,
                  let key = content.userInfo["event"] as? String else { return }
            await MainActor.run { onJoinAndRecord?(key) }
        case Self.speakerCategory:
            if let id = content.userInfo["meeting"] as? String {
                await MainActor.run { onOpenMeeting?(id) }
            }
        default:
            break
        }
    }
}
