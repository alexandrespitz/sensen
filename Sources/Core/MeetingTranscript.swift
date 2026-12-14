import CryptoKit
import Foundation

// Meeting transcription, the parts that do not need the model: cutting a
// channel into windows, stitching the windows' tokens back together, turning
// tokens into segments, merging the two channels, and rendering the files.
// The model itself sits behind `SpeechEngine`.

enum MeetingChannel: String, Codable, CaseIterable {
    case me, them

    var label: String { self == .me ? "Me" : "Them" }
}

/// One recognised token (a word or word piece). Times in seconds, relative to
/// the audio the engine was given. A leading space marks the start of a word.
struct TimedToken: Equatable {
    var text: String
    var start: Double
    var end: Double
}

struct TranscriptSegment: Equatable {
    var start: Double
    var end: Double
    var channel: MeetingChannel
    var text: String
    /// The diarization cluster ("S1", "S2"…) on the "them" channel.
    var cluster: String? = nil
    /// The person's name, once known.
    var speaker: String? = nil
}

/// A stretch of one voice on the "them" channel, from diarization.
struct SpeakerTurn: Equatable {
    var start: Double
    var end: Double
    var cluster: String
}

struct TranscriptModel: Codable, Equatable {
    var name: String
    var version: String
    var hash: String
}

/// The speech model, as the meeting pipeline sees it.
protocol SpeechEngine {
    var model: TranscriptModel { get }
    /// Transcribes up to ~30 s of 16 kHz mono audio.
    func transcribeWindow(_ samples: [Float]) async throws -> [TimedToken]
}

// MARK: - Windows

/// Cuts a long channel into ~30 s windows, each ending at the quietest moment
/// in its last few seconds so words are rarely split. Neighbouring windows
/// overlap by `overlap` on each side of the cut; every token is then kept only
/// by the window that owns its start time, which removes the duplicates the
/// overlap creates.
enum MeetingChunker {

    struct Window: Equatable {
        /// The audio handed to the model, in samples.
        var audio: Range<Int>
        /// The part of the timeline this window is responsible for.
        var owned: Range<Int>
    }

    static let sampleRate = 16000

    static func windows(
        for samples: [Float],
        target: Int = 30 * 16000,
        searchFrom: Int = 24 * 16000,
        overlap: Int = 8000,
        frame: Int = 1600
    ) -> [Window] {
        let count = samples.count
        guard count > 0 else { return [] }
        var cuts: [Int] = []
        var start = 0
        while count - start > target {
            cuts.append(quietestPoint(in: samples, from: start + searchFrom, to: start + target, frame: frame))
            start = cuts.last!
        }

        var windows: [Window] = []
        var ownedStart = 0
        for cut in cuts + [count] {
            let audio = max(0, ownedStart - overlap)..<min(count, cut + overlap)
            windows.append(Window(audio: audio, owned: ownedStart..<cut))
            ownedStart = cut
        }
        return windows
    }

    /// Middle of the lowest-energy frame in [from, to).
    static func quietestPoint(in samples: [Float], from: Int, to: Int, frame: Int) -> Int {
        var best = to
        var bestEnergy = Float.greatestFiniteMagnitude
        var position = from
        while position + frame <= min(to, samples.count) {
            var energy: Float = 0
            for i in position..<(position + frame) { energy += samples[i] * samples[i] }
            if energy < bestEnergy {
                bestEnergy = energy
                best = position + frame / 2
            }
            position += frame
        }
        return best
    }

    /// Digital silence (or close to it) is not worth sending to the model.
    static func isSilent(_ samples: ArraySlice<Float>, threshold: Float = 0.000_5) -> Bool {
        guard !samples.isEmpty else { return true }
        var sum: Float = 0
        for s in samples { sum += s * s }
        return (sum / Float(samples.count)).squareRoot() < threshold
    }

    /// Shifts a window's tokens onto the channel's timeline and keeps only the
    /// ones whose start falls inside the window's own range.
    static func ownedTokens(_ tokens: [TimedToken], window: Window) -> [TimedToken] {
        let offset = Double(window.audio.lowerBound) / Double(sampleRate)
        let lower = Double(window.owned.lowerBound) / Double(sampleRate)
        let upper = Double(window.owned.upperBound) / Double(sampleRate)
        return tokens.compactMap { token in
            let start = token.start + offset
            guard start >= lower, start < upper else { return nil }
            return TimedToken(text: token.text, start: start, end: token.end + offset)
        }
    }
}

// MARK: - Segments

enum SegmentBuilder {

