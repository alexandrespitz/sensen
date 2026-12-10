import SwiftUI

/// One remembered voice: the meetings it was heard in, and what to do with it.
struct PersonPage: View {
    @ObservedObject var coordinator: AppCoordinator
    let items: [MeetingPage.Item]

    @State private var renaming: VoicePerson?
    @State private var newName = ""
    @State private var forgetting: VoicePerson?

    var body: some View {
        let person = coordinator.openPerson
        Page {
            if let person {
                MoreMenu {
                    Button("Rename…") {
                        newName = person.name
                        renaming = person
                    }
                    Menu("Same person as") {
                        ForEach(coordinator.people.filter { $0.id != person.id }) { other in
                            Button(other.name) { coordinator.mergePerson(person.id, into: other.id) }
                        }
                    }
                    .disabled(coordinator.people.count < 2)
                }
            }
        } content: {
            if let person {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        HStack(spacing: 14) {
                            PersonCircle(name: person.name, color: Look.Palette([person.name]).color(person.name), size: 44)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(person.name).font(.system(size: 28, weight: .bold)).lineLimit(2)
                                Text(Self.heard(coordinator.peopleMeetingCounts[person.id] ?? 0).capitalizedFirst)
                                    .font(.system(size: 13)).foregroundStyle(Look.soft)
                            }
                        }
                        .padding(.bottom, 24)
                        ForEach(meetings(person)) { item in
                            let title = MeetingPage.title(item.meeting)
                            NotebookRow(
                                title: title ?? "Untitled recording", quietTitle: title == nil,
                                trailing: MeetingReader.duration(item.meeting.durationSeconds),
                                detail: item.meeting.start.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
                                    + " · " + item.meeting.start.formatted(date: .omitted, time: .shortened)
                            ) { coordinator.openMeeting(item.id) }
                        }
                        .padding(.horizontal, -10)
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Sensen remembers this voice, on this Mac only, so it can put the name on later meetings.")
                                .font(.system(size: 13)).foregroundStyle(Look.soft)
                            Button("Forget voice") { forgetting = person }.buttonStyle(SoftButton())
                        }
                        .padding(.top, 28)
                    }
                    .foregroundStyle(Look.text)
                    .padding(.top, 4)
                    .padding(.bottom, 40)
                    .column()
                }
            } else {
                EmptyPage(title: "No voices yet",
                          detail: "After a meeting, click \u{201C}Who is this?\u{201D} next to a voice. Sensen then recognizes it in later meetings.") {}
            }
        }
        .alert("Rename", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $newName)
            Button("Rename") {
                if let person = renaming { coordinator.renamePerson(person.id, to: newName) }
                renaming = nil
            }
            Button("Cancel", role: .cancel) { renaming = nil }
        } message: {
            Text("Meetings where this voice was labelled are updated too.")
        }
        .confirmationDialog(
            "Forget \(forgetting?.name ?? "")?",
            isPresented: Binding(get: { forgetting != nil }, set: { if !$0 { forgetting = nil } })
        ) {
            Button("Forget Voice", role: .destructive) {
                if let person = forgetting { coordinator.forgetPerson(person.id) }
                forgetting = nil
            }
        } message: {
            Text("Deletes every voice signature Sensen has for this person, here and in each meeting. "
                + "Their name stays in transcripts already written, and Sensen will ask again if it hears them.")
        }
        .alert("Couldn't update voices", isPresented: Binding(
            get: { coordinator.peopleError != nil }, set: { if !$0 { coordinator.peopleError = nil } })
        ) {
            Button("OK", role: .cancel) { coordinator.peopleError = nil }
        } message: {
            Text(coordinator.peopleError ?? "")
        }
    }

    private func meetings(_ person: VoicePerson) -> [MeetingPage.Item] {
        items.filter {
            MeetingStore.readSpeakers(in: coordinator.meetingFolder($0.id))?.clusters.contains { $0.personID == person.id } == true
        }
    }

    static func heard(_ meetings: Int) -> String {
        meetings == 0 ? "not heard yet" : meetings == 1 ? "heard in 1 meeting" : "heard in \(meetings) meetings"
    }
}

private extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
