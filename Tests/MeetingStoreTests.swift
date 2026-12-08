import AVFoundation
import XCTest

/// Meeting files on disk: a stereo WAV that streams safely, a meta.json in
/// the agreed shape, and recovery of a meeting a crash left half-written.
final class MeetingStoreTests: XCTestCase {

    private var directory: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        directory = fm.temporaryDirectory.appendingPathComponent("sensen-meetings-\(UUID().uuidString)")
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        AppPaths.rootOverride = directory
        AppPaths.ensure()
    }

    override func tearDownWithError() throws {
        AppPaths.rootOverride = nil
        try? fm.removeItem(at: directory)
    }

    /// One second of stereo: a tone on the left, its negation on the right.
    private func stereo(frames: Int) -> [Int16] {
        let left = (0..<frames).map { Int16(sin(Double($0) * 0.05) * 8000) }
        return MeetingMixer.interleave(left[...], left.map { -$0 }[...])
    }

    // MARK: - Stereo WavWriter

    func testStereoWriterProducesAStandardTwoChannelFile() throws {
        let url = directory.appendingPathComponent("stereo.wav")
        let writer = try WavWriter(url: url, sampleRate: 16000, channels: 2)
        try writer.append(stereo(frames: 16000))
        XCTAssertEqual(writer.framesWritten, 16000)
        writer.finalize()

        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: false)
        XCTAssertEqual(file.processingFormat.channelCount, 2)
        XCTAssertEqual(file.fileFormat.sampleRate, 16000)
        XCTAssertEqual(file.length, 16000)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 16000))
        try file.read(into: buffer)
        let left = try XCTUnwrap(buffer.int16ChannelData?[0])
        let right = try XCTUnwrap(buffer.int16ChannelData?[1])
        XCTAssertEqual(left[100], -right[100])
        XCTAssertNotEqual(left[100], 0)
    }

    // MARK: - Recovery

    /// What a crash mid-meeting leaves: header sizes still zero, and a torn
    /// final frame (a left sample with no right).
    private func abandonedMeeting(id: String, frames: Int, start: Date) throws -> URL {
        let folder = AppPaths.meetingsInflight.appendingPathComponent(id, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try MeetingStore.writeMeta(
            MeetingStore.Meta(id: id, start: start, appVersion: "test"), in: folder)
        let audio = folder.appendingPathComponent(MeetingStore.audioFileName)
        let writer = try WavWriter(url: audio, sampleRate: 16000, channels: 2)
        try writer.append(stereo(frames: frames))
        writer.abort()  // never finalized: header still says 0 bytes
        let handle = try FileHandle(forWritingTo: audio)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([0x34, 0x12]))
        try handle.close()
        return folder
    }

    func testHalfWrittenStereoMeetingIsRepairedAndKept() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        try abandonedMeeting(id: "2027-01-15_0800", frames: 24000, start: start)

        let recovered = MeetingStore.recoverAbandoned()

        XCTAssertEqual(recovered.count, 1)
        let meeting = try XCTUnwrap(recovered.first)
        XCTAssertEqual(meeting.id, "2027-01-15_0800")
        XCTAssertEqual(meeting.durationSeconds, 1.5, accuracy: 0.001)
        XCTAssertEqual(meeting.folder.deletingLastPathComponent().standardizedFileURL,
                       AppPaths.meetings.standardizedFileURL)
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: AppPaths.meetingsInflight.path).isEmpty)

        // The torn frame is ignored and the header now matches the audio.
        let file = try AVAudioFile(forReading: meeting.folder.appendingPathComponent("audio.wav"))
        XCTAssertEqual(file.processingFormat.channelCount, 2)
        XCTAssertEqual(file.length, 24000)

        let meta = try XCTUnwrap(MeetingStore.readMeta(in: meeting.folder))
        XCTAssertEqual(meta.recovered, true)
        XCTAssertEqual(meta.start, start)
        XCTAssertEqual(meta.durationSeconds ?? 0, 1.5, accuracy: 0.001)
        XCTAssertEqual(meta.end, start.addingTimeInterval(1.5))
    }

    func testUnreadableMeetingIsKeptRatherThanDeleted() throws {
        let folder = AppPaths.meetingsInflight.appendingPathComponent("2027-01-15_0900", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("not audio".utf8).write(to: folder.appendingPathComponent(MeetingStore.audioFileName))

        let recovered = MeetingStore.recoverAbandoned()

        XCTAssertEqual(recovered.count, 1)
        let kept = try XCTUnwrap(recovered.first).folder
        XCTAssertEqual(try String(contentsOf: kept.appendingPathComponent("audio.wav"), encoding: .utf8), "not audio")
        XCTAssertEqual(MeetingStore.readMeta(in: kept)?.recovered, true)
    }

    func testMonoProbeStillRejectsMeetingAudio() throws {
        let url = directory.appendingPathComponent("stereo.wav")
        let writer = try WavWriter(url: url, sampleRate: 16000, channels: 2)
        try writer.append(stereo(frames: 16000))
        writer.finalize()
        // Dictation recovery must never pick up a meeting file.
        guard case .invalid = WavRecovery.probe(url) else { return XCTFail("mono probe accepted stereo") }
        guard case .usable = WavRecovery.probe(url, channels: [2]) else { return XCTFail("stereo probe failed") }
    }

    // MARK: - Lifecycle and meta.json

    func testBeginAndFinishWriteTheAgreedMetaAndMoveTheFolder() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let session = try MeetingStore.begin(at: start)
        XCTAssertTrue(session.folder.path.contains("/meetings/inflight/"))
        XCTAssertEqual(session.id, MeetingStore.baseID(for: start))

        let folder = try MeetingStore.finish(session, end: start.addingTimeInterval(61.5), durationSeconds: 61.5)
        XCTAssertEqual(folder.lastPathComponent, session.id)
        XCTAssertFalse(fm.fileExists(atPath: session.folder.path))

        let json = try JSONSerialization.jsonObject(
            with: Data(contentsOf: folder.appendingPathComponent("meta.json"))) as? [String: Any]
        let meta = try XCTUnwrap(json)
        XCTAssertEqual(meta["schema_version"] as? Int, 1)
        XCTAssertEqual(meta["id"] as? String, session.id)
        XCTAssertEqual(meta["duration_s"] as? Double, 61.5)
        XCTAssertEqual(meta["channels"] as? [String], ["me", "them"])
        XCTAssertNotNil(meta["start"] as? String)
        XCTAssertNotNil(meta["end"] as? String)
        XCTAssertNotNil(meta["app_version"] as? String)
    }

    func testTwoMeetingsInTheSameMinuteGetDistinctIDs() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let first = try MeetingStore.begin(at: start)
        let second = try MeetingStore.begin(at: start.addingTimeInterval(10))
        XCTAssertEqual(second.id, first.id + "-2")
    }
}
