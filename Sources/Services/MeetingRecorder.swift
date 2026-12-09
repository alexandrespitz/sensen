import AVFoundation
import Foundation

/// Records a meeting: the microphone ("me", left) and everything the Mac
/// plays ("them", right) into one 16 kHz 16-bit stereo WAV, streamed to disk
/// as it arrives.
///
/// Both sources are timestamped with host time and placed on one shared
/// timeline by `MeetingMixer`, which pads silence for gaps (or a side with no
/// audio at all) and drops overlaps, so the channels stay aligned however
/// long the meeting runs. Every 100 ms whatever is ready goes to disk, so a
/// crash costs at most the mixer's latency window (0.4 s) plus one tick.
final class MeetingRecorder {

    enum MeetingError: LocalizedError {
        case unsupported
        case alreadyRecording

        var errorDescription: String? {
            switch self {
            case .unsupported: return "Meeting recording needs macOS 14.2 or later."
            case .alreadyRecording: return "A meeting is already being recorded."
            }
        }
    }

    struct Finished {
        var id: String
        var folder: URL
        var durationSeconds: Double
        /// Silence inserted / audio dropped to keep the channels aligned.
        var paddedMe: Int, paddedThem: Int, droppedMe: Int, droppedThem: Int
        var error: String?
    }

    /// System-audio capture exists from macOS 14.2; below that the feature is hidden.
    static var isSupported: Bool {
        if #available(macOS 14.2, *) { return true }
        return false
    }

    /// Fired if recording has to stop by itself (disk full, a source failing).
    var onFailure: (@Sendable (String) -> Void)?
    /// Fired once if the first minute of system audio is pure silence, which
    /// usually means macOS has not allowed Sensen to record it.
    var onSilentSystemAudio: (@Sendable () -> Void)?

    private let queue = DispatchQueue(label: "com.alexspitz.sensen.meeting", qos: .userInitiated)
    private let mic = RecorderEngine()
    private var tap: AnyObject?
    private var themConverter: AVAudioConverter?
    private var themFormat: AVAudioFormat?

    private var session: MeetingStore.Session?
    private var writer: WavWriter?
    private var mixer = MeetingMixer()
    private var clock: MeetingClock?
    private var timer: DispatchSourceTimer?
    private var lastSyncAt: CFAbsoluteTime = 0
    private var failure: String?
    private var silenceWatch = SilenceWatch()

    private let stateLock = NSLock()
    private var running = false