    /// A pause this long starts a new segment.
    static let pause = 0.8
    /// Segments longer than this break at the next word.
    static let maximumLength = 15.0
    /// A stray mark this long after the words before it is dropped instead of
    /// attached: it is more likely noise than the end of their sentence.
    static let strayMarkLimit = 3.0
    /// The cluster of a "them" line diarization heard no voice in and that
    /// could not be given to anyone: shown as "Speaker ?", named line by line.
    static let unsureCluster = "S?"
    /// A voiceless line between two turns of one voice, each at most this far
    /// away, is that voice's.
    static let sandwichGap = 5.0
    /// A voiceless line is the voice's when it is the only one this close.
    static let nearbyWindow = 30.0

    /// With `turns`, a segment also breaks where the voice changes (at a word
    /// boundary), and each segment carries the cluster it mostly belongs to.
    static func segments(
        from tokens: [TimedToken], channel: MeetingChannel, turns: [SpeakerTurn] = []
    ) -> [TranscriptSegment] {
        var segments: [TranscriptSegment] = []
        var current: [TimedToken] = []
        var currentCluster: String?

        func close() {
            guard let first = current.first, let last = current.last else { return }
            let text = normalize(current.map(\.text).joined())
            if !text.isEmpty && !isPunctuationOnly(text) {
                var segment = TranscriptSegment(start: first.start, end: last.end, channel: channel, text: text)
                if !turns.isEmpty { segment.cluster = dominantCluster(start: first.start, end: last.end, turns: turns) }
                segments.append(segment)
            }
            current = []
        }

        for token in tokens.sorted(by: { $0.start < $1.start }) {
            // A lone "?" or "." belongs to the words before it, however long
            // the pause: on its own it is a line nobody can be given.
            if isPunctuationOnly(token.text) {
                if let last = current.last, token.start - last.end <= strayMarkLimit { current.append(token) }
                continue
            }
            let startsWord = token.text.hasPrefix(" ")
            let cluster = turns.isEmpty ? nil : clusterAt(token, turns: turns)
            if let last = current.last, let first = current.first {
                let gap = token.start - last.end
                let sentenceEnded = last.text.last.map { ".?!".contains($0) } ?? false
                let voiceChanged = startsWord && cluster != nil && currentCluster != nil && cluster != currentCluster
                if gap > pause
                    || voiceChanged
                    || (startsWord && sentenceEnded)
                    || (startsWord && token.start - first.start > maximumLength)
                {
                    close()
                }
            }
            if current.isEmpty || (startsWord && cluster != nil) { currentCluster = cluster ?? currentCluster }
            current.append(token)
        }
        close()
        return turns.isEmpty ? segments : fillVoiceless(segments, turns: turns)
    }

    /// Gives each line diarization heard no voice in (a short, quiet "okay"
    /// under the other side's speech, typically) to the voice around it when
    /// that is clear, else marks it `unsureCluster`.
    static func fillVoiceless(_ segments: [TranscriptSegment], turns: [SpeakerTurn]) -> [TranscriptSegment] {
        let sorted = turns.sorted { $0.start < $1.start }
        return segments.map { segment in
            guard segment.cluster == nil else { return segment }
            var filled = segment
            filled.cluster = inferredCluster(start: segment.start, end: segment.end, turns: sorted) ?? unsureCluster
            return filled
        }
    }

    /// The voice a voiceless stretch most likely belongs to, or nil if unclear:
    /// the same voice just before and just after it, or the only voice nearby.
    static func inferredCluster(start: Double, end: Double, turns: [SpeakerTurn]) -> String? {
        let middle = (start + end) / 2
        let before = turns.filter { $0.end <= middle }.max { $0.end < $1.end }
        let after = turns.filter { $0.start >= middle }.min { $0.start < $1.start }
        if let before, let after, before.cluster == after.cluster,
           start - before.end <= sandwichGap, after.start - end <= sandwichGap
        {
            return before.cluster
        }
        let nearby = Set(turns.filter { $0.end >= start - nearbyWindow && $0.start <= end + nearbyWindow }.map(\.cluster))
        return nearby.count == 1 ? nearby.first : nil
    }

