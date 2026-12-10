import AVFoundation
import SwiftUI

/// "Who is this?": hear a voice from a meeting and say whose it is. Sensen
/// then recognises it in other meetings. Also fixes a wrong name.
struct NameVoiceView: View {
    @ObservedObject var coordinator: AppCoordinator
    let meetingID: String
    let clusterID: String
    let attendees: [String]
    let done: () -> Void

    @State private var typed = ""
    @StateObject private var player = ClipPlayer()

    private var folder: URL { coordinator.meetingFolder(meetingID) }

    var body: some View {
        let speakers = MeetingStore.readSpeakers(in: folder)
        let cluster = speakers?.clusters.first { $0.id == clusterID }
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(cluster?.name.map { "Not \($0)?" } ?? "Who is this?").font(.system(size: 14, weight: .semibold))
                Spacer()
                if let clip = clip(cluster) {
                    Button(player.playingID == nil ? "Hear them" : "Stop") {
                        player.playingID == nil ? player.play(clip, id: clusterID) : player.stop()
                    }
                    .buttonStyle(SoftButton())
                }
            }
            if cluster?.how == .matched {
                Text("Recognized from an earlier meeting.").font(.system(size: 12)).foregroundStyle(Look.soft)
            }
            let choices = choices(in: speakers)
            if !choices.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(choices, id: \.name) { choice in
                            Button { assign(choice.target) } label: {
                                HStack(spacing: 8) {
                                    PersonCircle(name: choice.name, color: Look.Palette([choice.name]).color(choice.name), size: 20)
                                    Text(choice.name).lineLimit(1)
                                    Spacer()
                                    Text(choice.detail).font(.system(size: 11)).foregroundStyle(Look.soft)
                                }
                                .padding(.vertical, 4)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(height: min(CGFloat(choices.count) * 30, 180))
            }
            HStack {
                TextField(choices.isEmpty ? "Their name" : "Someone else", text: $typed)
                    .textFieldStyle(.roundedBorder).onSubmit(save)
                Button("Save", action: save).disabled(typed.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .font(.system(size: 13))
        .padding(14)
        .frame(width: 290)
        .onDisappear { player.stop() }
    }

    /// Invited people first, then voices Sensen knows, minus whoever is
    /// already another voice in this meeting.
    private func choices(in speakers: MeetingSpeakers?) -> [(name: String, detail: String, target: VoiceLibrary.Target)] {
        let taken = Set((speakers?.clusters ?? []).compactMap { $0.name?.lowercased() })
        var seen = taken
        var result: [(name: String, detail: String, target: VoiceLibrary.Target)] = []
        for name in attendees where seen.insert(name.lowercased()).inserted {
            let known = coordinator.people.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
            result.append((name, "Invited", known.map { .person($0.id) } ?? .newPerson(name)))
        }
        for person in coordinator.people where seen.insert(person.name.lowercased()).inserted {
            result.append((person.name, "Known voice", .person(person.id)))
        }
        return result
    }

    private func clip(_ cluster: MeetingSpeakers.Cluster?) -> Data? {
        guard let start = cluster?.clipStart, let end = cluster?.clipEnd else { return nil }
        return MeetingClip.wav(from: folder.appendingPathComponent(MeetingStore.audioFileName), start: start, end: end)
    }

    private func save() {
        let name = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty { assign(.newPerson(name)) }
    }

    private func assign(_ target: VoiceLibrary.Target) {
        coordinator.assignSpeaker(clusterID, inMeeting: meetingID, to: target)
        done()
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
