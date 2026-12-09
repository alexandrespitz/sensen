import SwiftUI

struct MenuBarView: View {

    @ObservedObject var coordinator: AppCoordinator

    var body: some View {
        Text(coordinator.statusLine)

        Divider()

        Button(coordinator.isRecording ? "Stop Dictation" : "Start Dictation") {
            coordinator.toggleDictation()
        }
        .disabled(!coordinator.modelState.isReady || !coordinator.permissions.readyToDictate)

        Toggle("Gaze Mode — look, talk, done", isOn: $coordinator.gazeMode)

        if coordinator.meetingsSupported {
            calendarRow
            Button(coordinator.isInMeeting
                   ? "Stop Meeting (\(AppCoordinator.clock(coordinator.meetingElapsed)))"
                   : "Start Meeting") {
                coordinator.toggleMeeting()
            }
            .disabled(coordinator.meetingBusy || !coordinator.permissions.microphone.isGranted)

            Button("Show Meetings in Finder") {
                coordinator.revealMeetings()
            }
        }

        if !coordinator.pending.isEmpty || !coordinator.quarantined.isEmpty {
            Button("\(coordinator.pending.count + coordinator.quarantined.count) recording(s) need attention…") {
                DashboardWindowController.shared.show()
            }
        }

        if let latest = coordinator.history.first {
            Button("Copy Last Transcript") {
                coordinator.copyToClipboard(latest.text)
            }
        }

        Divider()

        Button("Open Sensen…") {
            DashboardWindowController.shared.show()
        }

        Button(coordinator.checkingForUpdates ? "Checking for Updates…" : "Check for Updates…") {
            coordinator.checkForUpdates()
        }
        .disabled(coordinator.checkingForUpdates)

        Divider()

        Button("Quit Sensen") {
            NSApplication.shared.terminate(nil)
        }
        .keyboardShortcut("q")
    }

    /// The next or current calendar event, with Join & Record. Before the
    /// calendar is connected, one row that asks for access when clicked.
    @ViewBuilder private var calendarRow: some View {
        if !coordinator.useCalendar || coordinator.calendarAccess != .granted {
            Button("Show My Next Meeting…") { coordinator.enableCalendar() }
        } else if let event = coordinator.upcomingEvent {
            Text("\(event.title) · \(Self.when(event))")
            Button(event.link == nil ? "Record This Meeting" : "Join & Record") {
                coordinator.joinAndRecord()
            }
            .disabled(coordinator.isInMeeting || coordinator.meetingBusy
                      || !coordinator.permissions.microphone.isGranted)
        } else {
            Text("No meetings in the next hour")
        }
        Divider()
    }

    private static func when(_ event: CalendarEvent) -> String {
        let now = Date()
        let f = DateFormatter()
        f.timeStyle = .short
        f.dateStyle = .none
        if event.start <= now { return "now, until \(f.string(from: event.end))" }
        let minutes = Int(event.start.timeIntervalSince(now) / 60)
        return minutes < 1 ? "starting now" : "\(f.string(from: event.start)) (in \(minutes) min)"
    }
}
