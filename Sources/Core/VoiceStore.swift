import Foundation

/// people.json in app support.
enum PeopleStore {

    struct File: Codable {
        var schemaVersion = 1
        var people: [VoicePerson]

        enum CodingKeys: String, CodingKey {
            case schemaVersion = "schema_version", people
        }
    }

    static let fileName = "people.json"
    static var url: URL { AppPaths.root.appendingPathComponent(fileName) }

    static func load() -> [VoicePerson] {
        guard let data = try? Data(contentsOf: url),
              let file = try? decoder.decode(File.self, from: data)
        else { return [] }
        return file.people
    }

    static func save(_ people: [VoicePerson]) throws {
        AppPaths.ensure()
        try encoder.encode(File(people: people)).write(to: url, options: .atomic)
        AppPaths.protectFile(url)
    }

    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()
}

extension MeetingStore {

    static let speakersFileName = "speakers.json"

    static func readSpeakers(in folder: URL) -> MeetingSpeakers? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(speakersFileName)) else { return nil }
        return try? JSONDecoder().decode(MeetingSpeakers.self, from: data)
    }

    static func writeSpeakers(_ speakers: MeetingSpeakers, in folder: URL) throws {
        let url = folder.appendingPathComponent(speakersFileName)
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        try e.encode(speakers).write(to: url, options: .atomic)
        AppPaths.protectFile(url)
    }

    static func readTranscript(in folder: URL) -> MeetingTranscriptFile? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(transcriptJSONName)) else { return nil }
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return try? d.decode(MeetingTranscriptFile.self, from: data)
    }

    /// The meeting's title: the user's, the calendar event's, else its date.
    static func title(for folder: URL) -> String {
        guard let meta = readMeta(in: folder) else { return "Meeting \(folder.lastPathComponent)" }
        if let title = meta.title ?? meta.event?.title, !title.isEmpty { return title }
        let f = DateFormatter()
        f.dateStyle = .long
        f.timeStyle = .short
        return "Meeting — \(f.string(from: meta.start))"
    }

    static let timelineFileName = "timeline.json"

    static func readTimeline(in folder: URL) -> MeetingTimeline? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(timelineFileName)) else { return nil }
        return try? JSONDecoder().decode(MeetingTimeline.self, from: data)
    }

    static func writeTimeline(_ timeline: MeetingTimeline, in folder: URL) throws {
        let url = folder.appendingPathComponent(timelineFileName)
        try JSONEncoder().encode(timeline).write(to: url, options: .atomic)
        AppPaths.protectFile(url)
    }

    /// Rebuilds the transcript's lines from timeline.json with the current
    /// rules, without the model or the audio. Keeps the voices' names and any
    /// "Speaker ?" line someone named by hand. False when the meeting has no
    /// timeline (transcribed before it was kept).
    @discardableResult
    static func rebuildLines(in folder: URL) throws -> Bool {
        guard let timeline = readTimeline(in: folder), let old = readTranscript(in: folder) else { return false }
        var segments = timeline.segments(names: readSpeakers(in: folder)?.names ?? [:])
        var byHand: [Double: String] = [:]
        for s in old.segments where s.cluster == SegmentBuilder.unsureCluster {
            if let name = s.speaker, !name.isEmpty { byHand[s.start] = name }
        }
        for i in segments.indices where segments[i].cluster == SegmentBuilder.unsureCluster {
            if let name = byHand[(segments[i].start * 1000).rounded() / 1000] { segments[i].speaker = name }
        }
        let file = MeetingTranscriptFile(model: old.model, transcribedAt: old.transcribedAt, segments: segments)
        if file != old { try writeTranscript(file, title: title(for: folder), in: folder) }
        return true
    }

    /// Names the "Speaker ?" lines in [from, to] by hand (nil clears them).
    /// Only those lines: no voice is learned from them.
    static func nameUnsureLines(from: Double, to: Double, as name: String?, in folder: URL) throws {
        guard var transcript = readTranscript(in: folder) else { return }
        let cleaned = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        for i in transcript.segments.indices {
            let s = transcript.segments[i]
            guard s.cluster == SegmentBuilder.unsureCluster, s.start >= from - 0.001, s.end <= to + 0.001 else { continue }
            transcript.segments[i].speaker = cleaned?.isEmpty == false ? cleaned : nil
        }
        try writeTranscript(transcript, title: title(for: folder), in: folder)
    }

    /// Re-labels the transcript from speakers.json.
    static func applySpeakerNames(in folder: URL) throws {
        guard let speakers = readSpeakers(in: folder), let transcript = readTranscript(in: folder) else { return }
        let named = transcript.naming(speakers.names)
        if named != transcript { try writeTranscript(named, title: title(for: folder), in: folder) }
    }
}

/// Everything that changes who a voice belongs to. Each call reads the files,
/// changes them, and writes them back; the app calls these off the main thread.
enum VoiceLibrary {

    enum Target: Equatable {
        case person(UUID)
        case newPerson(String)
    }

    enum LibraryError: LocalizedError {
        case noSuchSpeaker, noSuchPerson, emptyName
        var errorDescription: String? {
            switch self {
            case .noSuchSpeaker: return "That voice is no longer in this meeting."
            case .noSuchPerson: return "That person is no longer in Sensen."
            case .emptyName: return "Type a name."
            }
        }
    }

