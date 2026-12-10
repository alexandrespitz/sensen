import Foundation

/// Where meetings live on disk, their meta.json, and recovery of meetings a
/// crash or force-quit left behind.
///
///   meetings/inflight/<id>/audio.wav   while recording (streamed to disk)
///   meetings/<id>/audio.wav            after stop, or after recovery
///   meetings/<id>/meta.json
///
/// `<id>` is the local start time, `yyyy-MM-dd_HHmm`, with `-2`, `-3`… added
/// when two meetings start in the same minute.
enum MeetingStore {

    static let audioFileName = "audio.wav"
    static let metaFileName = "meta.json"
    static let channelNames = ["me", "them"]

    struct Meta: Codable, Equatable {
        var schemaVersion = 1
        var id: String
        var start: Date
        var end: Date?
        var durationSeconds: Double?
        var appVersion: String
        var channels: [String] = MeetingStore.channelNames
        /// Set when the meeting was rebuilt by recovery rather than stopped.
        var recovered: Bool?
        var transcriptStatus: TranscriptStatus?
        /// Why transcription failed, when it did.
        var transcriptError: String?
        /// Set once the audio has been removed under the retention setting.
        var audioDeleted: Bool?
        /// Pinned with "Keep audio": exempt from audio retention.
        var keepAudio: Bool?
        /// The calendar event this meeting was recorded for, if any.
        var event: MeetingEvent?
        /// Typed by the user; wins over the event's title.
        var title: String?

        enum CodingKeys: String, CodingKey {
            case schemaVersion = "schema_version"
            case id, start, end
            case durationSeconds = "duration_s"
            case appVersion = "app_version"
            case channels, recovered
            case transcriptStatus = "transcript_status"
            case transcriptError = "transcript_error"
            case audioDeleted = "audio_deleted"
            case keepAudio = "keep_audio"
            case event, title
        }
    }

    enum TranscriptStatus: String, Codable {
        case pending, done, failed
    }

    static let transcriptJSONName = "transcript.json"
    static let transcriptMarkdownName = "transcript.md"
    /// Reserved for user corrections; documented in docs/meeting-format.md,
    /// not written yet.
    static let correctionsFileName = "corrections.jsonl"

    /// A meeting being recorded.
    struct Session {
        var id: String
        var folder: URL
        var audioURL: URL { folder.appendingPathComponent(MeetingStore.audioFileName) }
        var start: Date
    }

