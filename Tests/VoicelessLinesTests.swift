import XCTest

/// "Them" lines diarization heard no voice in: stray marks, lines given to the
/// voice around them, "Speaker ?" for the rest, and rebuilding the lines from
/// the saved timeline.
final class VoicelessLinesTests: XCTestCase {

    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("sensen-voiceless-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        AppPaths.rootOverride = directory
        AppPaths.ensure()
    }

    override func tearDownWithError() throws {
        AppPaths.rootOverride = nil
        try? FileManager.default.removeItem(at: directory)
    }

    private func t(_ text: String, _ start: Double, _ end: Double? = nil) -> TimedToken {
        TimedToken(text: text, start: start, end: end ?? start + 0.3)
    }

    private func turn(_ start: Double, _ end: Double, _ cluster: String) -> SpeakerTurn {
        SpeakerTurn(start: start, end: end, cluster: cluster)
    }

    // MARK: - Rule 1: stray marks

    func testAStrayMarkJoinsTheWordsBeforeItAfterAPause() {
        // The "?" comes 1.5 s after "right", past the 0.8 s line break.
        let tokens = [t(" that's", 0), t(" right", 0.4, 0.7), t("?", 2.2, 2.3)]
        let segments = SegmentBuilder.segments(from: tokens, channel: .them)
        XCTAssertEqual(segments.map(\.text), ["that's right?"])
        XCTAssertEqual(segments[0].end, 2.3)
    }

    func testAMarkFarFromAnyWordsIsDroppedNeverALine() {
        let tokens = [t(".", 0), t(" okay", 1), t(" sure", 1.4, 1.7), t("?", 20, 20.1), t(" so", 30)]
        let segments = SegmentBuilder.segments(from: tokens, channel: .them)
        XCTAssertEqual(segments.map(\.text), ["okay sure", "so"])
        XCTAssertFalse(segments.contains { SegmentBuilder.isPunctuationOnly($0.text) })
    }

    func testPunctuationOnly() {
        XCTAssertTrue(SegmentBuilder.isPunctuationOnly("?"))
        XCTAssertTrue(SegmentBuilder.isPunctuationOnly(" ."))
        XCTAssertTrue(SegmentBuilder.isPunctuationOnly("…"))
        XCTAssertTrue(SegmentBuilder.isPunctuationOnly(" ?!"))
        XCTAssertFalse(SegmentBuilder.isPunctuationOnly(" ok."))
        XCTAssertFalse(SegmentBuilder.isPunctuationOnly(" 3"))
        XCTAssertFalse(SegmentBuilder.isPunctuationOnly(" "))
        XCTAssertFalse(SegmentBuilder.isPunctuationOnly(""))
    }

    // MARK: - Rule 2: the voice around a voiceless line

    func testAVoicelessLineBetweenTwoTurnsOfOneVoiceIsThatVoice() {
        // "okay" at 12 s falls between two S1 turns; S2 also spoke nearby, so
        // only the turns on either side settle it.
        let tokens = [t(" okay", 12, 12.4)]
        let turns = [turn(0, 4, "S2"), turn(6, 10, "S1"), turn(15, 20, "S1")]
        let segments = SegmentBuilder.segments(from: tokens, channel: .them, turns: turns)
        XCTAssertEqual(segments.map(\.cluster), ["S1"])
    }

    func testAVoicelessLineWithOnlyOneVoiceNearbyIsThatVoice() {
        // Nobody on the "them" side for a while (I was talking), then an "okay".
        let tokens = [t(" okay", 40, 40.4)]
        let turns = [turn(0, 20, "S1"), turn(65, 70, "S1"), turn(200, 210, "S2")]
        let segments = SegmentBuilder.segments(from: tokens, channel: .them, turns: turns)
        XCTAssertEqual(segments.map(\.cluster), ["S1"])
    }

    func testAVoicedLineKeepsItsVoice() {
        let tokens = [t(" hello", 1, 1.5)]
        let turns = [turn(0, 2, "S2"), turn(3, 9, "S1")]
        XCTAssertEqual(SegmentBuilder.segments(from: tokens, channel: .them, turns: turns).map(\.cluster), ["S2"])
    }

    // MARK: - Rule 3: "Speaker ?"

