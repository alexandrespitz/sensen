import Foundation

// Voice memory: Sensen remembers the voices of people the user names, on this
// Mac only, so later meetings can label them automatically.
//
//   people.json (app support, 0600, excluded from backup)
//       everyone the user has named, each with a few voice embeddings
//   <meeting>/speakers.json (0600)
//       the voices diarization found on the "them" channel of that meeting,
//       and who each one turned out to be
//
// An embedding is 256 numbers from the speaker model. It cannot be played
// back, but it is biometric data, so it never leaves the Mac and Forget
// deletes it everywhere.

enum VoiceMath {

    static func normalized(_ v: [Float]) -> [Float] {
        let n = v.reduce(0) { $0 + $1 * $1 }.squareRoot()
        return n > 0 ? v.map { $0 / n } : v
    }

    static func cosine(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return -1 }
        var dot: Float = 0, na: Float = 0, nb: Float = 0
        for i in a.indices {
            dot += a[i] * b[i]
            na += a[i] * a[i]
            nb += b[i] * b[i]
        }
        let d = (na * nb).squareRoot()
        return d > 0 ? dot / d : -1
    }

    /// Mean direction of several embeddings.
    static func centroid(_ vectors: [[Float]]) -> [Float] {
        guard let first = vectors.first else { return [] }
        var sum = [Float](repeating: 0, count: first.count)
        for v in vectors where v.count == first.count {
            let u = normalized(v)
            for i in sum.indices { sum[i] += u[i] }
        }
        return normalized(sum)
    }
}

/// Diarization's raw output, tidied.
enum SpeakerClusters {

    /// A voice needs this much speech before Sensen asks who it is or learns it.
    static let minimumSeconds = 3.0

    /// Renames clusters S1, S2… in order of first speech and drops clusters
    /// that never speak.
    static func relabel(
        turns: [SpeakerTurn], embeddings: [String: [Float]]
    ) -> (turns: [SpeakerTurn], embeddings: [String: [Float]]) {
        let sorted = turns.sorted { $0.start < $1.start }
        var names: [String: String] = [:]
        for turn in sorted where names[turn.cluster] == nil {
            names[turn.cluster] = "S\(names.count + 1)"
        }
        let renamed = sorted.map { SpeakerTurn(start: $0.start, end: $0.end, cluster: names[$0.cluster]!) }
        var renamedEmbeddings: [String: [Float]] = [:]
        for (old, new) in names { if let e = embeddings[old] { renamedEmbeddings[new] = e } }
        return (renamed, renamedEmbeddings)
    }

    static func speakingTime(_ turns: [SpeakerTurn]) -> [String: Double] {
        turns.reduce(into: [:]) { $0[$1.cluster, default: 0] += max(0, $1.end - $1.start) }
    }

    /// Up to `length` seconds from the middle of the cluster's longest turn:
    /// the stretch most likely to be that voice alone.
    static func clip(for cluster: String, in turns: [SpeakerTurn], length: Double = 5) -> ClosedRange<Double>? {
        let own = turns.filter { $0.cluster == cluster }
        func span(_ t: SpeakerTurn) -> Double { t.end - t.start }
        guard let longest = own.max(by: { span($0) < span($1) }) else { return nil }
        let duration = longest.end - longest.start
        if duration <= length { return longest.start...longest.end }
        let start = longest.start + (duration - length) / 2
        return start...(start + length)
    }
}

/// Someone the user has named.
struct VoicePerson: Codable, Equatable, Identifiable {
    var id: UUID
    var name: String
    /// One per meeting where the voice was named or matched, newest last.
    var embeddings: [[Float]]
    var createdAt: Date
    var updatedAt: Date

    static let maximumSamples = 20

    var centroid: [Float] { VoiceMath.centroid(embeddings) }

    mutating func learn(_ embedding: [Float], at date: Date = Date()) {
        embeddings.append(VoiceMath.normalized(embedding))
        if embeddings.count > Self.maximumSamples { embeddings.removeFirst(embeddings.count - Self.maximumSamples) }
        updatedAt = date
    }
}

enum VoiceMatcher {