    /// Says who a voice in a meeting is. Learns the voice, renames the
    /// transcript, then looks again at other meetings' unknown voices.
    /// Returns the person.
    @discardableResult
    static func assign(cluster id: String, in folder: URL, to target: Target, now: Date = Date()) throws -> VoicePerson {
        guard var speakers = MeetingStore.readSpeakers(in: folder),
              let index = speakers.clusters.firstIndex(where: { $0.id == id })
        else { throw LibraryError.noSuchSpeaker }
        var people = PeopleStore.load()

        let personIndex: Int
        switch target {
        case .person(let pid):
            guard let i = people.firstIndex(where: { $0.id == pid }) else { throw LibraryError.noSuchPerson }
            personIndex = i
        case .newPerson(let raw):
            let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { throw LibraryError.emptyName }
            if let i = people.firstIndex(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
                personIndex = i
            } else {
                people.append(VoicePerson(id: UUID(), name: name, embeddings: [], createdAt: now, updatedAt: now))
                personIndex = people.count - 1
            }
        }

        // A voice can be one person per meeting: give the other cluster back.
        let pid = people[personIndex].id
        for j in speakers.clusters.indices where j != index && speakers.clusters[j].personID == pid {
            speakers.clusters[j].personID = nil
            speakers.clusters[j].name = nil
            speakers.clusters[j].how = nil
            speakers.clusters[j].score = nil
        }

        if let embedding = speakers.clusters[index].embedding,
           speakers.clusters[index].personID != pid || speakers.clusters[index].how != .named
        {
            people[personIndex].learn(embedding, at: now)
        }
        speakers.clusters[index].personID = pid
        speakers.clusters[index].name = people[personIndex].name
        speakers.clusters[index].how = .named
        speakers.clusters[index].score = nil

        try PeopleStore.save(people)
        try MeetingStore.writeSpeakers(speakers, in: folder)
        try MeetingStore.applySpeakerNames(in: folder)
        rematchUnknown(except: folder, people: people)
        return people[personIndex]
    }

    static func rename(_ id: UUID, to raw: String) throws {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw LibraryError.emptyName }
        var people = PeopleStore.load()
        guard let i = people.firstIndex(where: { $0.id == id }) else { throw LibraryError.noSuchPerson }
        people[i].name = name
        try PeopleStore.save(people)
        try updateMeetings { cluster in
            guard cluster.personID == id else { return false }
            cluster.name = name
            return true
        }
    }

    /// Folds `source` into `target`: one person, both sets of voice samples.
    static func merge(_ source: UUID, into target: UUID, now: Date = Date()) throws {
        guard source != target else { return }
        var people = PeopleStore.load()
        guard let s = people.firstIndex(where: { $0.id == source }),
              let t = people.firstIndex(where: { $0.id == target })
        else { throw LibraryError.noSuchPerson }
        for e in people[s].embeddings { people[t].learn(e, at: now) }
        let name = people[t].name
        people.remove(at: s)
        try PeopleStore.save(people)
        try updateMeetings { cluster in
            guard cluster.personID == source else { return false }
            cluster.personID = target
            cluster.name = name
            return true
        }
    }

    /// Deletes the person and every voice embedding tied to them, in
    /// people.json and in each meeting. Transcripts keep the name as text.
    static func forget(_ id: UUID) throws {
        var people = PeopleStore.load()
        people.removeAll { $0.id == id }
        try PeopleStore.save(people)
        try updateMeetings { cluster in
            guard cluster.personID == id else { return false }
            cluster.personID = nil
            cluster.embedding = nil
            cluster.score = nil
            return true
        }
    }

    /// How many meetings each person was heard in.
    static func meetingCounts() -> [UUID: Int] {
        var counts: [UUID: Int] = [:]
        for folder in MeetingStore.finishedMeetings() {
            guard let speakers = MeetingStore.readSpeakers(in: folder) else { continue }
            for pid in Set(speakers.clusters.compactMap(\.personID)) { counts[pid, default: 0] += 1 }
        }
        return counts
    }

    /// Matches the still-unknown voices of every meeting against `people`.
    /// Returns the meetings that changed.
    @discardableResult
    static func rematchUnknown(except skip: URL? = nil, people: [VoicePerson]) -> [URL] {
        var changed: [URL] = []
        for folder in MeetingStore.finishedMeetings() where folder.standardizedFileURL != skip?.standardizedFileURL {
            guard var speakers = MeetingStore.readSpeakers(in: folder), !speakers.unknown.isEmpty else { continue }
            let taken = Set(speakers.clusters.compactMap(\.personID))
            let unknown = Dictionary(uniqueKeysWithValues: speakers.unknown.compactMap { c in c.embedding.map { (c.id, $0) } })
            let matches = VoiceMatcher.match(unknown, people: people.filter { !taken.contains($0.id) })
            guard !matches.isEmpty else { continue }
            for i in speakers.clusters.indices {
                guard let m = matches[speakers.clusters[i].id], let p = people.first(where: { $0.id == m.personID })
                else { continue }
                speakers.clusters[i].personID = p.id
                speakers.clusters[i].name = p.name
                speakers.clusters[i].how = .matched
                speakers.clusters[i].score = (m.score * 1000).rounded() / 1000
            }
            if (try? MeetingStore.writeSpeakers(speakers, in: folder)) != nil {
                try? MeetingStore.applySpeakerNames(in: folder)
                changed.append(folder)
            }
        }
        return changed
    }

    private static func updateMeetings(_ change: (inout MeetingSpeakers.Cluster) -> Bool) throws {
        for folder in MeetingStore.finishedMeetings() {
            guard var speakers = MeetingStore.readSpeakers(in: folder) else { continue }
            var touched = false
            for i in speakers.clusters.indices where change(&speakers.clusters[i]) { touched = true }
            guard touched else { continue }
            try MeetingStore.writeSpeakers(speakers, in: folder)
            try MeetingStore.applySpeakerNames(in: folder)
        }
    }
}
