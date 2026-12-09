import SwiftUI

/// The people whose voices Sensen remembers: rename, merge, forget.
struct PeopleView: View {
    @ObservedObject var coordinator: AppCoordinator

    @State private var renaming: VoicePerson?
    @State private var newName = ""
    @State private var forgetting: VoicePerson?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Text("People").font(.system(size: 18, weight: .semibold))
                Text("Sensen keeps a voice signature for each person you name, only on this Mac, "
                    + "so it can label them in later meetings. Forget deletes it. Transcripts keep the names already written.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    // Not fixedSize: in the split view's detail it asked for
                    // the whole sentence on one line, and the split view gave
                    // up drawing the sidebar and this header.
                    .lineLimit(3)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)
            Divider()

            if coordinator.people.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "person.crop.circle.badge.questionmark")
                        .font(.system(size: 36)).foregroundStyle(.tertiary)
                    Text("No voices yet").font(.system(size: 14, weight: .medium))
                    Text("Name a speaker in a meeting (the \u{201C}Who is this?\u{201D} card) and they'll appear here.")
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(40)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(coordinator.people) { person in
                        row(person)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear { coordinator.reloadPeople() }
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

    private func row(_ person: VoicePerson) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "person.crop.circle").font(.system(size: 22)).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(person.name).font(.system(size: 13, weight: .medium))
                Text(detail(person)).font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Rename") {
                newName = person.name
                renaming = person
            }
            Menu("Merge Into") {
                ForEach(coordinator.people.filter { $0.id != person.id }) { other in
                    Button(other.name) { coordinator.mergePerson(person.id, into: other.id) }
                }
            }
            .disabled(coordinator.people.count < 2)
            .fixedSize()
            .help("The same person under two names: keep one, with both sets of voice samples.")
            Button("Forget", role: .destructive) { forgetting = person }
        }
        .controlSize(.small)
        .padding(.vertical, 4)
    }

    private func detail(_ person: VoicePerson) -> String {
        let meetings = coordinator.peopleMeetingCounts[person.id] ?? 0
        let m = meetings == 1 ? "1 meeting" : "\(meetings) meetings"
        let s = person.embeddings.count == 1 ? "1 voice sample" : "\(person.embeddings.count) voice samples"
        return "\(m) · \(s)"
    }
}
