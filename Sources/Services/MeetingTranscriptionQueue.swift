import Foundation

/// Parakeet (through FluidAudio) as the meeting pipeline's `SpeechEngine`.
/// Each window first waits for any dictation to finish, so a long meeting
/// never makes a dictation wait more than one window (well under a second).
struct ParakeetSpeechEngine: SpeechEngine {
    let worker: TranscriptionWorker

    var model: TranscriptModel { ModelIntegrity.transcriptModel }

    func transcribeWindow(_ samples: [Float]) async throws -> [TimedToken] {
        await worker.waitForDictationIdle()
        return try await worker.transcribeWindow(samples)
    }
}

/// Transcribes finished meetings one at a time, first in, first out, and
/// writes transcript.json / transcript.md next to the audio.
final class MeetingTranscriptionQueue {

    struct Outcome {
        var folder: URL
        var segments: Int
        var audioSeconds: Double
        var processingSeconds: Double
        var error: String?
        /// Voices long enough to ask about that nobody recognised.
        var unknownSpeakers = 0
        /// Why the "them" channel has no speaker labels, if it has none.
        var diarizationNote: String?
    }

    /// Called on an arbitrary thread after each meeting.
    var onFinished: (@Sendable (Outcome) -> Void)?

    /// Meeting id and how far along it is, 0 to 1. Arbitrary thread.
    var onProgress: (@Sendable (String, Double) -> Void)?

    private let worker: TranscriptionWorker
    private let engine: SpeechEngine
    private let diarizer: SpeakerDiarizer?
    private var continuation: AsyncStream<URL>.Continuation?
    private var consumer: Task<Void, Never>?

    init(worker: TranscriptionWorker, engine: SpeechEngine? = nil, diarizer: SpeakerDiarizer? = SpeakerDiarizer()) {
        self.worker = worker
        self.engine = engine ?? ParakeetSpeechEngine(worker: worker)
        self.diarizer = diarizer
        let (stream, continuation) = AsyncStream<URL>.makeStream(bufferingPolicy: .unbounded)
        self.continuation = continuation
        consumer = Task.detached(priority: .utility) { [weak self] in
            for await folder in stream {
                guard let self else { return }
                let outcome = await self.transcribe(folder)
                self.onFinished?(outcome)
            }
        }
    }

    deinit {
        continuation?.finish()
        consumer?.cancel()
    }

    /// Marks the meeting pending and queues it.
    func enqueue(_ folder: URL) {
        MeetingStore.setTranscriptStatus(.pending, in: folder)
        continuation?.yield(folder)
    }

    /// The whole job for one meeting. Also used directly by the CLI.
    func transcribe(_ folder: URL) async -> Outcome {
        let report = { [onProgress] (done: Double) -> Void in onProgress?(folder.lastPathComponent, done) }
        let started = Date()
        var outcome = Outcome(folder: folder, segments: 0, audioSeconds: 0, processingSeconds: 0, error: nil)
        if MeetingStore.readMeta(in: folder)?.transcriptStatus != .pending {
            MeetingStore.setTranscriptStatus(.pending, in: folder)
        }
        do {
            while !worker.state.isReady {
                if case .failed(let why) = worker.state { throw QueueError.model(why) }
                try await Task.sleep(nanoseconds: 500_000_000)
            }
            let channels = try Self.loadChannels(folder.appendingPathComponent(MeetingStore.audioFileName))
            outcome.audioSeconds = Double(channels.me.count) / 16000

            let me = try await MeetingTranscriber.transcribe(channels.me, channel: .me, engine: engine,
                progress: { report($0 * 0.45) })
            let themTokens = try await MeetingTranscriber.tokens(
                channels.them, engine: engine, progress: { report(0.45 + $0 * 0.45) })
            report(0.9)

            // Who said what on the "them" channel. A failure here costs the
            // labels, never the transcript.
            var turns: [SpeakerTurn] = []
            var speakers: MeetingSpeakers?
            if let diarizer, !themTokens.isEmpty {
                do {
                    await worker.waitForDictationIdle()
                    let found = try await diarizer.diarize(channels.them)
                    turns = found.turns
                    speakers = MeetingSpeakers.make(
                        turns: found.turns, embeddings: found.embeddings, people: PeopleStore.load())
                    Log.info(String(
                        format: "Diarized %@: %d voice(s) in %.1fs", folder.lastPathComponent,
                        speakers?.clusters.count ?? 0, found.seconds))
                } catch {
                    outcome.diarizationNote = error.localizedDescription
                    Log.error("Diarization failed for \(folder.lastPathComponent): \(error.localizedDescription)")
                }
            }
            var them = SegmentBuilder.segments(from: themTokens, channel: .them, turns: turns)
            if let speakers {
                let names = speakers.names
                for i in them.indices { if let c = them[i].cluster, let n = names[c] { them[i].speaker = n } }
                try MeetingStore.writeSpeakers(speakers, in: folder)
                outcome.unknownSpeakers = speakers.unknown.count
            }
            let segments = SegmentBuilder.merge(me, them)

            let file = MeetingTranscriptFile(model: engine.model, transcribedAt: Date(), segments: segments)
            try MeetingStore.writeTranscript(file, title: MeetingStore.title(for: folder), in: folder)
            MeetingStore.setTranscriptStatus(.done, in: folder)
            outcome.segments = segments.count
        } catch {
            outcome.error = error.localizedDescription
            MeetingStore.setTranscriptStatus(.failed, error: error.localizedDescription, in: folder)
            Log.error("Meeting \(folder.lastPathComponent) transcription failed: \(error.localizedDescription)")
        }
        outcome.processingSeconds = Date().timeIntervalSince(started)
        if outcome.error == nil {
            Log.info(String(
                format: "Meeting %@ transcribed — %d segments, %.0fs of audio in %.1fs",
                folder.lastPathComponent, outcome.segments, outcome.audioSeconds, outcome.processingSeconds))
        }
        return outcome
    }

    enum QueueError: LocalizedError {
        case model(String)
        case audio(String)

        var errorDescription: String? {
            switch self {
            case .model(let why): return "The speech model is not available: \(why)"
            case .audio(let why): return "The meeting audio could not be read: \(why)"
            }
        }
    }

    /// The stereo WAV as two 16 kHz float channels. Trusts the file size, not
    /// the header, so a recovered file reads the same as a finished one.
    static func loadChannels(_ url: URL) throws -> (me: [Float], them: [Float]) {
        guard case .usable(let probe) = WavRecovery.probe(url, channels: [2]) else {
            throw QueueError.audio("not a usable stereo recording")
        }
        guard probe.sampleRate == 16000 else { throw QueueError.audio("unexpected sample rate \(probe.sampleRate)") }
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let frames = probe.frames
        var me = [Float](repeating: 0, count: frames)
        var them = [Float](repeating: 0, count: frames)
        data.withUnsafeBytes { raw in
            let pcm = raw.baseAddress!.advanced(by: WavWriter.headerBytes)
                .assumingMemoryBound(to: Int16.self)
            for i in 0..<frames {
                me[i] = Float(Int16(littleEndian: pcm[2 * i])) / 32768
                them[i] = Float(Int16(littleEndian: pcm[2 * i + 1])) / 32768
            }
        }
        return (me, them)
    }
}
