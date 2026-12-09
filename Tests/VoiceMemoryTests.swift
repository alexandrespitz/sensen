import XCTest

/// Voice memory with synthetic embeddings: each "voice" is a random unit
/// vector, and a recording of it is that vector plus a little noise.
final class VoiceMemoryTests: XCTestCase {

    private var rng = SeededRandom(seed: 7)

    private func voice() -> [Float] {
        VoiceMath.normalized((0..<256).map { _ in rng.gaussian() })
    }

    /// The same voice in another recording: similarity ~0.9.
    private func recording(of voice: [Float], noise: Float = 0.03) -> [Float] {
        VoiceMath.normalized(voice.map { $0 + noise * rng.gaussian() })
    }

    private func person(_ name: String, _ voice: [Float]) -> VoicePerson {
        VoicePerson(id: UUID(), name: name, embeddings: [recording(of: voice)], createdAt: .distantPast, updatedAt: .distantPast)
    }

    // MARK: - Math

    func testCosine() {
        XCTAssertEqual(VoiceMath.cosine([1, 0], [1, 0]), 1, accuracy: 1e-6)
        XCTAssertEqual(VoiceMath.cosine([1, 0], [0, 2]), 0, accuracy: 1e-6)
        XCTAssertEqual(VoiceMath.cosine([1, 0], [-3, 0]), -1, accuracy: 1e-6)
        XCTAssertEqual(VoiceMath.cosine([1, 0], [1, 0, 0]), -1, "mismatched sizes never match")
        let v = voice()
        XCTAssertGreaterThan(VoiceMath.cosine(v, recording(of: v)), 0.85)
        XCTAssertLessThan(abs(VoiceMath.cosine(v, voice())), 0.3)
    }

    func testCentroidOfSamplesIsCloserThanAnySample() {
        let v = voice()
        let samples = (0..<6).map { _ in recording(of: v, noise: 0.06) }
        let centroid = VoiceMath.centroid(samples)
        XCTAssertGreaterThan(VoiceMath.cosine(centroid, v), samples.map { VoiceMath.cosine($0, v) }.max()!)
    }

    // MARK: - Clusters

    func testRelabelNumbersVoicesByFirstSpeech() {
        let turns = [
            SpeakerTurn(start: 5, end: 9, cluster: "S3"),
            SpeakerTurn(start: 0, end: 4, cluster: "S2"),
            SpeakerTurn(start: 10, end: 12, cluster: "S2"),
        ]
        let out = SpeakerClusters.relabel(turns: turns, embeddings: ["S2": [1], "S3": [2], "S9": [3]])
        XCTAssertEqual(out.turns.map(\.cluster), ["S1", "S2", "S1"])
        XCTAssertEqual(out.embeddings, ["S1": [1], "S2": [2]], "a voice that never speaks is dropped")
    }

    func testClipComesFromTheMiddleOfTheLongestTurn() {
        let turns = [
            SpeakerTurn(start: 0, end: 3, cluster: "S1"),
            SpeakerTurn(start: 10, end: 22, cluster: "S1"),
            SpeakerTurn(start: 3, end: 9, cluster: "S2"),
        ]
        XCTAssertEqual(SpeakerClusters.clip(for: "S1", in: turns), 13.5...18.5)
        XCTAssertEqual(SpeakerClusters.clip(for: "S2", in: turns), 3.5...8.5)
        XCTAssertNil(SpeakerClusters.clip(for: "S7", in: turns))
        XCTAssertEqual(SpeakerClusters.clip(for: "S1", in: [SpeakerTurn(start: 1, end: 3, cluster: "S1")]), 1...3)
    }

    func testSegmentsBreakWhereTheVoiceChanges() {
        func t(_ text: String, _ s: Double) -> TimedToken { TimedToken(text: text, start: s, end: s + 0.3) }
        // No pause and no full stop between the two voices: only diarization
        // can split them.
        let tokens = [t(" so", 0), t(" we", 0.4), t(" ship", 0.8), t(" it", 1.2), t(" sounds", 1.6), t(" good", 2.0)]
        let turns = [SpeakerTurn(start: 0, end: 1.5, cluster: "S1"), SpeakerTurn(start: 1.5, end: 2.5, cluster: "S2")]
        let segments = SegmentBuilder.segments(from: tokens, channel: .them, turns: turns)
        XCTAssertEqual(segments.map(\.text), ["so we ship it", "sounds good"])
        XCTAssertEqual(segments.map(\.cluster), ["S1", "S2"])
        XCTAssertEqual(SegmentBuilder.segments(from: tokens, channel: .them).count, 1, "without turns, one segment")
    }

