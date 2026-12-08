import Foundation

/// Lines up two independently clocked audio sources ("me" = microphone,
/// "them" = system audio) on one shared timeline, so they can be written as
/// the left and right channels of a single WAV.
///
/// How alignment works: every chunk arrives with the host time of its first
/// captured sample, converted to a frame position on the meeting's timeline
/// (16 kHz frames since the meeting started). Each channel compares that
/// position with where its next sample would land if the audio simply ran on
/// (`end`), and corrects the difference:
///
/// - A large jump (over `hardLimit`, 200 ms): a real discontinuity, such as a
///   source that started late or a device that restarted. Corrected at once,
///   with silence for a gap or by dropping the overlapping samples.
/// - Anything smaller is averaged first (`smoothedError`). Per-chunk
///   timestamps wobble: a sample-rate converter hands back its output in
///   uneven batches, so the mic's chunks swing by up to ~80 ms around the
///   true time. Reacting to each wobble would insert and drop audio
///   constantly. Only once the average strays beyond `tolerance` (20 ms) is
///   it corrected, in one step.
///
/// Clock drift between the two devices (10–100 ppm in practice, 36–360 ms
/// over an hour) shows up as a slowly growing average, so it gets corrected
/// every time it reaches the tolerance and can never build up. Each channel
/// stays within about `tolerance` of the host clock, which keeps the two
/// channels within ~40 ms of each other for the whole meeting.
///
/// A side that sends nothing at all (no audio playing, a tap that delivers
/// no buffers) is padded with silence once the shared clock has moved more
/// than the mixer's latency past it, so the other channel is never held back.
struct ChannelTimeline {

    /// 20 ms at 16 kHz.
    static let defaultTolerance = 320
    /// 200 ms at 16 kHz.
    static let defaultHardLimit = 3200
    /// Weight of each new chunk in the running average.
    static let smoothing = 0.1

    let tolerance: Int
    let hardLimit: Int

    /// Timeline position of `buffered[0]`.
    private(set) var start = 0
    /// Samples placed but not yet written.
    private(set) var buffered: [Int16] = []
    /// Silence inserted for gaps, and samples dropped for overlaps.
    private(set) var paddedFrames = 0
    private(set) var droppedFrames = 0
    /// Running average of (timestamp position − contiguous position).
    private(set) var smoothedError = 0.0
    private var hasAudio = false

    /// Timeline position where the next sample belongs.
    var end: Int { start + buffered.count }

    init(tolerance: Int = ChannelTimeline.defaultTolerance,
         hardLimit: Int = ChannelTimeline.defaultHardLimit) {
        self.tolerance = tolerance
        self.hardLimit = hardLimit
    }

    /// Places a chunk whose first sample was captured at timeline `position`.
    mutating func place(_ samples: [Int16], at position: Int) {
        guard !samples.isEmpty else { return }
        let error = position - end
        var correction = 0
        if !hasAudio || abs(error) > hardLimit {
            correction = error
            smoothedError = 0
        } else {
            smoothedError += (Double(error) - smoothedError) * Self.smoothing
            if abs(smoothedError) > Double(tolerance) {
                correction = Int(smoothedError.rounded())
                smoothedError = 0
            }
        }
        hasAudio = true

        var chunk = samples[...]
        if correction > 0 {
            pad(correction)
        } else if correction < 0 {
            // Never reach back into frames already handed out for writing.
            let overlap = min(-correction, chunk.count)
            chunk = chunk.dropFirst(overlap)
            droppedFrames += overlap
        }
        buffered.append(contentsOf: chunk)
    }

    /// Fills with silence up to `position` (exclusive), if not already there.
    mutating func pad(through position: Int) {
        if position > end { pad(position - end) }
    }

    /// Removes and returns everything before `position`.
    mutating func take(upTo position: Int) -> ArraySlice<Int16> {
        let count = max(0, min(position - start, buffered.count))
        let head = buffered[0..<count]
        buffered.removeFirst(count)
        start += count
        return head
    }

    private mutating func pad(_ frames: Int) {
        buffered.append(contentsOf: repeatElement(0, count: frames))
        paddedFrames += frames
    }
}

struct MeetingMixer {

    static let sampleRate = 16000
    /// How long to wait for a late chunk before giving up and writing silence
    /// in its place: 0.4 s. Covers the mic's ~90 ms buffers plus scheduling
    /// slack, and is also the most a crash can cost beyond what is on disk.
    static let defaultLatency = 6400

    let latency: Int
    var me: ChannelTimeline
    var them: ChannelTimeline
    /// Frames already handed out (and so written to disk).
    private(set) var written = 0

    init(latency: Int = MeetingMixer.defaultLatency,
         tolerance: Int = ChannelTimeline.defaultTolerance) {
        self.latency = latency
        me = ChannelTimeline(tolerance: tolerance)
        them = ChannelTimeline(tolerance: tolerance)
    }

    mutating func placeMe(_ samples: [Int16], at position: Int) {
        me.place(samples, at: position)
    }

    mutating func placeThem(_ samples: [Int16], at position: Int) {
        them.place(samples, at: position)
    }

    /// Returns interleaved stereo frames (left = me, right = them) that are
    /// ready to write, given the shared clock's current position `now`.
    mutating func drain(now: Int) -> [Int16] {
        let committed = now - latency
        if committed > written {
            me.pad(through: committed)
            them.pad(through: committed)
        }
        return emit(upTo: min(me.end, them.end))
    }

    /// Everything left, both channels padded to the same length. For stop.
    mutating func flush() -> [Int16] {
        let last = max(me.end, them.end)
        me.pad(through: last)
        them.pad(through: last)
        return emit(upTo: last)
    }

    private mutating func emit(upTo position: Int) -> [Int16] {
        guard position > written else { return [] }
        let left = me.take(upTo: position)
        let right = them.take(upTo: position)
        written = position
        return Self.interleave(left, right)
    }

    /// L R L R …, from two equally long channels.
    static func interleave(_ left: ArraySlice<Int16>, _ right: ArraySlice<Int16>) -> [Int16] {
        precondition(left.count == right.count, "channels must be the same length")
        var out = [Int16](repeating: 0, count: left.count * 2)
        var i = 0
        for (l, r) in zip(left, right) {
            out[i] = l
            out[i + 1] = r
            i += 2
        }
        return out
    }

    /// Splits interleaved stereo back into its two channels.
    static func deinterleave(_ frames: [Int16]) -> (left: [Int16], right: [Int16]) {
        var left = [Int16](), right = [Int16]()
        left.reserveCapacity(frames.count / 2)
        right.reserveCapacity(frames.count / 2)
        var i = 0
        while i + 1 < frames.count {
            left.append(frames[i])
            right.append(frames[i + 1])
            i += 2
        }
        return (left, right)
    }

    /// Root-mean-square level, 0…1.
    static func rms(_ samples: [Int16]) -> Double {
        guard !samples.isEmpty else { return 0 }
        let sum = samples.reduce(0.0) { $0 + Double($1) * Double($1) }
        return (sum / Double(samples.count)).squareRoot() / 32768.0
    }
}

/// Converts mach host time to a frame position on the meeting timeline.
struct MeetingClock {
    let startHostTime: UInt64
    let sampleRate: Int
    /// Nanoseconds per host-time tick (`mach_timebase_info` numer / denom).
    let nanosPerTick: Double

    func frame(at hostTime: UInt64) -> Int {
        let ticks = hostTime >= startHostTime
            ? Double(hostTime - startHostTime)
            : -Double(startHostTime - hostTime)
        return Int((ticks * nanosPerTick / 1e9 * Double(sampleRate)).rounded())
    }
}
