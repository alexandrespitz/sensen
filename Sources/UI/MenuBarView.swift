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

        Button("Open Dashboard…") {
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
}
