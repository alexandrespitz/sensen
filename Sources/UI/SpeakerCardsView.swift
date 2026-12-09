import AVFoundation
import SwiftUI

/// The voices on the "them" side of a meeting: a "Who is this?" card for each
/// one Sensen doesn't know, and a line of the ones it does.
struct SpeakerCardsView: View {
    @ObservedObject var coordinator: AppCoordinator
    let meetingID: String
    let attendees: [MeetingReader.Event.Person]

    @State private var speakers: MeetingSpeakers?
    @State private var editing: Set<String> = []
    @State private var dismissed: Set<String> = []
    @StateObject private var player = ClipPlayer()

    private var folder: URL { coordinator.meetingFolder(meetingID) }

    var body: some View {
        Group {
            if let speakers, !speakers.clusters.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(cardClusters(speakers), id: \.id) { cluster in
                        WhoIsThisCard(
                            cluster: cluster,
                            label: label(cluster),
                            choices: choices(excluding: cluster, in: speakers),
                            canPlay: hasAudio,
                            playing: player.playingID == cluster.id,
                            play: { play(cluster) },
                            assign: { target in
                                editing.remove(cluster.id)
                                coordinator.assignSpeaker(cluster.id, inMeeting: meetingID, to: target)
                            },
                            later: {
                                editing.remove(cluster.id)
                                dismissed.insert(cluster.id)
                            })
                    }
                    knownLine(speakers)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                Divider()
            }
        }
        .onAppear(perform: load)
        .onChange(of: coordinator.meetingsVersion) { _, _ in load() }
        .onChange(of: meetingID) { _, _ in
            editing = []
            dismissed = []
            player.stop()
            load()
        }
        .onDisappear { player.stop() }
    }

    private func load() {
        speakers = MeetingStore.readSpeakers(in: folder)
    }

    private var hasAudio: Bool {
        FileManager.default.fileExists(atPath: folder.appendingPathComponent(MeetingStore.audioFileName).path)
    }

    private func cardClusters(_ speakers: MeetingSpeakers) -> [MeetingSpeakers.Cluster] {
        speakers.clusters.filter {
            ($0.isUnknown && !dismissed.contains($0.id)) || editing.contains($0.id)
        }
    }

    private func label(_ cluster: MeetingSpeakers.Cluster) -> String {
        if let name = cluster.name { return name }
        return "Speaker \(cluster.id.dropFirst())"
    }

    /// Attendees first (by name), then people Sensen already knows, minus
    /// whoever is already a voice in this meeting.
    private func choices(excluding cluster: MeetingSpeakers.Cluster, in speakers: MeetingSpeakers)
        -> [WhoIsThisCard.Choice]
    {
        let here = Set(speakers.clusters.filter { $0.id != cluster.id }.compactMap(\.personID))
        let hereNames = Set(speakers.clusters.filter { $0.id != cluster.id }.compactMap { $0.name?.lowercased() })
        var seen: Set<String> = []
        var result: [WhoIsThisCard.Choice] = []
        for person in attendees {
            let name = MeetingPerson(name: person.name, email: person.email).displayName
            guard name != "Unknown", !hereNames.contains(name.lowercased()), seen.insert(name.lowercased()).inserted
            else { continue }
            if let known = coordinator.people.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
                result.append(.init(title: name, detail: "Attendee · known voice", target: .person(known.id)))
            } else {
                result.append(.init(title: name, detail: "Attendee", target: .newPerson(name)))
            }
        }
        for person in coordinator.people where !here.contains(person.id) && seen.insert(person.name.lowercased()).inserted {
            result.append(.init(title: person.name, detail: "Known voice", target: .person(person.id)))
        }
        return result
    }

    @ViewBuilder private func knownLine(_ speakers: MeetingSpeakers) -> some View {
        let named = speakers.clusters.filter { $0.name != nil && !editing.contains($0.id) }
        if !named.isEmpty {
            HStack(spacing: 8) {
                Text("Voices:").foregroundStyle(.secondary)
                ForEach(named, id: \.id) { cluster in
                    Menu {
                        Button("Not \(cluster.name ?? "them")? Name this voice…") { editing.insert(cluster.id) }
                        if hasAudio, cluster.clipStart != nil { Button("Play a sample") { play(cluster) } }
                    } label: {
                        Text(cluster.name ?? "")
                            + Text(cluster.how == .matched ? " (recognized)" : "").foregroundColor(.secondary)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }
                Spacer()
            }
            .font(.system(size: 12))
        }
    }

    private func play(_ cluster: MeetingSpeakers.Cluster) {
        if player.playingID == cluster.id {
            player.stop()
            return
        }
        guard let start = cluster.clipStart, let end = cluster.clipEnd,
              let data = MeetingClip.wav(
                from: folder.appendingPathComponent(MeetingStore.audioFileName), start: start, end: end)
        else { return }
        player.play(data, id: cluster.id)
    }
}

/// One unknown voice.
struct WhoIsThisCard: View {

    struct Choice: Hashable {
        var title: String
        var detail: String
        var target: VoiceLibrary.Target

        static func == (a: Choice, b: Choice) -> Bool { a.title == b.title && a.detail == b.detail }
        func hash(into h: inout Hasher) { h.combine(title); h.combine(detail) }
    }

    let cluster: MeetingSpeakers.Cluster
    let label: String
    let choices: [Choice]
    let canPlay: Bool
    let playing: Bool
    let play: () -> Void
    let assign: (VoiceLibrary.Target) -> Void
    let later: () -> Void

    @State private var typed = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "person.wave.2").foregroundStyle(.secondary)
                Text("Who is \(label)?").font(.system(size: 13, weight: .semibold))
                Text("\(Int(cluster.seconds.rounded())) s of speech")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                Spacer()
                Button("Not now", action: later).buttonStyle(.borderless).font(.system(size: 11))
            }
            HStack(spacing: 8) {
                Button(action: play) {
                    Label(playing ? "Stop" : "Play 5 s", systemImage: playing ? "stop.fill" : "play.fill")
                }
                .disabled(!canPlay || cluster.clipStart == nil)
                .help(canPlay ? "Hear this voice" : "This meeting's audio was deleted")

                if !choices.isEmpty {
                    Menu("Pick someone") {
                        ForEach(choices, id: \.self) { choice in
                            Button("\(choice.title) — \(choice.detail)") { assign(choice.target) }
                        }
                    }
                    .fixedSize()
                }

                TextField("or type a name", text: $typed)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 200)
                    .onSubmit(save)
                Button("Save", action: save)
                    .disabled(typed.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .controlSize(.small)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.08)))
    }

    private func save() {
        let name = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        assign(.newPerson(name))
        typed = ""
    }
}

/// Plays one clip at a time.
@MainActor
final class ClipPlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published private(set) var playingID: String?
    private var player: AVAudioPlayer?

    func play(_ wav: Data, id: String) {
        stop()
        guard let player = try? AVAudioPlayer(data: wav) else { return }
        player.delegate = self
        self.player = player
        playingID = id
        player.play()
    }

    func stop() {
        player?.stop()
        player = nil
        playingID = nil
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in self.stop() }
    }
}