    /// True for text made only of punctuation or symbols, like "?" or " .".
    static func isPunctuationOnly(_ text: String) -> Bool {
        let scalars = text.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) }
        return !scalars.isEmpty
            && scalars.allSatisfy { CharacterSet.punctuationCharacters.contains($0) || CharacterSet.symbols.contains($0) }
    }

    /// The turn under a token's middle, else the nearest one within half a second.
    static func clusterAt(_ token: TimedToken, turns: [SpeakerTurn]) -> String? {
        let t = (token.start + token.end) / 2
        if let hit = turns.first(where: { $0.start <= t && t < $0.end }) { return hit.cluster }
        let nearest = turns.min { distance(t, $0) < distance(t, $1) }
        return nearest.flatMap { distance(t, $0) <= 0.5 ? $0.cluster : nil }
    }

    /// The cluster that covers most of [start, end].
    static func dominantCluster(start: Double, end: Double, turns: [SpeakerTurn]) -> String? {
        var overlap: [String: Double] = [:]
        for turn in turns {
            let o = min(end, turn.end) - max(start, turn.start)
            if o > 0 { overlap[turn.cluster, default: 0] += o }
        }
        if let best = overlap.max(by: { ($0.value, $1.key) < ($1.value, $0.key) }) { return best.key }
        return clusterAt(TimedToken(text: "", start: start, end: end), turns: turns)
    }

    private static func distance(_ t: Double, _ turn: SpeakerTurn) -> Double {
        t < turn.start ? turn.start - t : (t >= turn.end ? t - turn.end : 0)
    }

    static func normalize(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Both channels in one list, by start time ("me" first on a tie).
    static func merge(_ lists: [TranscriptSegment]...) -> [TranscriptSegment] {
        lists.flatMap { $0 }.sorted {
            if $0.start != $1.start { return $0.start < $1.start }
            if $0.channel != $1.channel { return $0.channel == .me }
            return $0.end < $1.end
        }
    }
}

// MARK: - Pipeline

enum MeetingTranscriber {

    /// Transcribes one channel window by window. `between` runs before each
    /// window: the app uses it to let dictation go first.
    static func transcribe(
        _ samples: [Float],
        channel: MeetingChannel,
        engine: SpeechEngine,
        between: () async -> Void = {},
        progress: (Double) -> Void = { _ in }
    ) async throws -> [TranscriptSegment] {
        let tokens = try await tokens(samples, engine: engine, between: between, progress: progress)
        return SegmentBuilder.segments(from: tokens, channel: channel)
    }

    /// The channel's tokens on its own timeline, before they become segments
    /// (so diarization can shape the segments of the "them" channel).
    static func tokens(
        _ samples: [Float],
        engine: SpeechEngine,
        between: () async -> Void = {},
        progress: (Double) -> Void = { _ in }
    ) async throws -> [TimedToken] {
        var tokens: [TimedToken] = []
        let windows = MeetingChunker.windows(for: samples)
        for (i, window) in windows.enumerated() {
            progress(Double(i) / Double(windows.count))
            let audio = samples[window.audio]
            guard !MeetingChunker.isSilent(audio) else { continue }
            await between()
            var chunk = Array(audio)
            // The model needs at least a second to say anything useful.
            if chunk.count < 16000 { chunk += [Float](repeating: 0, count: 16000 - chunk.count) }
            let found = try await engine.transcribeWindow(chunk)
            tokens += MeetingChunker.ownedTokens(found, window: window)
        }
        return tokens
    }
}

// MARK: - Timeline

/// timeline.json: what the model and the diarizer found, before it became
/// lines. Kept so the lines can be rebuilt (when the line rules improve)
/// without the slow passes, and without the audio, which is deleted after a while.
struct MeetingTimeline: Codable, Equatable {

    struct Token: Codable, Equatable {
        var text: String
        var start: Double
        var end: Double
        enum CodingKeys: String, CodingKey { case text = "t", start = "s", end = "e" }
    }

    struct Turn: Codable, Equatable {
        var start: Double
        var end: Double
        var cluster: String
        enum CodingKeys: String, CodingKey { case start = "s", end = "e", cluster = "c" }
    }

    var schemaVersion = 1
    var me: [Token]
    var them: [Token]
    /// Voices on the "them" channel; nil when diarization did not run or failed.
    var turns: [Turn]?

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version", me, them, turns
    }

    init(me: [TimedToken], them: [TimedToken], turns: [SpeakerTurn]?) {
        func round(_ t: Double) -> Double { (t * 1000).rounded() / 1000 }
        self.me = me.map { Token(text: $0.text, start: round($0.start), end: round($0.end)) }
        self.them = them.map { Token(text: $0.text, start: round($0.start), end: round($0.end)) }
        self.turns = turns?.map { Turn(start: round($0.start), end: round($0.end), cluster: $0.cluster) }
    }

    var meTokens: [TimedToken] { me.map { TimedToken(text: $0.text, start: $0.start, end: $0.end) } }
    var themTokens: [TimedToken] { them.map { TimedToken(text: $0.text, start: $0.start, end: $0.end) } }
    var speakerTurns: [SpeakerTurn] { (turns ?? []).map { SpeakerTurn(start: $0.start, end: $0.end, cluster: $0.cluster) } }

    /// Both channels as lines, by the current rules. `names` puts names on
    /// the "them" voices (cluster id → name).
    func segments(names: [String: String?] = [:]) -> [TranscriptSegment] {
        let me = SegmentBuilder.segments(from: meTokens, channel: .me)
        var them = SegmentBuilder.segments(from: themTokens, channel: .them, turns: speakerTurns)
        for i in them.indices { if let c = them[i].cluster, let n = names[c] { them[i].speaker = n } }
        return SegmentBuilder.merge(me, them)
    }
}

