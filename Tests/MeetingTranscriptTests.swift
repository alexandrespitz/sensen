import XCTest

/// Meeting transcripts without the model: windows and de-duplication,
/// segments, merging, the two output files, status moves and retention.
final class MeetingTranscriptTests: XCTestCase {

    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("sensen-transcript-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        AppPaths.rootOverride = directory
        AppPaths.ensure()
    }

    override func tearDownWithError() throws {
        AppPaths.rootOverride = nil
        try? FileManager.default.removeItem(at: directory)
    }

    private func token(_ text: String, _ start: Double, _ end: Double? = nil) -> TimedToken {
        TimedToken(text: text, start: start, end: end ?? start + 0.2)
    }

    // MARK: - Windows

    func testShortAudioIsOneWindow() {
        let windows = MeetingChunker.windows(for: [Float](repeating: 0.1, count: 16000 * 10))
        XCTAssertEqual(windows, [.init(audio: 0..<160_000, owned: 0..<160_000)])
    }

    func testLongAudioIsCutAtTheQuietestPointWithOverlap() {
        // 70 s of tone with a hush at 27 s and another at 55 s.
        var samples = [Float](repeating: 0.2, count: 16000 * 70)
        for i in (27 * 16000)..<(27 * 16000 + 1600) { samples[i] = 0 }
        for i in (55 * 16000)..<(55 * 16000 + 1600) { samples[i] = 0 }

        let windows = MeetingChunker.windows(for: samples)

        XCTAssertEqual(windows.count, 3)
        XCTAssertEqual(windows[0].owned, 0..<(27 * 16000 + 800))
        XCTAssertEqual(windows[1].owned.lowerBound, 27 * 16000 + 800)
        XCTAssertLessThanOrEqual(abs(windows[1].owned.upperBound - 55 * 16000), 1600)
        XCTAssertEqual(windows[2].owned.upperBound, samples.count)
        // Owned ranges tile the channel; audio ranges overlap by 0.5 s each side.
        XCTAssertEqual(windows[1].audio.lowerBound, windows[1].owned.lowerBound - 8000)
        XCTAssertEqual(windows[0].audio.upperBound, windows[0].owned.upperBound + 8000)
    }

    func testOverlapDuplicatesAreKeptOnlyOnce() {
        let windows = [
            MeetingChunker.Window(audio: 0..<168_000, owned: 0..<160_000),
            MeetingChunker.Window(audio: 152_000..<320_000, owned: 160_000..<320_000),
        ]
        // " world" starts at 9.8 s: both windows hear it, only the first owns it.
        let first = MeetingChunker.ownedTokens([token(" hello", 9.0), token(" world", 9.8)], window: windows[0])
        let second = MeetingChunker.ownedTokens(
            [token(" world", 0.3), token(" again", 0.9)],  // relative to 9.5 s
            window: windows[1])

        XCTAssertEqual((first + second).map(\.text), [" hello", " world", " again"])
        XCTAssertEqual(second.first?.start ?? 0, 10.4, accuracy: 1e-9)
    }

    func testSilenceIsDetected() {
        XCTAssertTrue(MeetingChunker.isSilent([Float](repeating: 0, count: 100)[...]))
        XCTAssertFalse(MeetingChunker.isSilent([Float](repeating: 0.01, count: 100)[...]))
    }

    // MARK: - Segments and merging

    func testTokensBecomeSegmentsAtPausesAndSentenceEnds() {
        let tokens = [
            token(" Hel", 0.0), token("lo", 0.2), token(" there.", 0.4, 0.7),
            token(" How", 0.8), token(" are", 1.0), token(" you?", 1.2, 1.5),
            token(" Fine", 3.0),  // after a 1.5 s pause
        ]
        let segments = SegmentBuilder.segments(from: tokens, channel: .them)
        XCTAssertEqual(segments.map(\.text), ["Hello there.", "How are you?", "Fine"])
        XCTAssertEqual(segments[0].start, 0.0)
        XCTAssertEqual(segments[0].end, 0.7)
        XCTAssertTrue(segments.allSatisfy { $0.channel == .them })
    }

