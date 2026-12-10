import SwiftUI

/// The left side: record, what's next, search, and everything you can open.
struct NotebookList: View {

    @ObservedObject var coordinator: AppCoordinator
    let items: [MeetingPage.Item]
    let tab: WindowSection
    @Binding var query: String

    private var find: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var mine: Set<String> { coordinator.myNames }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                if coordinator.meetingsSupported {
                    RecordStrip(coordinator: coordinator)
                    NextMeetingCard(coordinator: coordinator)
                }
                notices
                searchField
                if find.isEmpty { tabs }
            }
            .padding(.horizontal, 14)
            .padding(.top, 44)
            .padding(.bottom, 4)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if find.isEmpty { list } else { results }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 16)
            }
            .scrollIndicators(.never)
            .focusable().focusEffectDisabled()
            .onMoveCommand(perform: move)
            bottom
        }
        .foregroundStyle(Look.text)
    }

    // MARK: - Top

    /// Only what would quietly stop Sensen from working.
    @ViewBuilder private var notices: some View {
        if !coordinator.permissions.microphone.isGranted, UIPreview.section == nil {
            notice("Sensen can't use the microphone.", "Fix", coordinator.showSettings)
        } else if coordinator.notificationsBlocked, coordinator.offerToRecordCalls {
            notice("Notifications are off.", "Turn on", coordinator.openNotificationSettings)
                .help("Sensen offers to record your calls with a notification")
        }
    }

    private func notice(_ text: String, _ button: String, _ action: @escaping () -> Void) -> some View {
        HStack(spacing: 6) {
            Text(text).foregroundStyle(Look.soft)
            Button(button, action: action).buttonStyle(LinkButton())
        }
        .font(.system(size: 12))
        .padding(.horizontal, 2)
    }

    private var searchField: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass").foregroundStyle(Look.soft)
            TextField("Search everything you said or heard", text: $query).textFieldStyle(.plain)
            if !query.isEmpty {
                Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).foregroundStyle(Look.soft).accessibilityLabel("Clear search")
            }
        }
        .font(.system(size: 12.5))
        .padding(.horizontal, 10).frame(height: 32)
        .background(RoundedRectangle(cornerRadius: 8).fill(Look.card))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Look.line))
    }

    private var tabs: some View {
        HStack(spacing: 4) {
            ForEach(coordinator.meetingsSupported ? [.meetings, .dictation, .people] : [WindowSection.dictation]) { section in
                let on = tab == section
                Button(section.rawValue) { coordinator.windowSection = section }
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: on ? .semibold : .medium))
                    .foregroundStyle(on ? Look.text : Look.soft)
                    .padding(.horizontal, 11).frame(height: 26)
                    .background(Capsule().fill(on ? Look.line : .clear))
                    .contentShape(Capsule())
                    .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
    }

    // MARK: - Lists

    @ViewBuilder private var list: some View {
        switch tab {
        case .dictation:
            if coordinator.history.isEmpty { nothing("Tap \(coordinator.hotkey.displayName) anywhere and start talking.") }
            ForEach(MeetingPage.days(coordinator.history, date: \.date)) { day in
                heading(MeetingPage.dayName(day.date))
                ForEach(day.entries) { dictationRow($0) }
            }
        case .people:
            if coordinator.people.isEmpty { nothing("After a meeting, click \u{201C}Who is this?\u{201D} next to a voice. The people you name are kept here.") }
            ForEach(coordinator.people) { personRow($0) }
        default:
            ForEach(MeetingPage.days(items, date: \.meeting.start)) { day in
                heading(MeetingPage.dayName(day.date))
                ForEach(day.entries) { meetingRow($0) }
            }
        }
    }

    private var dictationHits: [HistoryEntry] {
        coordinator.history.filter { MeetingPage.find(find, in: $0.text) != nil }
    }

    @ViewBuilder private var results: some View {
        let meetings = MeetingPage.search(find, in: items, mine: mine)
        let dictation = dictationHits
        if meetings.isEmpty, dictation.isEmpty { nothing("Nothing found for \u{201C}\(find)\u{201D}.") }
        if !meetings.isEmpty {
            heading("Meetings")
            ForEach(meetings) { meetingRow($0.item, said: $0.snippet) }
        }
        if !dictation.isEmpty {
            heading("Dictation")
            ForEach(dictation) { dictationRow($0, said: MeetingPage.snippet(find, in: $0.text)) }
        }
    }

    private func heading(_ text: String) -> some View {
        Text(text.uppercased())
            .font(.system(size: 10.5, weight: .semibold)).kerning(0.5).foregroundStyle(Look.soft)
            .padding(.horizontal, 10).padding(.top, 14).padding(.bottom, 4)
            .accessibilityAddTraits(.isHeader)
    }

    private func nothing(_ text: String) -> some View {
        Text(text).font(.system(size: 12.5)).foregroundStyle(Look.soft)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 10).padding(.top, 14)
    }

    private func meetingRow(_ item: MeetingPage.Item, said: String? = nil) -> some View {
        let title = MeetingPage.title(item.meeting)
        let time = item.meeting.start.formatted(date: .omitted, time: .shortened)
        let progress = coordinator.transcribing[item.id].map { " \(Int($0 * 100))%" } ?? ""
        return NotebookRow(
            title: title ?? "Untitled recording", quietTitle: title == nil,
            trailing: MeetingReader.duration(item.meeting.durationSeconds),
            detail: said ?? (item.isPending ? "\(time) · transcribing…\(progress)" : MeetingPage.subtitle(item, mine: mine)),
            selected: coordinator.windowSection == .meetings && coordinator.openMeeting(in: items)?.id == item.id
        ) {
            coordinator.selectedMeetingID = item.id
            coordinator.windowSection = .meetings
        }
        .opacity(item.nothingSaid ? 0.6 : 1)
    }

    private func dictationRow(_ entry: HistoryEntry, said: String? = nil) -> some View {
        let time = entry.date.formatted(date: .omitted, time: .shortened)
        let first = entry.text.split(whereSeparator: \.isNewline).first.map(String.init) ?? entry.text
        let app = DictationApps.name(entry)
        return NotebookRow(
            title: said ?? first, trailing: nil, detail: app.map { "\($0) · \(time)" } ?? time,
            selected: coordinator.windowSection == .dictation && coordinator.openDictation?.id == entry.id
        ) {
            coordinator.selectedDictationID = entry.id
            coordinator.windowSection = .dictation
        }
    }

    private func personRow(_ person: VoicePerson) -> some View {
        NotebookRow(
            person: person.name, title: person.name, trailing: nil,
            detail: PersonPage.heard(coordinator.peopleMeetingCounts[person.id] ?? 0),
            selected: coordinator.windowSection == .people && coordinator.openPerson?.id == person.id
        ) {
            coordinator.selectedPersonID = person.id
            coordinator.windowSection = .people
        }
    }

    /// Arrow keys walk the list.
    private func move(_ direction: MoveCommandDirection) {
        guard direction == .up || direction == .down else { return }
        func next<T: Equatable>(_ all: [T], _ now: T?) -> T? {
            guard let now, let i = all.firstIndex(of: now) else { return all.first }
            return all[min(max(0, i + (direction == .up ? -1 : 1)), all.count - 1)]
        }
        switch tab {
        case .dictation:
            coordinator.selectedDictationID = next(
                (find.isEmpty ? coordinator.history : dictationHits).map(\.id), coordinator.openDictation?.id)
        case .people: coordinator.selectedPersonID = next(coordinator.people.map(\.id), coordinator.openPerson?.id)
        default:
            let shown = find.isEmpty ? items : MeetingPage.search(find, in: items, mine: mine).map(\.item)
            coordinator.selectedMeetingID = next(shown.map(\.id), coordinator.openMeeting(in: items)?.id)
        }
    }

    // MARK: - Bottom

    private var bottom: some View {
        HStack(spacing: 7) {
            Circle().fill(Color.green).frame(width: 7, height: 7)
            Text("On this Mac only").font(.system(size: 12)).foregroundStyle(Look.soft)
            Spacer()
            Button(action: coordinator.showSettings) {
                Image(systemName: "gearshape")
                    .font(.system(size: 14))
                    .foregroundStyle(coordinator.windowSection == .settings ? Look.text : Look.soft)
                    .frame(width: 28, height: 28)
                    .background(RoundedRectangle(cornerRadius: 7)
                        .fill(coordinator.windowSection == .settings ? Look.line : .clear))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Settings (⌘,)")
            .accessibilityLabel("Settings")
        }
        .padding(.leading, 18).padding(.trailing, 10)
        .frame(height: 44)
        .overlay(alignment: .top) { Rectangle().fill(Look.line).frame(height: 1) }
    }
}