    func testAWordPieceNeverStartsANewVoice() {
        let tokens = [TimedToken(text: " fan", start: 0, end: 0.3), TimedToken(text: "tastic", start: 0.3, end: 0.6)]
        let turns = [SpeakerTurn(start: 0, end: 0.4, cluster: "S1"), SpeakerTurn(start: 0.4, end: 1, cluster: "S2")]
        XCTAssertEqual(SegmentBuilder.segments(from: tokens, channel: .them, turns: turns).map(\.text), ["fantastic"])
    }

    // MARK: - Matching

    func testMatchesKnownVoicesAndLeavesStrangersUnknown() {
        let dana = voice(), sam = voice(), stranger = voice()
        let people = [person("Dana", dana), person("Sam", sam)]
        let matches = VoiceMatcher.match(
            ["S1": recording(of: sam), "S2": recording(of: stranger), "S3": recording(of: dana)], people: people)
        XCTAssertEqual(matches["S1"]?.personID, people[1].id)
        XCTAssertEqual(matches["S3"]?.personID, people[0].id)
        XCTAssertNil(matches["S2"])
        XCTAssertGreaterThanOrEqual(matches["S1"]!.score, VoiceMatcher.threshold)
    }

    func testOnePersonIsNeverTwoVoicesInOneMeeting() {
        let dana = voice()
        let people = [person("Dana", dana)]
        let matches = VoiceMatcher.match(
            ["S1": recording(of: dana, noise: 0.05), "S2": recording(of: dana, noise: 0.01)], people: people)
        XCTAssertEqual(matches.count, 1)
        XCTAssertNotNil(matches["S2"], "the closer voice wins")
    }

    func testTooCloseToCallIsAsked() {
        // Two people whose voices are nearly the same: no guess.
        let a = voice()
        let b = VoiceMath.normalized(zip(a, voice()).map { $0 * 0.97 + $1 * 0.03 })
        let people = [person("A", a), person("B", b)]
        XCTAssertTrue(VoiceMatcher.match(["S1": recording(of: a, noise: 0.01)], people: people).isEmpty)
    }

    func testPeopleWithoutSamplesAreIgnored() {
        var empty = person("Forgotten", voice())
        empty.embeddings = []
        XCTAssertTrue(VoiceMatcher.match(["S1": voice()], people: [empty]).isEmpty)
    }

    func testLearningKeepsTheNewestSamples() {
        var p = person("Dana", voice())
        for _ in 0..<(VoicePerson.maximumSamples + 5) { p.learn(voice()) }
        XCTAssertEqual(p.embeddings.count, VoicePerson.maximumSamples)
    }

    func testMeetingSpeakersSkipsShortVoices() {
        let dana = voice()
        let people = [person("Dana", dana)]
        let turns = [
            SpeakerTurn(start: 0, end: 10, cluster: "S1"),
            SpeakerTurn(start: 10, end: 11, cluster: "S2"),   // one second: too little to trust
            SpeakerTurn(start: 11, end: 20, cluster: "S3"),
        ]
        let speakers = MeetingSpeakers.make(
            turns: turns,
            embeddings: ["S1": recording(of: voice()), "S2": recording(of: dana), "S3": recording(of: dana)],
            people: people)
        XCTAssertEqual(speakers.clusters.map(\.id), ["S1", "S2", "S3"])
        XCTAssertNil(speakers.clusters[1].name, "S2 is Dana's voice but too short to match")
        XCTAssertEqual(speakers.clusters[2].name, "Dana")
        XCTAssertEqual(speakers.clusters[2].how, .matched)
        XCTAssertEqual(speakers.unknown.map(\.id), ["S1"], "only voices long enough are asked about")
    }