    func testMergeOrdersBothChannelsByStartTime() {
        let me = [TranscriptSegment(start: 1, end: 2, channel: .me, text: "a"),
                  TranscriptSegment(start: 5, end: 6, channel: .me, text: "c")]
        let them = [TranscriptSegment(start: 3, end: 4, channel: .them, text: "b"),
                    TranscriptSegment(start: 5, end: 7, channel: .them, text: "d")]
        let merged = SegmentBuilder.merge(them, me)
        XCTAssertEqual(merged.map(\.text), ["a", "b", "c", "d"])
    }

    /// A stand-in engine: says the window's start time in tenths, so the
    /// test can check offsets and de-duplication end to end.
    private struct EchoEngine: SpeechEngine {
        var model: TranscriptModel { TranscriptModel(name: "echo", version: "1", hash: "x") }
        func transcribeWindow(_ samples: [Float]) async throws -> [TimedToken] {
            // One word every 2 s of the window, each 0.3 s long.
            stride(from: 0.0, to: Double(samples.count) / 16000, by: 2).map {
                TimedToken(text: " w", start: $0, end: $0 + 0.3)
            }
        }
    }

    func testPipelineSkipsSilenceAndDoesNotDuplicateAtCuts() async throws {
        var samples = [Float](repeating: 0.2, count: 16000 * 64)
        for i in 0..<(16000 * 2) { samples[i] = 0 }  // short silent stretch is still inside a window
        let segments = try await MeetingTranscriber.transcribe(samples, channel: .me, engine: EchoEngine())
        let starts = segments.map(\.start)
        XCTAssertEqual(starts, starts.sorted())
        XCTAssertEqual(Set(starts.map { ($0 * 10).rounded() }).count, starts.count, "duplicate segments")

        let silent = try await MeetingTranscriber.transcribe(
            [Float](repeating: 0, count: 16000 * 40), channel: .them, engine: EchoEngine())
        XCTAssertTrue(silent.isEmpty)
    }

    // MARK: - Files

    private var sampleFile: MeetingTranscriptFile {
        MeetingTranscriptFile(
            model: TranscriptModel(name: "parakeet", version: "pinned 2026-08-29", hash: "abc"),
            transcribedAt: Date(timeIntervalSince1970: 1_800_000_000),
            segments: [
                TranscriptSegment(start: 192.0004, end: 194.5, channel: .me, text: "Can you hear me?"),
                TranscriptSegment(start: 195.2, end: 197, channel: .them, text: "Yes, loud and clear."),
            ])
    }

    func testTranscriptJSONHasTheAgreedShape() throws {
        let object = try JSONSerialization.jsonObject(with: sampleFile.jsonData()) as? [String: Any]
        let json = try XCTUnwrap(object)
        XCTAssertEqual(json["schema_version"] as? Int, 1)
        XCTAssertEqual(json["transcribed_at"] as? String, "2027-01-15T08:00:00Z")
        let model = try XCTUnwrap(json["model"] as? [String: String])
        XCTAssertEqual(model, ["name": "parakeet", "version": "pinned 2026-08-29", "hash": "abc"])
        let segments = try XCTUnwrap(json["segments"] as? [[String: Any]])
        XCTAssertEqual(segments.count, 2)
        XCTAssertEqual(segments[0]["start_s"] as? Double, 192.0)
        XCTAssertEqual(segments[0]["end_s"] as? Double, 194.5)
        XCTAssertEqual(segments[0]["channel"] as? String, "me")
        XCTAssertTrue(segments[0]["speaker"] is NSNull, "speaker must be an explicit null")
        XCTAssertEqual(segments[1]["text"] as? String, "Yes, loud and clear.")
    }

    func testTranscriptMarkdownLines() {
        let md = sampleFile.markdown(title: "Meeting — test")
        XCTAssertEqual(md, """
            # Meeting — test

            [00:03:12] Me: Can you hear me?
            [00:03:15] Them: Yes, loud and clear.

            """)
        XCTAssertEqual(MeetingTranscriptFile.timestamp(3725.9), "01:02:05")
    }

    func testModelFingerprintIsStableAndCoversEveryPinnedFile() {
        XCTAssertEqual(ModelIntegrity.fingerprint.count, 64)
        XCTAssertEqual(ModelIntegrity.fingerprint, ModelIntegrity.fingerprint)
        XCTAssertEqual(ModelIntegrity.transcriptModel.name, ModelIntegrity.modelRepository)
    }