/// One line of any list: a title, something on the right, a quieter line.
struct NotebookRow: View {
    var person: String?
    let title: String
    var quietTitle = false
    var trailing: String?
    let detail: String
    var selected = false
    let open: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: open) {
            HStack(spacing: 10) {
                if let person { PersonCircle(name: person, color: Look.Palette([person]).color(person)) }
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(title).font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(quietTitle ? Look.soft : Look.text)
                        Spacer(minLength: 0)
                        if let trailing {
                            Text(trailing).font(.system(size: 12)).monospacedDigit().foregroundStyle(Look.soft).fixedSize()
                        }
                    }
                    Text(detail).font(.system(size: 12)).foregroundStyle(Look.soft)
                }
                .lineLimit(1)
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8)
                .fill(selected ? Look.selected : hovering ? Look.hover : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// "Record now", which becomes the running recording.
private struct RecordStrip: View {
    @ObservedObject var coordinator: AppCoordinator
    @Environment(\.accessibilityReduceMotion) private var still
    @State private var dim = false

    var body: some View {
        if coordinator.isInMeeting {
            HStack(spacing: 9) {
                Circle().fill(.white).frame(width: 8, height: 8)
                    .opacity(dim ? 0.35 : 1)
                    .animation(still ? nil : .easeInOut(duration: 0.9).repeatForever(autoreverses: true), value: dim)
                    .onAppear { dim = !still }
                    .onDisappear { dim = false }
                Text(AppCoordinator.clock(coordinator.meetingElapsed)).monospacedDigit().fontWeight(.semibold)
                Text(coordinator.recordingTitle ?? "Recording").lineLimit(1)
                Spacer(minLength: 4)
                Button(coordinator.meetingBusy ? "Saving…" : "Stop") { coordinator.toggleMeeting() }
                    .buttonStyle(.plain).fontWeight(.semibold)
                    .padding(.horizontal, 10).frame(height: 26)
                    .background(RoundedRectangle(cornerRadius: 7).fill(.white.opacity(0.22)))
                    .disabled(coordinator.meetingBusy)
            }
            .font(.system(size: 13))
            .foregroundStyle(.white)
            .padding(.leading, 13).padding(.trailing, 7)
            .frame(height: 40)
            .background(RoundedRectangle(cornerRadius: 10).fill(Look.red))
        } else {
            Button { coordinator.toggleMeeting() } label: {
                HStack(spacing: 8) {
                    Circle().fill(Color(red: 1, green: 0.33, blue: 0.29)).frame(width: 8, height: 8)
                    Text(coordinator.meetingBusy ? "Starting…" : "Record now").font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                    Text("⇧⌘M").font(.system(size: 12)).foregroundStyle(.white.opacity(0.55))
                }
                .frame(maxWidth: .infinity).frame(height: 40)
                .background(RoundedRectangle(cornerRadius: 10).fill(Look.ink))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(coordinator.meetingBusy)
            .help("Records your microphone and what this Mac plays")
        }
    }
}

/// The next thing on today's calendar. Not there when there is nothing.
private struct NextMeetingCard: View {
    @ObservedObject var coordinator: AppCoordinator

    var body: some View {
        let events = coordinator.todayEvents.filter { !coordinator.isInMeeting || $0.title != coordinator.recordingTitle }
        if let event = coordinator.attachableEvent.flatMap({ events.contains($0) ? $0 : nil }) ?? events.first {
            let more = events.filter { $0 != event }
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    TimelineView(.everyMinute) { _ in
                        Text(Self.when(event).uppercased())
                            .font(.system(size: 10.5, weight: .semibold)).kerning(0.5).foregroundStyle(Look.soft)
                    }
                    Spacer()
                    if !more.isEmpty {
                        Menu("\(more.count) more") {
                            ForEach(Array(more.enumerated()), id: \.offset) { _, other in
                                Button("\(other.start.formatted(date: .omitted, time: .shortened))  \(other.title)") {
                                    coordinator.joinAndRecord(other)
                                }
                            }
                        }
                        .menuStyle(.button).buttonStyle(.plain).fixedSize()
                        .font(.system(size: 11)).foregroundStyle(Look.soft)
                        .disabled(coordinator.isInMeeting)
                        .help("Join and record another of today's meetings")
                    }
                }
                Text(event.title).font(.system(size: 14, weight: .semibold)).lineLimit(2)
                HStack {
                    Text(place(event)).foregroundStyle(Look.soft).lineLimit(1)
                    Spacer(minLength: 8)
                    if !coordinator.isInMeeting {
                        Button(event.link == nil ? "Record" : "Join & record") { coordinator.joinAndRecord(event) }
                            .buttonStyle(LinkButton()).fontWeight(.medium)
                            .disabled(!coordinator.canToggleMeeting)
                    }
                }
                .font(.system(size: 12.5))
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 10).fill(Look.card))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Look.line))
        }
    }

    private func place(_ event: CalendarEvent) -> String {
        let time = event.start.formatted(date: .omitted, time: .shortened)
        return event.link.flatMap(MeetingLink.service).map { "\(time) · \($0.rawValue)" } ?? time
    }

    private static func when(_ event: CalendarEvent) -> String {
        let minutes = Int((event.start.timeIntervalSinceNow / 60).rounded(.up))
        if minutes <= 0 { return "On now" }
        return minutes < 60 ? "Next · in \(minutes) min" : "Next · in \(MeetingPage.length(Double(minutes) * 60))"
    }
}
