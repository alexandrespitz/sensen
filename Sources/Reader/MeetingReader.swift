import Foundation

/// Read-only access to Sensen's meetings folder, for the `sensen` tool and its
/// MCP server.
///
/// This file and everything else in Sources/Reader must never write, move,
/// delete or record anything: it only lists directories and reads files with
/// `Data(contentsOf:)`. A test scans these sources for writing APIs, so keep it
/// that way. The on-disk format is described in docs/meeting-format.md. The
/// types here decode it on their own so the reader doesn't link the app's
/// writing code.
struct MeetingReader {

    /// The Sensen data root: $SENSEN_HOME if set, otherwise
    /// ~/Library/Application Support/Sensen (the same place as AppPaths.root).
    static func defaultRoot(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let home = environment["SENSEN_HOME"], !home.isEmpty {
            return URL(fileURLWithPath: (home as NSString).expandingTildeInPath, isDirectory: true)
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Sensen", isDirectory: true)
    }

    let root: URL
    var meetingsFolder: URL { root.appendingPathComponent("meetings", isDirectory: true) }

    init(root: URL = MeetingReader.defaultRoot()) {
        self.root = root
    }

    // MARK: - Types

    struct Meeting: Equatable, Encodable {
        var id: String
        var start: Date
        var end: Date?
        var durationSeconds: Double?
        var title: String
        var transcriptStatus: String
        var transcriptError: String?
        var hasTranscript: Bool
        var hasAudio: Bool
        var keepAudio: Bool
        var event: Event?
        /// Named speakers in the transcript, in order of first appearance.
        var speakers: [String]

        enum CodingKeys: String, CodingKey {
            case id, start, end, title, event, speakers
            case durationSeconds = "duration_s"
            case transcriptStatus = "transcript_status"
            case transcriptError = "transcript_error"
            case hasTranscript = "has_transcript"
            case hasAudio = "has_audio"
            case keepAudio = "keep_audio"
        }
    }

    /// The calendar event a meeting was recorded for (meta.json "event").
    struct Event: Codable, Equatable {
        struct Person: Codable, Equatable {
            var name: String?
            var email: String?
        }
        var title: String
        var calendarEventID: String?
        var calendar: String?
        var organizer: Person?
        var attendees: [Person]?
        var link: String?

        enum CodingKeys: String, CodingKey {
            case title, calendar, organizer, attendees, link
            case calendarEventID = "calendar_event_id"
        }
    }

    struct Segment: Codable, Equatable {
        var start: Double
        var end: Double
        var channel: String
        var speaker: String?
        var text: String
        var cluster: String?

        enum CodingKeys: String, CodingKey {
            case start = "start_s", end = "end_s", channel, speaker, text, cluster
        }
    }

    struct Match: Equatable, Encodable {
        var meetingID: String
        var timestamp: String
        var startSeconds: Double
        var channel: String
        var speaker: String?
        var line: String

        enum CodingKeys: String, CodingKey {
            case meetingID = "meeting_id", timestamp
            case startSeconds = "start_s"
            case channel, speaker, line
        }
    }

    enum ReadError: Error, CustomStringConvertible, Equatable {
        case noSuchMeeting(String)
        case noTranscript(String)
        case unreadable(String)

        var description: String {
            switch self {
            case .noSuchMeeting(let id): return "No meeting with id \(id)."
            case .noTranscript(let id): return "Meeting \(id) has no transcript yet."
            case .unreadable(let what): return "Could not read \(what)."
            }
        }
    }

    // MARK: - Reading

    /// Finished meetings, newest first. Meetings still recording (under
    /// `inflight/`) are left out.
    func list(limit: Int? = nil) -> [Meeting] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: meetingsFolder, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
        else { return [] }
        let meetings = entries
            .filter { $0.lastPathComponent != "inflight" && isDirectory($0) }
            .compactMap { meeting(in: $0) }
            .sorted { ($0.start, $0.id) > ($1.start, $1.id) }
        if let limit, limit >= 0 { return Array(meetings.prefix(limit)) }
        return meetings
    }

