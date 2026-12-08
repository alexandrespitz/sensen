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

        enum CodingKeys: String, CodingKey {
            case schemaVersion = "schema_version"
            case id, start, end
            case durationSeconds = "duration_s"
            case appVersion = "app_version"
            case channels, recovered
        }
    }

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
    static func begin(at start: Date = Date()) throws -> Session {
        AppPaths.ensure()
        let id = uniqueID(for: start)
        let folder = AppPaths.meetingsInflight.appendingPathComponent(id, isDirectory: true)
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try writeMeta(Meta(id: id, start: start, appVersion: appVersion), in: folder)
        return Session(id: id, folder: folder, start: start)
    }

    /// Writes the final meta.json and moves the meeting out of `inflight/`.
    @discardableResult
    static func finish(_ session: Session, end: Date, durationSeconds: Double) throws -> URL {
        let meta = Meta(
            id: session.id, start: session.start, end: end,
            durationSeconds: durationSeconds, appVersion: appVersion)
        try writeMeta(meta, in: session.folder)
        return try moveOutOfInflight(session.folder)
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