    func testAnUnclearVoicelessLineBecomesSpeakerQuestionMark() {
        // S1 just before, S2 just after: could be either.
        let tokens = [t(" yeah", 12, 12.3)]
        let turns = [turn(6, 10, "S1"), turn(14, 20, "S2")]
        let segments = SegmentBuilder.segments(from: tokens, channel: .them, turns: turns)
        XCTAssertEqual(segments.map(\.cluster), [SegmentBuilder.unsureCluster])

        let file = MeetingTranscriptFile(
            model: TranscriptModel(name: "m", version: "1", hash: "h"), transcribedAt: Date(), segments: segments)
        XCTAssertEqual(file.segments[0].label, "Speaker ?")
        XCTAssertTrue(file.markdown(title: "T").contains("Speaker ?: yeah"))
        let read = MeetingReader.Segment(start: 12, end: 12.3, channel: "them", speaker: nil, text: "yeah",
                                         cluster: MeetingReader.unsureCluster)
        XCTAssertEqual(MeetingReader.label(read), "Speaker ?")
        XCTAssertEqual(MeetingReader.unsureCluster, SegmentBuilder.unsureCluster)
    }

    func testWithoutDiarizationLinesStayThem() {
        let segments = SegmentBuilder.segments(from: [t(" yeah", 1)], channel: .them)
        XCTAssertNil(segments[0].cluster)
        let file = MeetingTranscriptFile(
            model: TranscriptModel(name: "m", version: "1", hash: "h"), transcribedAt: Date(), segments: segments)
        XCTAssertEqual(file.segments[0].label, "Them")
    }

    // MARK: - Rule 4: rebuilding from the timeline

    func testTimelineRoundTripsAndRebuildsTheSameLines() throws {
        let timeline = MeetingTimeline(
            me: [t(" hi", 0), t(" there.", 0.4)],
            them: [t(" hello", 2, 2.4), t(" yeah", 12, 12.3)],
            turns: [turn(1.5, 3, "S1"), turn(6, 10, "S1"), turn(14, 20, "S2")])
        let folder = directory.appendingPathComponent("m1")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try MeetingStore.writeTimeline(timeline, in: folder)
        let read = try XCTUnwrap(MeetingStore.readTimeline(in: folder))
        XCTAssertEqual(read, timeline)
        XCTAssertEqual(read.segments(names: ["S1": "Dana"]).map { $0.speaker ?? $0.channel.label },
                       ["Me", "Dana", "Them"])
        XCTAssertNil(MeetingTimeline(me: [], them: [], turns: nil).turns)
    }

    func testRebuildingLinesKeepsALineNamedByHand() throws {
        let folder = directory.appendingPathComponent("m2")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let timeline = MeetingTimeline(
            me: [], them: [t(" yeah", 12, 12.3), t("?", 14.2, 14.25)], turns: [turn(6, 10, "S1"), turn(16, 20, "S2")])
        try MeetingStore.writeTimeline(timeline, in: folder)

        // The transcript as an older build wrote it: a voiceless "yeah" and a
        // lone "?", with the "yeah" since named by hand as Sam.
        let model = TranscriptModel(name: "m", version: "1", hash: "h")
        var old = MeetingTranscriptFile(model: model, transcribedAt: Date(timeIntervalSince1970: 0), segments: [
            TranscriptSegment(start: 12, end: 12.3, channel: .them, text: "yeah", cluster: SegmentBuilder.unsureCluster),
            TranscriptSegment(start: 14.2, end: 14.25, channel: .them, text: "?"),
        ])
        old.segments[0].speaker = "Sam"
        try MeetingStore.writeTranscript(old, title: "T", in: folder)

        XCTAssertTrue(try MeetingStore.rebuildLines(in: folder))
        let new = try XCTUnwrap(MeetingStore.readTranscript(in: folder))
        XCTAssertEqual(new.segments.map(\.text), ["yeah?"])
        XCTAssertEqual(new.segments.map(\.label), ["Sam"])
        XCTAssertEqual(new.transcribedAt, old.transcribedAt)

        let bare = directory.appendingPathComponent("m3")
        try FileManager.default.createDirectory(at: bare, withIntermediateDirectories: true)
        XCTAssertFalse(try MeetingStore.rebuildLines(in: bare), "no timeline, nothing to rebuild")
    }
}