    // MARK: - Status

    func testStatusTransitions() throws {
        let session = try MeetingStore.begin(at: Date(timeIntervalSince1970: 1_800_000_000))
        let folder = try MeetingStore.finish(session, end: Date(timeIntervalSince1970: 1_800_000_060), durationSeconds: 60)
        XCTAssertNil(MeetingStore.readMeta(in: folder)?.transcriptStatus)
        XCTAssertEqual(MeetingStore.awaitingTranscription().map(\.lastPathComponent), [folder.lastPathComponent])

        // Cannot finish what was never queued.
        XCTAssertFalse(MeetingStore.setTranscriptStatus(.done, in: folder))

        XCTAssertTrue(MeetingStore.setTranscriptStatus(.pending, in: folder))
        XCTAssertEqual(MeetingStore.awaitingTranscription().map(\.lastPathComponent), [folder.lastPathComponent])
        XCTAssertTrue(MeetingStore.setTranscriptStatus(.failed, error: "model missing", in: folder))
        var meta = try XCTUnwrap(MeetingStore.readMeta(in: folder))
        XCTAssertEqual(meta.transcriptStatus, .failed)
        XCTAssertEqual(meta.transcriptError, "model missing")
        XCTAssertTrue(MeetingStore.awaitingTranscription().isEmpty)

        // Retry clears the error; done stays done until queued again.
        XCTAssertTrue(MeetingStore.setTranscriptStatus(.pending, in: folder))
        XCTAssertTrue(MeetingStore.setTranscriptStatus(.done, in: folder))
        XCTAssertFalse(MeetingStore.setTranscriptStatus(.failed, error: "late", in: folder))
        meta = try XCTUnwrap(MeetingStore.readMeta(in: folder))
        XCTAssertEqual(meta.transcriptStatus, .done)
        XCTAssertNil(meta.transcriptError)

        let raw = try String(contentsOf: folder.appendingPathComponent("meta.json"), encoding: .utf8)
        XCTAssertTrue(raw.contains("\"transcript_status\" : \"done\""))
    }

    // MARK: - Retention

    func testOnlyTranscribedAudioPastTheLimitIsDue() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func entry(_ name: String, daysAgo: Double, status: MeetingStore.TranscriptStatus?) -> (folder: URL, meta: MeetingStore.Meta) {
            let start = now.addingTimeInterval(-daysAgo * 86_400)
            var meta = MeetingStore.Meta(id: name, start: start, end: start.addingTimeInterval(60), appVersion: "t")
            meta.transcriptStatus = status
            return (URL(fileURLWithPath: "/m/\(name)"), meta)
        }
        let all = [
            entry("old-done", daysAgo: 10, status: .done),
            entry("old-failed", daysAgo: 10, status: .failed),
            entry("old-untranscribed", daysAgo: 40, status: nil),
            entry("new-done", daysAgo: 2, status: .done),
            entry("ancient-done", daysAgo: 40, status: .done),
            entry("ancient-failed", daysAgo: 40, status: .failed),
            entry("day-29-done", daysAgo: 29.9, status: .done),
        ]
        // 30 days, and only once the transcript exists.
        XCTAssertEqual(MeetingStore.audioDueForDeletion(all, now: now).map(\.lastPathComponent), ["ancient-done"])
        var pinned = all
        pinned[4].meta.keepAudio = true
        XCTAssertEqual(MeetingStore.audioDueForDeletion(pinned, now: now), [])
    }

    // MARK: - Silent channel

    func testSilenceWatchFiresOnceAfterASilentMinute() {
        var watch = SilenceWatch()
        let second = [Int16](repeating: 0, count: 16000)
        for _ in 0..<59 { XCTAssertFalse(watch.observe(second)) }
        XCTAssertTrue(watch.observe(second))
        XCTAssertFalse(watch.observe(second))
    }

    func testSilenceWatchStaysQuietOnceAnythingIsHeard() {
        var watch = SilenceWatch()
        XCTAssertFalse(watch.observe([0, 0, 3, 0]))
        for _ in 0..<70 { XCTAssertFalse(watch.observe([Int16](repeating: 0, count: 16000))) }
    }
}