    static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    }

    static func baseID(for date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd_HHmm"
        return f.string(from: date)
    }

    /// First free id for `date`, checking both finished and in-flight meetings.
    static func uniqueID(for date: Date, fm: FileManager = .default) -> String {
        let base = baseID(for: date)
        var candidate = base
        var n = 2
        while fm.fileExists(atPath: AppPaths.meetings.appendingPathComponent(candidate).path)
            || fm.fileExists(atPath: AppPaths.meetingsInflight.appendingPathComponent(candidate).path)
        {
            candidate = "\(base)-\(n)"
            n += 1
        }
        return candidate
    }

    /// Creates `inflight/<id>/` and a first meta.json (no end yet), so even a
    /// meeting that crashes in its first second knows when it started.
    static func begin(at start: Date = Date(), event: MeetingEvent? = nil) throws -> Session {
        AppPaths.ensure()
        let id = uniqueID(for: start)
        let folder = AppPaths.meetingsInflight.appendingPathComponent(id, isDirectory: true)
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var meta = Meta(id: id, start: start, appVersion: appVersion)
        meta.event = event
        try writeMeta(meta, in: folder)
        return Session(id: id, folder: folder, start: start)
    }

    /// Writes the final meta.json and moves the meeting out of `inflight/`.
    @discardableResult
    static func finish(_ session: Session, end: Date, durationSeconds: Double) throws -> URL {
        // Keep whatever was recorded at the start (the calendar event).
        var meta = readMeta(in: session.folder) ?? Meta(id: session.id, start: session.start, appVersion: appVersion)
        meta.end = end
        meta.durationSeconds = durationSeconds
        try writeMeta(meta, in: session.folder)
        return try moveOutOfInflight(session.folder)
    }

    // MARK: - Transcription status

    /// The allowed moves: anything can be queued (again), and only a queued
    /// meeting can finish or fail.
    static func canMove(from old: TranscriptStatus?, to new: TranscriptStatus) -> Bool {
        switch new {
        case .pending: return true
        case .done, .failed: return old == .pending
        }
    }

    /// Records a status change in meta.json. Returns false (and changes
    /// nothing) for a move `canMove` does not allow, or a missing meta.json.
    @discardableResult
    static func setTranscriptStatus(_ status: TranscriptStatus, error: String? = nil, in folder: URL) -> Bool {
        guard var meta = readMeta(in: folder), canMove(from: meta.transcriptStatus, to: status) else {
            return false
        }
        meta.transcriptStatus = status
        meta.transcriptError = status == .failed ? (error ?? "unknown error") : nil
        do {
            try writeMeta(meta, in: folder)
            return true
        } catch {
            return false
        }
    }

    /// Pins or unpins a meeting's audio against retention.
    @discardableResult
    static func setKeepAudio(_ keep: Bool, in folder: URL) -> Bool {
        guard var meta = readMeta(in: folder) else { return false }
        meta.keepAudio = keep ? true : nil
        return (try? writeMeta(meta, in: folder)) != nil
    }

    /// Renames a meeting. An empty title goes back to the event's, or none.
    @discardableResult
    static func setTitle(_ title: String, in folder: URL) -> Bool {
        guard var meta = readMeta(in: folder) else { return false }
        let title = title.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        meta.title = title.isEmpty || title == meta.event?.title ? nil : title
        guard (try? writeMeta(meta, in: folder)) != nil else { return false }
        // transcript.md carries the title as its heading.
        if let transcript = readTranscript(in: folder) {
            try? writeTranscript(transcript, title: Self.title(for: folder), in: folder)
        }
        return true
    }

    /// Finished meetings whose transcript is not done yet: never queued
    /// (no status), or queued when the app last quit (pending).
    static func awaitingTranscription() -> [URL] {
        finishedMeetings().filter { folder in
            guard let meta = readMeta(in: folder), meta.audioDeleted != true else { return false }
            return meta.transcriptStatus == nil || meta.transcriptStatus == .pending
        }
    }

    /// Every meeting folder outside inflight/, oldest first.
    static func finishedMeetings() -> [URL] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: AppPaths.meetings, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
        else { return [] }
        return entries
            .filter { $0.lastPathComponent != AppPaths.meetingsInflight.lastPathComponent }
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// Writes transcript.json and transcript.md into the meeting folder.
    static func writeTranscript(_ file: MeetingTranscriptFile, title: String, in folder: URL) throws {
        let json = folder.appendingPathComponent(transcriptJSONName)
        try file.jsonData().write(to: json, options: .atomic)
        AppPaths.protectFile(json)
        let md = folder.appendingPathComponent(transcriptMarkdownName)
        try Data(file.markdown(title: title).utf8).write(to: md, options: .atomic)
        AppPaths.protectFile(md)
    }

    // MARK: - Audio retention

    /// The meetings whose audio is due for deletion. Only transcribed meetings
    /// qualify: audio is never removed before its transcript exists.
    static func audioDueForDeletion(
        _ metas: [(folder: URL, meta: Meta)], now: Date, days: Int = AudioRetention.days
    ) -> [URL] {
        let cutoff = now.addingTimeInterval(-Double(days) * 86_400)
        return metas.compactMap { entry in
            let ended = entry.meta.end ?? entry.meta.start
            guard entry.meta.transcriptStatus == .done, entry.meta.audioDeleted != true,
                  entry.meta.keepAudio != true, ended < cutoff
            else { return nil }
            return entry.folder
        }
    }

    /// Deletes the audio of transcribed meetings older than 30 days, unless
    /// pinned. Returns how many recordings were removed.
    @discardableResult
    static func pruneAudio(now: Date = Date()) -> Int {
        let metas = finishedMeetings().compactMap { folder in readMeta(in: folder).map { (folder, $0) } }
        var removed = 0
        for folder in audioDueForDeletion(metas, now: now) {
            let audio = folder.appendingPathComponent(audioFileName)
            guard (try? FileManager.default.removeItem(at: audio)) != nil
                || !FileManager.default.fileExists(atPath: audio.path),
                var meta = readMeta(in: folder)
            else { continue }
            meta.audioDeleted = true
            try? writeMeta(meta, in: folder)
            removed += 1
        }
        if removed > 0 { Log.info("Removed audio of \(removed) transcribed meeting(s) past \(AudioRetention.days) days") }
        return removed
    }

    /// Pins every meeting that still has its audio. Used once, by the
    /// retention migration.
    static func pinAllAudio() -> Int {
        var pinned = 0
        for folder in finishedMeetings() {
            guard let meta = readMeta(in: folder), meta.audioDeleted != true, meta.keepAudio != true else { continue }
            if setKeepAudio(true, in: folder) { pinned += 1 }
        }
        return pinned
    }

    // MARK: - Recovery

    struct Recovered {
        var id: String
        var folder: URL
        var durationSeconds: Double
        var note: String
    }

    /// Repairs and keeps every meeting still in `inflight/`. Only safe while no
    /// meeting is recording, i.e. at launch, under the single-instance lock.
    /// Nothing is ever deleted: unreadable audio is kept as-is, with a note.
    static func recoverAbandoned() -> [Recovered] {
        let fm = FileManager.default
        guard let folders = try? fm.contentsOfDirectory(
            at: AppPaths.meetingsInflight, includingPropertiesForKeys: [.creationDateKey],
            options: [.skipsHiddenFiles])
        else { return [] }

        var recovered: [Recovered] = []
        for folder in folders.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
        where (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            let audio = folder.appendingPathComponent(audioFileName)
            var duration = 0.0
            var note: String
            switch WavRecovery.probe(audio, channels: [2]) {
            case .usable(let probe):
                WavRecovery.repair(audio, channels: [2])
                AppPaths.protectFile(audio)
                duration = probe.duration
                note = probe.needsRepair ? "repaired" : "intact"
            case .tooShort(let probe):
                duration = probe.duration
                note = "too short to be useful"
            case .invalid(let why):
                note = "audio unreadable (\(why))"
            }

            let id = folder.lastPathComponent
            var meta = readMeta(in: folder) ?? Meta(
                id: id,
                start: (try? folder.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date(),
                appVersion: appVersion)
            meta.end = meta.start.addingTimeInterval(duration)
            meta.durationSeconds = duration
            meta.recovered = true

            do {
                try writeMeta(meta, in: folder)
                let destination = try moveOutOfInflight(folder)
                recovered.append(Recovered(
                    id: destination.lastPathComponent, folder: destination,
                    durationSeconds: duration, note: note))
                Log.info("Recovered meeting \(destination.lastPathComponent) (\(note), \(String(format: "%.1f", duration))s)")
            } catch {
                Log.error("Could not recover meeting \(id): \(error.localizedDescription)")
            }
        }
        return recovered
    }

    // MARK: - Files

    static func readMeta(in folder: URL) -> Meta? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(metaFileName)) else { return nil }
        return try? decoder.decode(Meta.self, from: data)
    }

    static func writeMeta(_ meta: Meta, in folder: URL) throws {
        let url = folder.appendingPathComponent(metaFileName)
        try encoder.encode(meta).write(to: url, options: .atomic)
        AppPaths.protectFile(url)
    }

    private static func moveOutOfInflight(_ folder: URL) throws -> URL {
        let fm = FileManager.default
        var name = folder.lastPathComponent
        var n = 2
        while fm.fileExists(atPath: AppPaths.meetings.appendingPathComponent(name).path) {
            name = "\(folder.lastPathComponent)-\(n)"
            n += 1
        }
        let destination = AppPaths.meetings.appendingPathComponent(name, isDirectory: true)
        try fm.moveItem(at: folder, to: destination)
        // The backup exclusion does not survive a move.
        AppPaths.excludeFromBackup(destination)
        if name != folder.lastPathComponent, var meta = readMeta(in: destination) {
            meta.id = name
            try? writeMeta(meta, in: destination)
        }
        return destination
    }

    /// ISO 8601 with milliseconds, so end − start matches duration_s.
    private static func isoFormatter(fractional: Bool) -> ISO8601DateFormatter {
        let f = ISO8601DateFormatter()
        f.formatOptions = fractional ? [.withInternetDateTime, .withFractionalSeconds] : [.withInternetDateTime]
        return f
    }

    private static var encoder: JSONEncoder {
        let e = JSONEncoder()
        let formatter = isoFormatter(fractional: true)
        e.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(formatter.string(from: date))
        }
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }

    private static var decoder: JSONDecoder {
        let d = JSONDecoder()
        let fractional = isoFormatter(fractional: true), whole = isoFormatter(fractional: false)
        d.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            if let date = fractional.date(from: text) ?? whole.date(from: text) { return date }
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath, debugDescription: "not an ISO 8601 date: \(text)"))
        }
        return d
    }
}
