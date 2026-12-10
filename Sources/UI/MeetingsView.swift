import AppKit
import SwiftUI

/// The Meetings section: a list of recorded meetings and the selected one's
/// transcript. Read through MeetingReader, the same code the `sensen` tool and
/// MCP server use, so the window shows exactly what those tools see.
struct MeetingsView: View {

    @ObservedObject var coordinator: AppCoordinator
    @State private var meetings: [MeetingReader.Meeting] = []

    var body: some View {
        VStack(spacing: 0) {
            if coordinator.meetingsSupported {
                MeetingStartBar(coordinator: coordinator)
                Divider()
            }
            browser
        }
        .onAppear(perform: reload)
        .onChange(of: coordinator.meetingsVersion) { _, _ in reload() }
    }

    private var browser: some View {
        HStack(spacing: 0) {
            List(selection: $coordinator.selectedMeetingID) {
                ForEach(meetings, id: \.id) { meeting in
                    MeetingRow(meeting: meeting).tag(meeting.id)
                }
            }
            .listStyle(.inset)
            .frame(width: 270)
            .overlay {
                if meetings.isEmpty {
                    Text(coordinator.meetingsSupported
                         ? "No meetings yet.\nClick Start Meeting above."
                         : "Meetings need macOS 14.2 or later.")
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                        .padding()
                }
            }

            Divider()

            Group {
                if let id = coordinator.selectedMeetingID, let meeting = meetings.first(where: { $0.id == id }) {
                    MeetingDetailView(coordinator: coordinator, meeting: meeting)
                        .id(meeting.id)
                } else {
                    Text(meetings.isEmpty ? "" : "Select a meeting")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func reload() {
        meetings = MeetingReader(root: AppPaths.root).list()
        if coordinator.selectedMeetingID == nil { coordinator.selectedMeetingID = meetings.first?.id }
    }
}

/// Top of the Meetings page: start or stop a recording, and today's next meetings.
private struct MeetingStartBar: View {

    @ObservedObject var coordinator: AppCoordinator

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Button { coordinator.toggleMeeting() } label: {
                    Label(title, systemImage: coordinator.isInMeeting ? "stop.fill" : "record.circle")
                        .lineLimit(1)
                        .monospacedDigit()
                }
                .buttonStyle(.borderedProminent)
                .tint(coordinator.isInMeeting ? .red : .accentColor)
                .controlSize(.large)
                .disabled(!coordinator.canToggleMeeting)
                .help("⇧⌘M")

                if !coordinator.isInMeeting, let event = coordinator.attachableEvent, event.link != nil {
                    Button("Join & Record") { coordinator.joinAndRecord(event) }
                        .controlSize(.large)
                        .disabled(!coordinator.canToggleMeeting)
                }
                Spacer(minLength: 0)
            }
            if !coordinator.permissions.microphone.isGranted, UIPreview.section == nil {
                note("Sensen needs the microphone to record. Allow it in Settings.", button: "Open Settings")
            }
            if coordinator.notificationsBlocked, coordinator.offerToRecordCalls {
                note("Notifications are off, so Sensen can't offer to record your calls.", button: "Turn On…",
                     action: coordinator.openNotificationSettings)
            }
            upcoming
        }
        .onAppear(perform: coordinator.checkNotifications)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            coordinator.checkNotifications()
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var title: String {
        if coordinator.isInMeeting { return "Stop Meeting  \(AppCoordinator.clock(coordinator.meetingElapsed))" }
        return coordinator.attachableEvent.map { "Start: \($0.title)" } ?? "Start Meeting"
    }

    @ViewBuilder private var upcoming: some View {
        if !coordinator.hasCalendarSource {
            note("Connect a calendar to see today's meetings here.", button: "Connect a Calendar…")
        } else if coordinator.todayEvents.isEmpty {
            note("No more meetings today on your connected calendars. Missing one? Add the account it's on.",
                 button: "Calendars…")
        } else {
            VStack(alignment: .leading, spacing: 6) {
                Text("Upcoming").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                ForEach(Array(coordinator.todayEvents.enumerated()), id: \.offset) { _, event in
                    HStack(spacing: 10) {
                        Text(Self.when(event))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(width: 76, alignment: .leading)
                        Text(event.title).lineLimit(1)
                        Spacer(minLength: 8)
                        Button(event.link == nil ? "Record" : "Join & Record") { coordinator.joinAndRecord(event) }
                            .controlSize(.small)
                            .disabled(coordinator.isInMeeting || !coordinator.canToggleMeeting)
                    }
                    .font(.system(size: 12))
                }
            }
        }
    }

    private func note(_ text: String, button: String, action: (() -> Void)? = nil) -> some View {
        HStack(spacing: 8) {
            Text(text).lineLimit(1).foregroundStyle(.secondary)
            Button(button) { action?() ?? coordinator.showSettings() }.buttonStyle(.link)
        }
        .font(.system(size: 12))
    }

    private static func when(_ event: CalendarEvent) -> String {
        event.start <= Date() ? "Now" : event.start.formatted(date: .omitted, time: .shortened)
    }
}

private struct MeetingRow: View {
    let meeting: MeetingReader.Meeting

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(meeting.title).font(.system(size: 13, weight: .medium)).lineLimit(1)
            HStack(spacing: 6) {
                Text(meeting.start, format: .dateTime.month(.abbreviated).day().hour().minute())
                Text("·")
                Text(MeetingReader.duration(meeting.durationSeconds))
                Spacer()
                StatusBadge(status: meeting.transcriptStatus)
            }
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 3)
    }
}