    /// transcript.md, as Sensen wrote it.
    func markdown(id: String) throws -> String {
        let folder = try folder(for: id)
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("transcript.md")),
              let text = String(data: data, encoding: .utf8)
        else { throw ReadError.noTranscript(id) }
        return text
    }

    /// transcript.json, byte for byte.
    func transcriptJSON(id: String) throws -> Data {
        let folder = try folder(for: id)
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("transcript.json"))
        else { throw ReadError.noTranscript(id) }
        return data
    }

    func segments(id: String) throws -> [Segment] {
        struct File: Decodable { var segments: [Segment] }
        let data = try transcriptJSON(id: id)
        guard let file = try? JSONDecoder().decode(File.self, from: data) else {
            throw ReadError.unreadable("the transcript of \(id)")
        }
        return file.segments
    }

    /// Case-insensitive search across every transcript, newest meeting first,
    /// lines in time order within a meeting.
    func search(_ text: String, limit: Int? = nil) -> [Match] {
        let needle = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return [] }
        var matches: [Match] = []
        for meeting in list() where meeting.hasTranscript {
            guard let segments = try? segments(id: meeting.id) else { continue }
            for segment in segments where segment.text.range(
                of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil {
                let stamp = Self.timestamp(segment.start)
                matches.append(Match(
                    meetingID: meeting.id, timestamp: stamp, startSeconds: segment.start,
                    channel: segment.channel, speaker: segment.speaker,
                    line: "[\(stamp)] \(Self.label(segment)): \(segment.text)"))
                if let limit, matches.count >= limit { return matches }
            }
        }
        return matches
    }

    // MARK: - Helpers

    /// Rejects ids that could step outside the meetings folder.
    func folder(for id: String) throws -> URL {
        guard !id.isEmpty, !id.contains("/"), !id.hasPrefix("."), id != "inflight" else {
            throw ReadError.noSuchMeeting(id)
        }
        let folder = meetingsFolder.appendingPathComponent(id, isDirectory: true)
        guard isDirectory(folder) else { throw ReadError.noSuchMeeting(id) }
        return folder
    }

    private func meeting(in folder: URL) -> Meeting? {
        struct Meta: Decodable {
            var id: String?
            var start: String
            var end: String?
            var durationSeconds: Double?
            var transcriptStatus: String?
            var transcriptError: String?
            var keepAudio: Bool?
            var event: Event?
            var title: String?
            enum CodingKeys: String, CodingKey {
                case id, start, end, event, title
                case durationSeconds = "duration_s"
                case transcriptStatus = "transcript_status"
                case transcriptError = "transcript_error"
                case keepAudio = "keep_audio"
            }
        }
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("meta.json")),
              let meta = try? JSONDecoder().decode(Meta.self, from: data),
              let start = Self.parseDate(meta.start)
        else { return nil }
        let id = folder.lastPathComponent
        let fm = FileManager.default
        let hasTranscript = fm.fileExists(atPath: folder.appendingPathComponent("transcript.json").path)
        return Meeting(
            id: id, start: start, end: meta.end.flatMap(Self.parseDate),
            durationSeconds: meta.durationSeconds,
            title: meta.title ?? meta.event?.title ?? title(in: folder, start: start),
            transcriptStatus: meta.transcriptStatus ?? "none",
            transcriptError: meta.transcriptError,
            hasTranscript: hasTranscript,
            hasAudio: fm.fileExists(atPath: folder.appendingPathComponent("audio.wav").path),
            keepAudio: meta.keepAudio ?? false,
            event: meta.event,
            speakers: hasTranscript ? speakerNames(in: folder) : [])
    }

    private func speakerNames(in folder: URL) -> [String] {
        struct File: Decodable { var segments: [Segment] }
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("transcript.json")),
              let file = try? JSONDecoder().decode(File.self, from: data) else { return [] }
        var seen: [String] = []
        for name in file.segments.compactMap(\.speaker) where !seen.contains(name) { seen.append(name) }
        return seen
    }

    /// The transcript's own heading if there is one, else one made from the start time.
    private func title(in folder: URL, start: Date) -> String {
        if let data = try? Data(contentsOf: folder.appendingPathComponent("transcript.md")),
           let text = String(data: data, encoding: .utf8),
           let first = text.split(separator: "\n", maxSplits: 1).first,
           first.hasPrefix("# ") {
            return String(first.dropFirst(2)).trimmingCharacters(in: .whitespaces)
        }
        let f = DateFormatter()
        f.dateStyle = .long
        f.timeStyle = .short
        return "Meeting — \(f.string(from: start))"
    }

    private func isDirectory(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }

    static func parseDate(_ string: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: string) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: string)
    }

    static func formatDate(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: date)
    }

    static func timestamp(_ seconds: Double) -> String {
        let total = max(0, Int(seconds))
        return String(format: "%02d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
    }

    /// A "them" line nobody could be given (SegmentBuilder.unsureCluster;
    /// this target is built without the app's code).
    static let unsureCluster = "S?"

    /// The speaker's name when the transcript has one, else Me / Them.
    static func label(_ segment: Segment) -> String {
        if let name = segment.speaker, !name.isEmpty { return name }
        if segment.cluster == unsureCluster { return "Speaker ?" }
        if let cluster = segment.cluster, let n = Int(cluster.dropFirst()) { return "Speaker \(n)" }
        return label(segment.channel)
    }

    static func label(_ channel: String) -> String {
        switch channel {
        case "me": return "Me"
        case "them": return "Them"
        default: return channel
        }
    }

    static func duration(_ seconds: Double?) -> String {
        guard let seconds else { return "—" }
        let total = Int(seconds.rounded())
        return total >= 3600
            ? String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
            : String(format: "%d:%02d", total / 60, total % 60)
    }

    /// One encoder for every --json output and MCP result: ISO 8601 dates
    /// with milliseconds, sorted keys.
    static func jsonData<T: Encodable>(_ value: T) throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        e.dateEncodingStrategy = .custom { date, encoder in
            var c = encoder.singleValueContainer()
            try c.encode(formatDate(date))
        }
        return try e.encode(value)
    }
}