    /// Cosine similarity a voice must reach to be labelled automatically.
    /// Tuned on the speaker model's 256-d embeddings with 12 macOS voices,
    /// two recordings each: the same voice scored 0.88–0.99 against itself,
    /// different voices 0.08–0.72, apart from two pairs that are near-copies
    /// of one synthetic voice. Real people on real calls vary more than `say`
    /// does, so the line sits low in the gap rather than in its middle.
    static let threshold: Float = 0.70
    /// …and must beat the next-closest person by this much, so two people
    /// with similar voices are asked about instead of guessed.
    static let margin: Float = 0.05

    struct Match: Equatable {
        var personID: UUID
        var score: Float
    }

    /// The best person for each cluster, each person used at most once in a
    /// meeting (two voices in one call are two people), strongest first.
    static func match(
        _ clusters: [String: [Float]], people: [VoicePerson],
        threshold: Float = threshold, margin: Float = margin
    ) -> [String: Match] {
        let known = people.filter { !$0.embeddings.isEmpty }
        let centroids = known.map(\.centroid)
        var candidates: [(cluster: String, person: UUID, score: Float)] = []
        for (cluster, embedding) in clusters {
            let scores = zip(known, centroids).map { ($0.id, VoiceMath.cosine(embedding, $1)) }
                .sorted { $0.1 > $1.1 }
            guard let best = scores.first, best.1 >= threshold else { continue }
            if scores.count > 1, best.1 - scores[1].1 < margin { continue }
            candidates.append((cluster, best.0, best.1))
        }
        candidates.sort { $0.score != $1.score ? $0.score > $1.score : $0.cluster < $1.cluster }
        var result: [String: Match] = [:]
        var taken: Set<UUID> = []
        for c in candidates where !taken.contains(c.person) {
            result[c.cluster] = Match(personID: c.person, score: c.score)
            taken.insert(c.person)
        }
        return result
    }
}

/// speakers.json, schema 1.
struct MeetingSpeakers: Codable, Equatable {

    enum How: String, Codable {
        /// Recognised from an earlier meeting.
        case matched
        /// The user said who it is.
        case named
    }

    struct Cluster: Codable, Equatable {
        var id: String
        var seconds: Double
        var clipStart: Double?
        var clipEnd: Double?
        /// Removed when the person is forgotten.
        var embedding: [Float]?
        var personID: UUID?
        var name: String?
        var how: How?
        var score: Float?

        enum CodingKeys: String, CodingKey {
            case id, seconds, clipStart = "clip_start_s", clipEnd = "clip_end_s", embedding
            case personID = "person_id", name, how, score
        }

        /// Long enough to ask about, and nobody yet.
        var isUnknown: Bool {
            personID == nil && name == nil && embedding != nil && seconds >= SpeakerClusters.minimumSeconds
        }
    }

    var schemaVersion = 1
    var clusters: [Cluster]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version", clusters
    }

    var unknown: [Cluster] { clusters.filter(\.isUnknown) }

    /// Cluster id → the name to show (nil: unnamed).
    var names: [String: String?] {
        Dictionary(uniqueKeysWithValues: clusters.map { ($0.id, $0.name) })
    }

    /// The meeting's voices, matched against the people already known.
    static func make(
        turns: [SpeakerTurn], embeddings: [String: [Float]], people: [VoicePerson]
    ) -> MeetingSpeakers {
        let time = SpeakerClusters.speakingTime(turns)
        let ids = time.keys.sorted { (Int($0.dropFirst()) ?? 0) < (Int($1.dropFirst()) ?? 0) }
        // Too little speech to trust a match on.
        let usable = embeddings.filter { (time[$0.key] ?? 0) >= SpeakerClusters.minimumSeconds }
        let matches = VoiceMatcher.match(usable, people: people)
        let byID = Dictionary(uniqueKeysWithValues: people.map { ($0.id, $0) })
        return MeetingSpeakers(clusters: ids.map { id in
            let clip = SpeakerClusters.clip(for: id, in: turns)
            var cluster = Cluster(
                id: id, seconds: ((time[id] ?? 0) * 10).rounded() / 10,
                clipStart: clip?.lowerBound, clipEnd: clip?.upperBound,
                embedding: embeddings[id].map(VoiceMath.normalized))
            if let match = matches[id], let person = byID[match.personID] {
                cluster.personID = person.id
                cluster.name = person.name
                cluster.how = .matched
                cluster.score = (match.score * 1000).rounded() / 1000
            }
            return cluster
        })
    }
}