struct StatusBadge: View {
    let status: String

    private var look: (label: String, color: Color) {
        switch status {
        case "done": return ("Transcribed", .green)
        case "pending": return ("Transcribing…", .orange)
        case "failed": return ("Failed", .red)
        default: return ("Waiting", .secondary)
        }
    }

    var body: some View {
        Text(look.label)
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(look.color)
    }
}

/// One meeting: header, transcript, and the few actions there are.
struct MeetingDetailView: View {

    @ObservedObject var coordinator: AppCoordinator
    let meeting: MeetingReader.Meeting
    @State private var segments: [MeetingReader.Segment] = []
    @State private var copied = false

    private var reader: MeetingReader { MeetingReader(root: AppPaths.root) }
    private var folder: URL { AppPaths.meetings.appendingPathComponent(meeting.id, isDirectory: true) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header.padding(20)
            Divider()
            speakerCards
            transcript
        }
        .onAppear(perform: load)
        .onChange(of: coordinator.meetingsVersion) { _, _ in load() }
    }

    private func load() {
        segments = (try? reader.segments(id: meeting.id)) ?? []
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(meeting.title).font(.system(size: 18, weight: .semibold)).textSelection(.enabled)
            HStack(spacing: 6) {
                Text(meeting.start, format: .dateTime.weekday(.wide).month(.wide).day().year().hour().minute())
                Text("·")
                Text(MeetingReader.duration(meeting.durationSeconds))
                if let calendar = meeting.event?.calendar, !calendar.isEmpty {
                    Text("·")
                    Text(calendar)
                }
            }
            .font(.system(size: 12))
            .foregroundStyle(.secondary)

            if let attendees = meeting.event?.attendees, !attendees.isEmpty {
                Text(attendees.map { $0.name ?? $0.email ?? "?" }.joined(separator: ", "))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .textSelection(.enabled)
            }

            HStack(spacing: 10) {
                Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([folder]) }
                Button(copied ? "Copied" : "Copy Transcript") { copyTranscript() }
                    .disabled(!meeting.hasTranscript)
                Spacer()
                if meeting.hasAudio {
                    Toggle("Keep audio", isOn: Binding(
                        get: { meeting.keepAudio },
                        set: { coordinator.setKeepAudio($0, meetingID: meeting.id) }))
                        .toggleStyle(.checkbox)
                        .help("Pinned meetings keep their audio past the retention limit.")
                } else {
                    Text("Audio deleted").font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }
            .controlSize(.small)
            .padding(.top, 4)
        }
    }

    /// "Who is this?" cards and the voices already known.
    @ViewBuilder private var speakerCards: some View {
        SpeakerCardsView(coordinator: coordinator, meetingID: meeting.id, attendees: meeting.event?.attendees ?? [])
    }

    @ViewBuilder private var transcript: some View {
        if segments.isEmpty {
            VStack {
                Text(emptyMessage).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(segments.enumerated()), id: \.offset) { _, segment in
                        SegmentRow(segment: segment)
                    }
                }
                .padding(20)
                .textSelection(.enabled)
            }
        }
    }

    private var emptyMessage: String {
        switch meeting.transcriptStatus {
        case "pending": return "Transcribing…"
        case "failed": return "Transcription failed: \(meeting.transcriptError ?? "unknown error")"
        default: return meeting.hasTranscript ? "Nothing was said." : "Waiting to be transcribed."
        }
    }

    private func copyTranscript() {
        guard let text = try? reader.markdown(id: meeting.id) else { return }
        coordinator.copyToClipboard(text)
        copied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copied = false }
    }
}

private struct SegmentRow: View {
    let segment: MeetingReader.Segment

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(MeetingReader.timestamp(segment.start))
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.tertiary)
            VStack(alignment: .leading, spacing: 2) {
                Text(MeetingReader.label(segment))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(segment.channel == "me" ? Color.accentColor : Color.secondary)
                Text(segment.text).font(.system(size: 13))
            }
        }
    }
}