    // MARK: - Assignment, on disk

    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("sensen-voices-\(UUID().uuidString)")
        AppPaths.rootOverride = root
        AppPaths.ensure()
    }

    override func tearDownWithError() throws {
        AppPaths.rootOverride = nil
        try? FileManager.default.removeItem(at: root)
    }

    /// A transcribed meeting whose "them" side has the given voices.
    private func meeting(_ id: String, voices: [(String, [Float])]) throws -> URL {
        let folder = AppPaths.meetings.appendingPathComponent(id, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var meta = MeetingStore.Meta(id: id, start: Date(timeIntervalSince1970: 1_800_000_000), appVersion: "t")
        meta.transcriptStatus = .done
        try MeetingStore.writeMeta(meta, in: folder)
        var turns: [SpeakerTurn] = []
        var segments: [TranscriptSegment] = [TranscriptSegment(start: 0, end: 1, channel: .me, text: "Hi all.")]
        var embeddings: [String: [Float]] = [:]
        for (i, (cluster, embedding)) in voices.enumerated() {
            let start = Double(1 + i * 10)
            turns.append(SpeakerTurn(start: start, end: start + 9, cluster: cluster))
            embeddings[cluster] = embedding
            segments.append(TranscriptSegment(start: start, end: start + 9, channel: .them, text: "I am \(cluster).", cluster: cluster))
        }
        let speakers = MeetingSpeakers.make(turns: turns, embeddings: embeddings, people: PeopleStore.load())
        try MeetingStore.writeSpeakers(speakers, in: folder)
        let file = MeetingTranscriptFile(
            model: TranscriptModel(name: "m", version: "1", hash: "h"), transcribedAt: Date(timeIntervalSince1970: 0),
            segments: segments)
        try MeetingStore.writeTranscript(file, title: "Sync \(id)", in: folder)
        try MeetingStore.applySpeakerNames(in: folder)
        return folder
    }

    private func markdown(_ folder: URL) throws -> String {
        try String(contentsOf: folder.appendingPathComponent(MeetingStore.transcriptMarkdownName), encoding: .utf8)
    }

    func testNamingAVoiceLabelsTheTranscriptAndTheNextMeeting() throws {
        let dana = voice(), sam = voice()
        let first = try meeting("2026-12-01_1000", voices: [("S1", recording(of: dana)), ("S2", recording(of: sam))])
        XCTAssertTrue(try markdown(first).contains("Speaker 1: I am S1."))
        XCTAssertEqual(MeetingStore.readSpeakers(in: first)?.unknown.count, 2)

        let person = try VoiceLibrary.assign(cluster: "S1", in: first, to: .newPerson("  Dana Lee "))
        XCTAssertEqual(person.name, "Dana Lee")
        XCTAssertTrue(try markdown(first).contains("Dana Lee: I am S1."))
        XCTAssertTrue(try markdown(first).contains("Speaker 2: I am S2."))
        XCTAssertEqual(MeetingStore.readTranscript(in: first)?.segments.first { $0.cluster == "S1" }?.speaker, "Dana Lee")

        // people.json: 0600 and out of backups.
        let attrs = try FileManager.default.attributesOfItem(atPath: PeopleStore.url.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertEqual(try PeopleStore.url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)

        // A later meeting: Dana is recognised, Sam is still a stranger.
        let second = try meeting("2026-12-02_1000", voices: [("S1", recording(of: sam)), ("S2", recording(of: dana))])
        let speakers = try XCTUnwrap(MeetingStore.readSpeakers(in: second))
        XCTAssertEqual(speakers.clusters[1].name, "Dana Lee")
        XCTAssertEqual(speakers.clusters[1].how, .matched)
        XCTAssertTrue(try markdown(second).contains("Dana Lee: I am S2."))
        XCTAssertEqual(MeetingReader(root: root).list().first { $0.id == "2026-12-02_1000" }?.speakers, ["Dana Lee"])

        // Naming Sam in the second meeting also labels Sam in the first.
        try VoiceLibrary.assign(cluster: "S1", in: second, to: .newPerson("Sam"))
        XCTAssertTrue(try markdown(first).contains("Sam: I am S2."))
        XCTAssertEqual(MeetingStore.readSpeakers(in: first)?.clusters[1].how, .matched)
    }

    func testTypingAKnownNameReusesThePerson() throws {
        let dana = voice()
        let first = try meeting("2026-12-01_1000", voices: [("S1", recording(of: dana))])
        let a = try VoiceLibrary.assign(cluster: "S1", in: first, to: .newPerson("Dana"))
        let other = try meeting("2026-12-02_1000", voices: [("S1", recording(of: voice()))])
        let b = try VoiceLibrary.assign(cluster: "S1", in: other, to: .newPerson("dana"))
        XCTAssertEqual(a.id, b.id)
        XCTAssertEqual(PeopleStore.load().count, 1)
        XCTAssertThrowsError(try VoiceLibrary.assign(cluster: "S1", in: other, to: .newPerson("   ")))
        XCTAssertThrowsError(try VoiceLibrary.assign(cluster: "S9", in: other, to: .newPerson("X")))
    }

    func testReassigningMovesTheNameOff() throws {
        let folder = try meeting("2026-12-01_1000", voices: [("S1", recording(of: voice())), ("S2", recording(of: voice()))])
        let dana = try VoiceLibrary.assign(cluster: "S1", in: folder, to: .newPerson("Dana"))
        try VoiceLibrary.assign(cluster: "S2", in: folder, to: .person(dana.id))
        let speakers = try XCTUnwrap(MeetingStore.readSpeakers(in: folder))
        XCTAssertNil(speakers.clusters[0].name)
        XCTAssertEqual(speakers.clusters[1].name, "Dana")
        XCTAssertTrue(try markdown(folder).contains("Speaker 1: I am S1."))
    }

    func testRenameMergeForget() throws {
        let dana = voice(), sam = voice()
        let first = try meeting("2026-12-01_1000", voices: [("S1", recording(of: dana))])
        let second = try meeting("2026-12-02_1000", voices: [("S1", recording(of: sam))])
        let d = try VoiceLibrary.assign(cluster: "S1", in: first, to: .newPerson("Dana"))
        let s = try VoiceLibrary.assign(cluster: "S1", in: second, to: .newPerson("Sammy"))

        try VoiceLibrary.rename(s.id, to: "Sam Kim")
        XCTAssertTrue(try markdown(second).contains("Sam Kim: I am S1."))
        XCTAssertEqual(VoiceLibrary.meetingCounts(), [d.id: 1, s.id: 1])

        // Merge: one person, both samples, both meetings.
        try VoiceLibrary.merge(s.id, into: d.id)
        let people = PeopleStore.load()
        XCTAssertEqual(people.map(\.name), ["Dana"])
        XCTAssertEqual(people[0].embeddings.count, 2)
        XCTAssertTrue(try markdown(second).contains("Dana: I am S1."))
        XCTAssertEqual(VoiceLibrary.meetingCounts(), [d.id: 2])

        // Forget: no signature left anywhere; names stay in the text.
        try VoiceLibrary.forget(d.id)
        XCTAssertTrue(PeopleStore.load().isEmpty)
        for folder in [first, second] {
            let cluster = try XCTUnwrap(MeetingStore.readSpeakers(in: folder)?.clusters.first)
            XCTAssertNil(cluster.embedding)
            XCTAssertNil(cluster.personID)
            XCTAssertFalse(cluster.isUnknown, "a forgotten voice is not asked about again in old meetings")
            XCTAssertTrue(try markdown(folder).contains("Dana: I am S1."))
            let raw = try String(contentsOf: folder.appendingPathComponent(MeetingStore.speakersFileName), encoding: .utf8)
            XCTAssertFalse(raw.contains("embedding"))
        }
        let peopleRaw = try String(contentsOf: PeopleStore.url, encoding: .utf8)
        XCTAssertFalse(peopleRaw.contains("Dana"))
    }

    // MARK: - Retention migration

    func testRetentionMigrationPinsMeetingsKeptForever() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "sensen-test-\(UUID().uuidString)"))
        var pins = 0
        XCTAssertEqual(Prefs.migrateRetention(store: defaults, pin: { pins += 1; return 3 }), 3, "old default was keep")
        XCTAssertEqual(Prefs.migrateRetention(store: defaults, pin: { pins += 1; return 3 }), 0, "runs once")
        XCTAssertEqual(pins, 1)

        let chose30 = try XCTUnwrap(UserDefaults(suiteName: "sensen-test-\(UUID().uuidString)"))
        chose30.set("thirtyDays", forKey: "meetingAudioRetention")
        chose30.set("immediate", forKey: "audioRetention")
        XCTAssertEqual(Prefs.migrateRetention(store: chose30, pin: { XCTFail("no pins"); return 0 }), 0)
        XCTAssertNil(chose30.string(forKey: "meetingAudioRetention"))
        XCTAssertNil(chose30.string(forKey: "audioRetention"))
    }

    func testPinAllAudioSkipsDeletedAndPinned() throws {
        func make(_ id: String, deleted: Bool = false, pinned: Bool = false) throws {
            let folder = AppPaths.meetings.appendingPathComponent(id, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var meta = MeetingStore.Meta(id: id, start: Date(), appVersion: "t")
            meta.audioDeleted = deleted ? true : nil
            meta.keepAudio = pinned ? true : nil
            try MeetingStore.writeMeta(meta, in: folder)
        }
        try make("a")
        try make("b", deleted: true)
        try make("c", pinned: true)
        XCTAssertEqual(MeetingStore.pinAllAudio(), 1)
        XCTAssertEqual(MeetingStore.readMeta(in: AppPaths.meetings.appendingPathComponent("a"))?.keepAudio, true)
        XCTAssertNil(MeetingStore.readMeta(in: AppPaths.meetings.appendingPathComponent("b"))?.keepAudio)
    }

    func testShowInDockDefaultsOn() throws {
        let store = try XCTUnwrap(UserDefaults(suiteName: "sensen-dock-\(UUID().uuidString)"))
        XCTAssertTrue(Prefs.showInDock(store))
        store.set(false, forKey: "showInDock")
        XCTAssertFalse(Prefs.showInDock(store))
    }
}

/// Deterministic random numbers, so the synthetic voices are the same each run.
struct SeededRandom {
    private var state: UInt64
    init(seed: UInt64) { state = seed &* 0x9E37_79B9_7F4A_7C15 | 1 }

    mutating func next() -> UInt64 {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return state
    }

    mutating func uniform() -> Float { Float(next() >> 40) / Float(1 << 24) }

    /// Box–Muller.
    mutating func gaussian() -> Float {
        let u = max(uniform(), 1e-7), v = uniform()
        return (-2 * log(u)).squareRoot() * cos(2 * .pi * v)
    }
}
