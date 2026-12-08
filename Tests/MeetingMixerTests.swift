import XCTest

/// Keeping "me" and "them" on one timeline: silence for gaps, drops for
/// overlaps, and no drift however long the meeting runs.
final class MeetingMixerTests: XCTestCase {

    private func ramp(_ count: Int, from start: Int16 = 1) -> [Int16] {
        (0..<count).map { start &+ Int16(truncatingIfNeeded: $0) }
    }

    // MARK: - ChannelTimeline

    func testOnTimeChunksAppendContiguously() {
        var t = ChannelTimeline()
        t.place(ramp(160), at: 0)
        t.place(ramp(160, from: 161), at: 160)
        XCTAssertEqual(t.end, 320)
        XCTAssertEqual(Array(t.take(upTo: 320)), ramp(320))
        XCTAssertEqual(t.paddedFrames, 0)
        XCTAssertEqual(t.droppedFrames, 0)
    }

    func testJitterWithinToleranceDoesNotPadOrDrop() {
        var t = ChannelTimeline(tolerance: 320)
        t.place(ramp(160), at: 0)
        t.place(ramp(160), at: 160 + 200)   // 12.5 ms late: still contiguous
        t.place(ramp(160), at: 320 - 250)   // early: still contiguous
        XCTAssertEqual(t.end, 480)
        XCTAssertEqual(t.paddedFrames, 0)
        XCTAssertEqual(t.droppedFrames, 0)
    }

    /// The pattern seen from the real mic: chunks stamped every 100 ms, but
    /// the resampler hands back 1365 frames, then 1365, then 2539… Average
    /// 1600 per 100 ms, so the wobble must not turn into inserted or
    /// dropped audio.
    func testResamplerBatchingIsNotMistakenForDrift() {
        var t = ChannelTimeline()
        let pattern = [1365, 1365, 1366, 1365, 2539]   // sums to 5 × 1600
        for i in 0..<600 {
            t.place(ramp(pattern[i % pattern.count]), at: i * 1600)
            _ = t.take(upTo: t.end)
        }
        // The batching leaves a steady ~30 ms lag, absorbed by at most one
        // small correction; after that, a minute of chunks causes no churn.
        XCTAssertLessThan(t.paddedFrames + t.droppedFrames, 500)
        XCTAssertLessThan(abs(t.end - 600 * 1600), 500)
    }

    func testFirstChunkLandsExactlyWhereItWasCaptured() {
        var t = ChannelTimeline()
        t.place([9, 9], at: 100)
        XCTAssertEqual(t.paddedFrames, 100)
        XCTAssertEqual(t.end, 102)
    }

    func testLargeGapIsFilledWithSilenceAtOnce() {
        var t = ChannelTimeline()
        t.place([5, 5], at: 0)
        t.place([7, 7], at: 10_000)
        XCTAssertEqual(t.end, 10_002)
        XCTAssertEqual(t.paddedFrames, 9_998)
        let all = Array(t.take(upTo: 10_002))
        XCTAssertEqual(all.first, 5)
        XCTAssertEqual(all[5_000], 0)
        XCTAssertEqual(Array(all.suffix(2)), [7, 7])
    }

    func testLargeOverlapIsDroppedAtOnce() {
        var t = ChannelTimeline()
        t.place(ramp(10_000), at: 0)
        // Starts 5000 frames before the timeline's end: those 5000 are dropped.
        t.place(ramp(8_000, from: 20_000), at: 5_000)
        XCTAssertEqual(t.droppedFrames, 5_000)
        XCTAssertEqual(t.end, 13_000)
        let all = Array(t.take(upTo: 13_000))
        XCTAssertEqual(all[9_999], 10_000)
        XCTAssertEqual(all[10_000], 25_000)
    }

    func testSmallSteadyOffsetIsCorrectedOnceItPassesTheTolerance() {
        var t = ChannelTimeline(tolerance: 320)
        t.place(ramp(160), at: 0)
        // Every chunk now arrives stamped 1000 frames (62 ms) later than the
        // audio so far implies: below the hard limit, so it is averaged.
        for i in 1...40 {
            t.place(ramp(160), at: i * 160 + 1000)
        }
        // Corrected down to within the tolerance, never past the real offset.
        XCTAssertGreaterThanOrEqual(t.paddedFrames, 1000 - 320)
        XCTAssertLessThanOrEqual(t.paddedFrames, 1000)
        XCTAssertEqual(t.droppedFrames, 0)
    }

    // MARK: - MeetingMixer