    var isRecording: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return running
    }

    // MARK: - Lifecycle

    /// Starts recording. Asks for the system-audio permission the first time.
    /// Blocking (it may wait on that prompt), so call it off the main thread.
    @discardableResult
    func start(event: MeetingEvent? = nil) throws -> MeetingStore.Session {
        guard #available(macOS 14.2, *) else { throw MeetingError.unsupported }
        guard !isRecording else { throw MeetingError.alreadyRecording }

        let session = try MeetingStore.begin(event: event)
        do {
            try queue.sync {
                writer = try WavWriter(
                    url: session.audioURL, sampleRate: MeetingMixer.sampleRate, channels: 2)
                mixer = MeetingMixer()
                silenceWatch = SilenceWatch()
                failure = nil
                var timebase = mach_timebase_info_data_t()
                mach_timebase_info(&timebase)
                clock = MeetingClock(
                    startHostTime: mach_absolute_time(), sampleRate: MeetingMixer.sampleRate,
                    nanosPerTick: Double(timebase.numer) / Double(timebase.denom))
                self.session = session
            }

            mic.onTimedSamples = { [weak self] samples, host in
                self?.queue.async { self?.placeMe(samples, host: host) }
            }
            mic.onFailure = { [weak self] message in
                self?.queue.async { self?.fail("microphone: \(message)") }
            }
            try mic.startMonitoring()

            let systemTap = SystemAudioTap()
            try systemTap.start { [weak self] buffer, host in
                self?.receiveThem(buffer, host: host)
            }
            tap = systemTap

            queue.sync { startTimer() }
            stateLock.lock(); running = true; stateLock.unlock()
            Log.info("Meeting \(session.id) recording")
            return session
        } catch {
            teardownSources()
            queue.sync {
                writer?.abort()
                writer = nil
                self.session = nil
            }
            // Nothing worth keeping yet: the folder holds an empty WAV.
            try? FileManager.default.removeItem(at: session.folder)
            throw error
        }
    }

    /// Stops, writes what is left, finalizes the WAV and meta.json, and moves
    /// the meeting out of inflight/.
    @discardableResult
    func stop() -> Finished? {
        guard isRecording else { return nil }
        teardownSources()
        stateLock.lock(); running = false; stateLock.unlock()

        return queue.sync { () -> Finished? in
            timer?.cancel()
            timer = nil
            guard let session, let writer else { return nil }
            if failure == nil { write(mixer.flush()) }
            let duration = writer.durationSeconds
            writer.finalize()
            self.writer = nil
            self.session = nil

            let end = session.start.addingTimeInterval(duration)
            let folder: URL
            do {
                folder = try MeetingStore.finish(session, end: end, durationSeconds: duration)
            } catch {
                Log.error("Could not finish meeting \(session.id): \(error.localizedDescription)")
                folder = session.folder
            }
            Log.info(String(format: "Meeting %@ stopped — %.1fs", session.id, duration))
            return Finished(
                id: folder.lastPathComponent, folder: folder, durationSeconds: duration,
                paddedMe: mixer.me.paddedFrames, paddedThem: mixer.them.paddedFrames,
                droppedMe: mixer.me.droppedFrames, droppedThem: mixer.them.droppedFrames,
                error: failure)
        }
    }

    // MARK: - Internals

    private func teardownSources() {
        mic.stop()
        mic.onTimedSamples = nil
        if #available(macOS 14.2, *), let systemTap = tap as? SystemAudioTap {
            systemTap.stop()
        }
        tap = nil
        themConverter = nil
        themFormat = nil
    }

    /// Mic chunks arrive already at 16 kHz mono. Meeting queue.
    private func placeMe(_ samples: [Float], host: UInt64) {
        guard let clock, writer != nil else { return }
        mixer.placeMe(Self.int16(samples), at: clock.frame(at: host))
    }

    /// Tap queue: convert to 16 kHz mono, then hand to the meeting queue.
    private func receiveThem(_ buffer: AVAudioPCMBuffer, host: UInt64) {
        if themConverter == nil || themFormat != buffer.format {
            guard let out = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: Double(MeetingMixer.sampleRate),
                channels: 1, interleaved: false),
                let converter = AVAudioConverter(from: buffer.format, to: out)
            else { return }
            converter.downmix = true
            themConverter = converter
            themFormat = buffer.format
        }
        guard let converter = themConverter else { return }

        let ratio = converter.outputFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 1024
        guard let out = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: capacity) else { return }
        var consumed = false
        var error: NSError?
        let status = converter.convert(to: out, error: &error) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return buffer
        }
        guard status != .error, out.frameLength > 0, let channel = out.floatChannelData?[0] else { return }
        let samples = Self.int16(Array(UnsafeBufferPointer(start: channel, count: Int(out.frameLength))))

        queue.async { [weak self] in
            guard let self, let clock = self.clock, self.writer != nil else { return }
            self.mixer.placeThem(samples, at: clock.frame(at: host))
        }
    }

    private func startTimer() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(100))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
        lastSyncAt = CFAbsoluteTimeGetCurrent()
    }

    private func tick() {
        guard let clock, writer != nil, failure == nil else { return }
        write(mixer.drain(now: clock.frame(at: mach_absolute_time())))
        let now = CFAbsoluteTimeGetCurrent()
        if now - lastSyncAt > 2.0 {
            lastSyncAt = now
            writer?.sync()
        }
    }

    private func write(_ frames: [Int16]) {
        guard !frames.isEmpty, let writer else { return }
        do {
            try writer.append(frames)
        } catch {
            fail(error.localizedDescription)
        }
        if !silenceWatch.verdictGiven,
           silenceWatch.observe(stride(from: 1, to: frames.count, by: 2).lazy.map { frames[$0] })
        {
            Log.error("No system audio in the first minute of the meeting — permission may be missing")
            onSilentSystemAudio?()
        }
    }

    private func fail(_ message: String) {
        guard failure == nil else { return }
        failure = message
        Log.error("Meeting recording stopped early: \(message)")
        onFailure?(message)
    }

    private static func int16(_ samples: [Float]) -> [Int16] {
        samples.map { Int16(max(-1, min(1, $0)) * 32767) }
    }
}
