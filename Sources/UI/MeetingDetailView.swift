import AppKit
import SwiftUI

/// One meeting, as a document: what it was, who was there, what was said, and
/// the recording underneath.
struct MeetingDetailView: View {

    @ObservedObject var coordinator: AppCoordinator
    let item: MeetingPage.Item
    /// What's typed in the search field, marked in the transcript.
    var find = ""

    @State private var player = RecordingPlayer()
    @State private var title = ""
    @State private var copied = false
    @State private var deleting = false
    @State private var naming: Int?
    @State private var editingTitle = false
    @FocusState private var titleFocused: Bool

    private var meeting: MeetingReader.Meeting { item.meeting }
    private var folder: URL { coordinator.meetingFolder(meeting.id) }
    private var mine: Set<String> { coordinator.myNames }

    var body: some View {
        let others = MeetingPage.others(item, mine: mine)
        let palette = Look.Palette(others)
        Page {
            if !item.turns.isEmpty {
                Button(copied ? "Copied" : "Copy transcript", action: copy).buttonStyle(SoftButton())
            }
            MoreMenu {
                Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([folder]) }
                Button("Export…") { coordinator.exportMeeting(meeting) }.disabled(!meeting.hasTranscript)
                Button("Re-transcribe") { coordinator.transcribeAgain(meeting.id) }
                    .disabled(!meeting.hasAudio || item.isPending)
                Divider()
                Button("Delete…", role: .destructive) { deleting = true }
            }
        } content: {
            VStack(spacing: 0) {
                if item.nothingSaid || item.isFailed {
                    VStack(alignment: .leading, spacing: 0) {
                        header(others, palette).column().padding(.top, 4)
                        empty
                    }
                } else {
                    ScrollViewReader { scroll in
                        ScrollView {
                            VStack(alignment: .leading, spacing: 30) {
                                header(others, palette)
                                if item.isPending { transcribing } else { transcript(others, palette) }
                            }
                            .padding(.top, 4)
                            .padding(.bottom, 40)
                            .column()
                        }
                        .onAppear { jump(scroll) }
                        .onChange(of: find) { _, _ in jump(scroll) }
                    }
                }
                audio
            }
        }
        .onAppear {
            title = MeetingPage.title(meeting) ?? ""
            if meeting.hasAudio { player.open(folder.appendingPathComponent(MeetingStore.audioFileName)) }
        }
        .onChange(of: meeting.title) { _, _ in if !editingTitle { title = MeetingPage.title(meeting) ?? "" } }
        // Playing while recording would end up in the new recording.
        .onChange(of: coordinator.isInMeeting) { _, recording in if recording { player.pause() } }
        .onDisappear {
            saveTitle()
            player.close()
        }
        .confirmationDialog("Delete this recording?", isPresented: $deleting) {
            Button("Move to Trash", role: .destructive) {
                player.close()
                title = MeetingPage.title(meeting) ?? ""
                coordinator.deleteMeeting(meeting.id)
            }
        } message: {
            Text("The audio and the transcript go to the Trash. You can put them back until you empty it.")
        }
    }

    // MARK: - Header

    private func header(_ others: [String], _ palette: Look.Palette) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if editingTitle {
                TextField("Untitled recording", text: $title)
                    .textFieldStyle(.plain)
                    .focused($titleFocused)
                    .onSubmit(saveTitle)
                    .onExitCommand { title = MeetingPage.title(meeting) ?? ""; editingTitle = false }
                    .onAppear { DispatchQueue.main.async { titleFocused = true } }
                    .onChange(of: titleFocused) { _, focused in if !focused { saveTitle() } }
                    .font(.system(size: 28, weight: .bold))
            } else {
                Button { editingTitle = true } label: {
                    Text(title.isEmpty ? "Untitled recording" : title)
                        .font(.system(size: 28, weight: .bold))
                        .foregroundStyle(title.isEmpty ? Look.soft : Look.text)
                        .multilineTextAlignment(.leading).lineLimit(3)
                }
                .buttonStyle(.plain).help("Click to rename")
            }
            Text(facts).font(.system(size: 13)).foregroundStyle(Look.soft)
            Wrap {
                if !others.isEmpty {
                    ForEach(others + [MeetingPage.me], id: \.self) { name in
                        HStack(spacing: 6) {
                            PersonCircle(name: name, color: palette.color(name), size: 20)
                            Text(name).font(.system(size: 13))
                        }
                    }
                }
                if let event = meeting.event {
                    Text(event.calendar.map { "From calendar · \($0)" } ?? "From calendar")
                        .font(.system(size: 11)).foregroundStyle(Look.soft)
                        .padding(.horizontal, 8).frame(height: 20)
                        .background(Capsule().fill(Look.pill))
                }
            }
            .padding(.top, 4)
        }
        .foregroundStyle(Look.text)
    }

    private var facts: String {
        let day = meeting.start.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
        let time = meeting.start.formatted(date: .omitted, time: .shortened)
        return [day, time, MeetingPage.length(meeting.durationSeconds)].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private func saveTitle() {
        guard editingTitle else { return }
        editingTitle = false
        let new = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard new != (MeetingPage.title(meeting) ?? "") else { return }
        coordinator.renameMeeting(meeting.id, to: new)
    }

    // MARK: - Transcript

    private func transcript(_ others: [String], _ palette: Look.Palette) -> some View {
        LazyVStack(alignment: .leading, spacing: 22) {
            ForEach(item.turns) { turn in
                HStack(alignment: .top, spacing: 12) {
                    PersonCircle(name: turn.isNamed ? turn.speaker : nil, color: palette.color(turn.speaker))
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            speaker(turn, others)
                            Button(AppCoordinator.clock(turn.start)) { player.play(from: turn.start) }
                                .buttonStyle(.plain)
                                .font(.system(size: 12)).monospacedDigit().foregroundStyle(Look.soft)
                                .disabled(!meeting.hasAudio)
                                .help(meeting.hasAudio ? "Play from here" : "")
                        }
                        // 15 pt text on a 23 pt line.
                        Text(marked(turn.text)).font(.system(size: 15)).lineSpacing(5)
                            .foregroundStyle(Look.text).textSelection(.enabled)
                    }
                }
                .id(turn.id)
            }
        }
    }

    @ViewBuilder private func speaker(_ turn: MeetingPage.Turn, _ others: [String]) -> some View {
        let name = Text(turn.speaker).font(.system(size: 13, weight: .bold)).foregroundStyle(Look.text)
        if turn.isMe || turn.cluster == nil {
            name
        } else {
            HStack(spacing: 8) {
                if turn.isNamed {
                    Button { naming = turn.id } label: { name }.buttonStyle(.plain).help("Not \(turn.speaker)? Click to change")
                } else {
                    name
                    Button("Who is this?") { naming = turn.id }.buttonStyle(LinkButton()).font(.system(size: 12))
                }
            }
            .popover(isPresented: Binding(get: { naming == turn.id }, set: { if !$0 { naming = nil } })) {
                NameVoiceView(
                    coordinator: coordinator, meetingID: meeting.id, clusterID: turn.cluster ?? "",
                    lines: turn.start...turn.end, attendees: others, done: { naming = nil })
            }
        }
    }

    private func marked(_ text: String) -> AttributedString {
        var result = AttributedString(text)
        guard !find.isEmpty else { return result }
        var rest = result.startIndex..<result.endIndex
        while let hit = result[rest].range(of: find, options: [.caseInsensitive, .diacriticInsensitive]), !hit.isEmpty {
            result[hit].backgroundColor = Color.yellow.opacity(0.4)
            rest = hit.upperBound..<result.endIndex
        }
        return result
    }

    private func jump(_ scroll: ScrollViewProxy) {
        guard !find.isEmpty, let turn = item.turns.first(where: { MeetingPage.find(find, in: $0.text) != nil }) else { return }
        DispatchQueue.main.async { scroll.scrollTo(turn.id, anchor: .center) }
    }

    /// The shape of the transcript to come.
    private var transcribing: some View {
        VStack(alignment: .leading, spacing: 22) {
            Text(coordinator.transcribing[meeting.id].map { "Transcribing… \(Int($0 * 100))%" } ?? "Waiting to be transcribed…")
                .font(.system(size: 13)).monospacedDigit().foregroundStyle(Look.soft)
            ForEach(Array([0.9, 0.55, 0.75].enumerated()), id: \.offset) { _, width in
                HStack(alignment: .top, spacing: 12) {
                    Circle().frame(width: 28, height: 28)
                    VStack(alignment: .leading, spacing: 9) {
                        RoundedRectangle(cornerRadius: 4).frame(width: 90, height: 10)
                        RoundedRectangle(cornerRadius: 4).frame(width: 520 * width, height: 12)
                        RoundedRectangle(cornerRadius: 4).frame(width: 380 * width, height: 12)
                    }
                }
            }
            .foregroundStyle(Look.pill)
            .accessibilityHidden(true)
        }
    }

    private var empty: some View {
        EmptyPage(
            title: item.isFailed ? "This recording couldn't be transcribed" : "Nothing was said in this recording",
            detail: item.isFailed ? meeting.transcriptError
                : "If people were talking, check the microphone in Settings."
        ) {
            HStack {
                if item.isFailed, meeting.hasAudio {
                    Button("Try again") { coordinator.transcribeAgain(meeting.id) }
                }
                Button("Delete") { deleting = true }
            }
            .buttonStyle(SoftButton())
        }
    }

    // MARK: - Audio

    @ViewBuilder private var audio: some View {
        if meeting.hasAudio {
            AudioBar(player: player) {
                if !meeting.keepAudio, meeting.transcriptStatus == "done" {
                    Text(AudioRetention.label(MeetingPage.daysLeft(
                        from: meeting.end ?? meeting.start, days: AudioRetention.days)))
                        .foregroundStyle(Look.soft).fixedSize()
                }
                Button { coordinator.setKeepAudio(!meeting.keepAudio, meetingID: meeting.id) } label: {
                    if meeting.keepAudio { Label("Audio kept", systemImage: "pin.fill") } else { Text("Keep audio") }
                }
                .buttonStyle(SoftButton()).fixedSize()
                .help(meeting.keepAudio ? "Click to let Sensen delete the audio after \(AudioRetention.days) days" : "")
            }
        } else {
            Text("Audio deleted, transcript kept").foregroundStyle(Look.soft).bar()
        }
    }

    private func copy() {
        guard let text = try? MeetingReader(root: AppPaths.root).markdown(id: meeting.id) else { return }
        coordinator.copyToClipboard(text)
        copied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copied = false }
    }
}

extension AudioRetention {
    static func label(_ days: Int) -> String {
        days == 0 ? "Audio deleted today" : days == 1 ? "Audio deleted tomorrow" : "Audio deleted in \(days) days"
    }
}