// MARK: - Files

/// transcript.json, schema 1.
struct MeetingTranscriptFile: Codable, Equatable {

    struct Segment: Codable, Equatable {
        var start: Double
        var end: Double
        var channel: MeetingChannel
        var speaker: String?
        var text: String
        /// Diarization cluster on the "them" channel ("S1"…), when known.
        var cluster: String? = nil

        enum CodingKeys: String, CodingKey {
            case start = "start_s", end = "end_s", channel, speaker, text, cluster
        }

        // Written out explicitly so "speaker": null is always present.
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(start, forKey: .start)
            try c.encode(end, forKey: .end)
            try c.encode(channel, forKey: .channel)
            try c.encode(speaker, forKey: .speaker)
            try c.encode(text, forKey: .text)
            try c.encodeIfPresent(cluster, forKey: .cluster)
        }

        /// The name, else "Speaker 2" for an unnamed voice, "Speaker ?" for
        /// a line nobody could be given, else Me / Them.
        var label: String {
            if let speaker, !speaker.isEmpty { return speaker }
            if cluster == SegmentBuilder.unsureCluster { return "Speaker ?" }
            if let cluster, let n = Int(cluster.dropFirst()) { return "Speaker \(n)" }
            return channel.label
        }
    }

    var schemaVersion = 1
    var model: TranscriptModel
    var transcribedAt: Date
    var segments: [Segment]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version", model, transcribedAt = "transcribed_at", segments
    }

    init(model: TranscriptModel, transcribedAt: Date, segments: [TranscriptSegment]) {
        self.model = model
        self.transcribedAt = transcribedAt
        self.segments = segments.map {
            Segment(start: Self.ms($0.start), end: Self.ms($0.end), channel: $0.channel, speaker: $0.speaker,
                    text: $0.text, cluster: $0.cluster)
        }
    }

    private static func ms(_ seconds: Double) -> Double { (seconds * 1000).rounded() / 1000 }

    func jsonData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let formatter = ISO8601DateFormatter()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var c = encoder.singleValueContainer()
            try c.encode(formatter.string(from: date))
        }
        return try encoder.encode(self)
    }

    /// "# Meeting …" then one line per segment: "[00:03:12] Me: …".
    func markdown(title: String) -> String {
        var lines = ["# \(title)", ""]
        for segment in segments {
            lines.append("[\(Self.timestamp(segment.start))] \(segment.label): \(segment.text)")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    static func timestamp(_ seconds: Double) -> String {
        let total = max(0, Int(seconds))
        return String(format: "%02d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
    }

    /// Puts names on the "them" segments: cluster id → name (nil clears it).
    func naming(_ names: [String: String?]) -> MeetingTranscriptFile {
        var copy = self
        for i in copy.segments.indices {
            guard let cluster = copy.segments[i].cluster, let name = names[cluster] else { continue }
            copy.segments[i].speaker = name
        }
        return copy
    }
}

extension ModelIntegrity {
    /// One hash for the whole pinned model: SHA-256 over the sorted
    /// "path=hash" lines. Recorded in every transcript.
    static var fingerprint: String {
        let lines = expected.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "\n")
        return SHA256.hash(data: Data(lines.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static var transcriptModel: TranscriptModel {
        TranscriptModel(name: modelRepository, version: "pinned \(pinnedOn)", hash: fingerprint)
    }
}

/// Watches the first minute of the "them" channel. If it is pure digital
/// silence the whole way, macOS has probably not allowed system-audio
/// recording, which it reports in no other way.
struct SilenceWatch {
    static let window = 60 * 16000

    private(set) var framesSeen = 0
    private(set) var heardSomething = false
    private(set) var verdictGiven = false

    /// Feed each run of channel samples in order. Returns true exactly once:
    /// when a full minute has passed without a single non-zero sample.
    mutating func observe<S: Sequence>(_ samples: S) -> Bool where S.Element == Int16 {
        guard !verdictGiven else { return false }
        for s in samples where framesSeen < Self.window {
            framesSeen += 1
            if s != 0 { heardSomething = true }
        }
        if heardSomething {
            verdictGiven = true
            return false
        }
        if framesSeen >= Self.window {
            verdictGiven = true
            return true
        }
        return false
    }
}