    func testInterleavesLeftMeRightThem() {
        var m = MeetingMixer(latency: 0)
        m.placeMe([1, 2, 3], at: 0)
        m.placeThem([-1, -2, -3], at: 0)
        XCTAssertEqual(m.drain(now: 0), [1, -1, 2, -2, 3, -3])
        XCTAssertEqual(m.written, 3)
    }

    func testWaitsForTheSlowerSideUntilTheLatencyRunsOut() {
        var m = MeetingMixer(latency: 6400)
        m.placeMe(ramp(1600), at: 0)
        // Them has said nothing yet, but we are still inside the latency window.
        XCTAssertEqual(m.drain(now: 1600), [])
        XCTAssertEqual(m.written, 0)
    }

    func testSilentSideIsPaddedSoTheOtherIsNeverHeldBack() {
        var m = MeetingMixer(latency: 6400)
        m.placeMe(ramp(16000), at: 0)
        // One second in, with nothing playing: right channel is silence.
        let frames = m.drain(now: 16000)
        let (left, right) = MeetingMixer.deinterleave(frames)
        XCTAssertEqual(left.count, 16000 - 6400)
        XCTAssertEqual(left, Array(ramp(16000).prefix(16000 - 6400)))
        XCTAssertTrue(right.allSatisfy { $0 == 0 })
    }

    func testLateChunkForAlreadyWrittenTimeIsDropped() {
        var m = MeetingMixer(latency: 0)
        m.placeMe(ramp(16_000), at: 0)
        _ = m.drain(now: 16_000)                    // them padded with a second of silence
        m.placeThem(ramp(20_000, from: 100), at: 0) // that second finally arrives
        XCTAssertEqual(m.them.droppedFrames, 16_000)
        XCTAssertEqual(m.them.end, 20_000)
    }

    func testFlushPadsBothSidesToTheSameLength() {
        var m = MeetingMixer(latency: 6400)
        m.placeMe(ramp(100), at: 0)
        m.placeThem(ramp(300), at: 0)
        let (left, right) = MeetingMixer.deinterleave(m.flush())
        XCTAssertEqual(left.count, 300)
        XCTAssertEqual(right.count, 300)
        XCTAssertTrue(left.suffix(200).allSatisfy { $0 == 0 })
    }

    /// One hour with the system-audio device running 200 ppm fast and the
    /// mic 200 ppm slow (worse than real hardware): without correction that
    /// is 1.44 s apart by the end. Both must stay within 100 ms of the clock.
    func testDriftOverAnHourStaysUnderOneHundredMilliseconds() {
        var m = MeetingMixer()
        let chunk = 160.0   // 10 ms of nominal audio
        var meSent = 0.0, themSent = 0.0
        var meRemainder = 0.0, themRemainder = 0.0
        var worst = 0
        var written = 0

        for tick in 0..<(3600 * 100) {
            let now = Int(Double(tick + 1) * chunk)
            let at = Int(Double(tick) * chunk)

            // Devices deliver slightly more / fewer samples than the clock says.
            themRemainder += chunk * 1.000_2
            let themCount = Int(themRemainder); themRemainder -= Double(themCount)
            meRemainder += chunk * 0.999_8
            let meCount = Int(meRemainder); meRemainder -= Double(meCount)

            m.placeThem([Int16](repeating: 1, count: themCount), at: at)
            m.placeMe([Int16](repeating: 1, count: meCount), at: at)
            themSent += Double(themCount); meSent += Double(meCount)

            if tick % 10 == 0 { written += m.drain(now: now).count / 2 }
            worst = max(worst, abs(m.them.end - now), abs(m.me.end - now))
        }

        XCTAssertGreaterThan(themSent - meSent, 20_000)  // the drift was real: ~1.44 s
        XCTAssertLessThan(worst, 1600, "a channel strayed \(worst) frames from the clock")
        XCTAssertLessThan(abs(m.me.end - m.them.end), 1600)
        XCTAssertGreaterThan(written, 3599 * 16000)
    }

    func testClockConvertsHostTicksToFrames() {
        let clock = MeetingClock(startHostTime: 1_000, sampleRate: 16000, nanosPerTick: 1)
        XCTAssertEqual(clock.frame(at: 1_000), 0)
        XCTAssertEqual(clock.frame(at: 1_000 + 1_000_000_000), 16000)
        XCTAssertEqual(clock.frame(at: 1_000 + 62_500), 1)
        XCTAssertEqual(clock.frame(at: 0), 0)
    }

    func testRMS() {
        XCTAssertEqual(MeetingMixer.rms([]), 0)
        XCTAssertEqual(MeetingMixer.rms([0, 0]), 0)
        XCTAssertEqual(MeetingMixer.rms([16384, -16384]), 0.5, accuracy: 1e-9)
    }
}
