import AVFoundation
import SwiftUI

/// "Who is this?": hear a voice from a meeting and say whose it is. Sensen
/// then recognises it in other meetings. Also fixes a wrong name.
/// For "Speaker ?" lines (no voice was heard in them) it names just those
/// lines, and learns no voice.
struct NameVoiceView: View {
    @ObservedObject var coordinator: AppCoordinator
    let meetingID: String
    let clusterID: String
    /// The stretch of the transcript the popover was opened from.
    var lines: ClosedRange<Double>? = nil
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
                Text(isUnsure ? "Who said this?" : cluster?.name.map { "Not \($0)?" } ?? "Who is this?")
                    .font(.system(size: 14, weight: .semibold))
                Spacer()
                if let clip = clip(cluster) {
                    Button(player.playingID == nil ? (isUnsure ? "Hear it" : "Hear them") : "Stop") {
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
        var result: [(name: String, detail: String, target: VoiceLibrary.Target)] = []
        let named = (speakers?.clusters ?? []).compactMap(\.name)
        // A line with no voice can be anyone here, the voices already named included.
        var seen = isUnsure ? Set<String>() : Set(named.map { $0.lowercased() })
        if isUnsure {
            for name in named where seen.insert(name.lowercased()).inserted {
                result.append((name, "In this meeting", .newPerson(name)))
            }
        }
        for name in attendees where seen.insert(name.lowercased()).inserted {
            let known = coordinator.people.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
            result.append((name, "Invited", known.map { .person($0.id) } ?? .newPerson(name)))
        }
        for person in coordinator.people where seen.insert(person.name.lowercased()).inserted {
            result.append((person.name, "Known voice", .person(person.id)))
        }
        return result
    }

    private var isUnsure: Bool { clusterID == SegmentBuilder.unsureCluster }

    private func clip(_ cluster: MeetingSpeakers.Cluster?) -> Data? {
        if isUnsure, let lines {
            // The line itself, with a moment either side so a short "okay" is audible.
            return MeetingClip.wav(from: folder.appendingPathComponent(MeetingStore.audioFileName),
                                   start: max(0, lines.lowerBound - 0.5), end: lines.upperBound + 0.5)
        }
        guard let start = cluster?.clipStart, let end = cluster?.clipEnd else { return nil }
        return MeetingClip.wav(from: folder.appendingPathComponent(MeetingStore.audioFileName), start: start, end: end)
    }

    private func save() {
        let name = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty { assign(.newPerson(name)) }
    }

    private func assign(_ target: VoiceLibrary.Target) {
        if isUnsure, let lines {
            let name: String
            switch target {
            case .newPerson(let typed): name = typed
            case .person(let id): name = coordinator.people.first { $0.id == id }?.name ?? ""
            }
            coordinator.nameUnsureLines(inMeeting: meetingID, from: lines.lowerBound, to: lines.upperBound, as: name)
        } else {
            coordinator.assignSpeaker(clusterID, inMeeting: meetingID, to: target)
        }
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
