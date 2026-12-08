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

    static func segments(from tokens: [TimedToken], channel: MeetingChannel) -> [TranscriptSegment] {
        var segments: [TranscriptSegment] = []
        var current: [TimedToken] = []

        func close() {
            guard let first = current.first, let last = current.last else { return }
            let text = normalize(current.map(\.text).joined())
            if !text.isEmpty {
                segments.append(TranscriptSegment(start: first.start, end: last.end, channel: channel, text: text))
            }
            current = []
        }

        for token in tokens.sorted(by: { $0.start < $1.start }) {
            if let last = current.last, let first = current.first {
                let startsWord = token.text.hasPrefix(" ")
                let gap = token.start - last.end
                let sentenceEnded = last.text.last.map { ".?!".contains($0) } ?? false
                if gap > pause
                    || (startsWord && sentenceEnded)
                    || (startsWord && token.start - first.start > maximumLength)
                {
                    close()
                }
            }
            current.append(token)
        }
        close()
        return segments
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
        between: () async -> Void = {}
    ) async throws -> [TranscriptSegment] {
        var tokens: [TimedToken] = []
        for window in MeetingChunker.windows(for: samples) {
            let audio = samples[window.audio]
            guard !MeetingChunker.isSilent(audio) else { continue }
            await between()
            var chunk = Array(audio)
            // The model needs at least a second to say anything useful.
            if chunk.count < 16000 { chunk += [Float](repeating: 0, count: 16000 - chunk.count) }
            let found = try await engine.transcribeWindow(chunk)
            tokens += MeetingChunker.ownedTokens(found, window: window)
        }
        return SegmentBuilder.segments(from: tokens, channel: channel)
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

        enum CodingKeys: String, CodingKey {
            case start = "start_s", end = "end_s", channel, speaker, text
        }

        // Written out explicitly so "speaker": null is always present.
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(start, forKey: .start)
            try c.encode(end, forKey: .end)
            try c.encode(channel, forKey: .channel)
            try c.encode(speaker, forKey: .speaker)
            try c.encode(text, forKey: .text)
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
            Segment(start: Self.ms($0.start), end: Self.ms($0.end), channel: $0.channel, speaker: nil, text: $0.text)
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
            lines.append("[\(Self.timestamp(segment.start))] \(segment.channel.label): \(segment.text)")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    static func timestamp(_ seconds: Double) -> String {
        let total = max(0, Int(seconds))
        return String(format: "%02d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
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
