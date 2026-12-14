import AVFoundation
import AppKit
import CoreGraphics
import Foundation

/// Headless companion to the app. Everything the dictation pipeline does can be
/// exercised here — including crashing on purpose — so the crash-safety claims
/// are tested rather than asserted.
///
///   sensen-cli selftest              transcribe the generated fixtures
///   sensen-cli transcribe <file>     one file, prints the transcript
///   sensen-cli models                where the model lives, whether it is cached
///   sensen-cli simulate-crash <wav>  write audio, then die before finalizing
///   sensen-cli recover [dir]         repair + transcribe abandoned recordings
///   sensen-cli tap-probe             can we create a keyboard tap right now?
///   sensen-cli meeting-record <s>    record a meeting (mic + system audio) headless
///   sensen-cli meeting-transcribe <dir>  write transcript.json / transcript.md
///   sensen-cli meeting-relines <dir>     rebuild the lines from timeline.json, no model
///   sensen-cli diarize <wav>...          voices on the "them" channel, and how alike they are

Log.echoToStdout = true

let args = Array(CommandLine.arguments.dropFirst())

// For trying things without touching the real ~/Library/Application Support/Sensen.
if let dir = ProcessInfo.processInfo.environment["SENSEN_DATA_DIR"], !dir.isEmpty {
    AppPaths.rootOverride = URL(fileURLWithPath: dir, isDirectory: true)
}
let command = args.first ?? "help"

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("error: \(message)\n".utf8))
    exit(1)
}

/// Tiny lock-guarded box for values shared with @Sendable callbacks.
final class Atomic<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T
    init(_ value: T) { stored = value }
    var value: T {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
    func mutate(_ change: (inout T) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        change(&stored)
    }
}

func fixturesDirectory() -> URL {
    // Scripts/make_fixtures.sh writes next to the repo root.
    let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    return cwd.appendingPathComponent("Fixtures")
}

/// Loads the model once for whatever the command needs.
func makeWorker() async -> TranscriptionWorker {
    let worker = TranscriptionWorker()
    worker.onStateChange = { state in
        switch state {
        case .downloading(let fraction, let detail):
            let percent = Int(fraction * 100)
            print("  downloading \(percent)% — \(detail)")
        case .verifying:
            print("  verifying model against pinned hashes…")
        case .loading:
            print("  loading model…")
        case .ready:
            print("  model ready")
        case .failed(let why):
            print("  model failed: \(why)")
        case .notReady:
            break
        }
    }
    let started = Date()
    await worker.prepare()
    print(String(format: "  startup took %.1fs", Date().timeIntervalSince(started)))
    guard worker.state.isReady else { fail("model did not load") }
    return worker
}

func transcribe(_ worker: TranscriptionWorker, _ url: URL) async -> TranscriptionWorker.Output? {
    do {
        return try await worker.transcribeNow(url: url)
    } catch {
        print("  transcription failed: \(error.localizedDescription)")
        return nil
    }
}

switch command {

case "models":
    let dir = TranscriptionWorker.modelCacheDirectory
    print("Model directory: \(dir.path)")
    print("Cached: \(TranscriptionWorker.modelsAreCached ? "yes" : "no")")
    if let size = try? FileManager.default.subpathsOfDirectory(atPath: dir.path)
        .compactMap({ try? FileManager.default.attributesOfItem(
            atPath: dir.appendingPathComponent($0).path)[.size] as? NSNumber })
        .reduce(0, { $0 + $1.int64Value })
    {
        print(String(format: "Size on disk: %.2f GB", Double(size) / 1_073_741_824))
    }

case "tap-probe":
    // Does an active tap work with the permissions we have right now?
    let mask: CGEventMask = (1 << CGEventType.keyDown.rawValue)
    let tap = CGEvent.tapCreate(
        tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
        eventsOfInterest: mask,
        callback: { _, _, event, _ in Unmanaged.passUnretained(event) }, userInfo: nil)
    let permissions = PermissionsService()
    let snapshot = permissions.snapshot()
    print("Accessibility:    \(snapshot.accessibility)")
    print("Input Monitoring: \(snapshot.inputMonitoring)")
    print("Microphone:       \(snapshot.microphone)")
    print("Active tap creation: \(tap != nil ? "SUCCEEDED" : "FAILED")")
    exit(tap != nil ? 0 : 1)

case "transcribe":
    guard args.count > 1 else { fail("usage: sensen-cli transcribe <file.wav>") }
    let url = URL(fileURLWithPath: args[1])
    let worker = await makeWorker()
    guard let output = await transcribe(worker, url) else { fail("no transcript") }
    print("")
    print(output.text)
    print("")
    print(String(
        format: "  %.1fs audio in %.2fs (%.0f× realtime), confidence %.2f",
        output.audioDuration, output.processingTime, output.realtimeFactor, output.confidence))

case "selftest":
    let dir = fixturesDirectory()
    struct Case { let file: String; let mustContain: [String]; let label: String }
    let cases = [
        Case(file: "en_short.wav", mustContain: ["quick brown fox"], label: "English"),
        Case(file: "fr_short.wav", mustContain: ["bonjour"], label: "French"),
        Case(file: "en_long.wav", mustContain: ["quick brown fox"], label: "English, long"),
        Case(file: "silence.wav", mustContain: [], label: "Silence"),
    ]

    print("Sensen selftest")
    print("Fixtures: \(dir.path)")
    let worker = await makeWorker()

    var failures = 0
    for testCase in cases {
        let url = dir.appendingPathComponent(testCase.file)
        guard FileManager.default.fileExists(atPath: url.path) else {
            print("  SKIP  \(testCase.label): \(testCase.file) not generated")
            continue
        }
        guard let output = await transcribe(worker, url) else {
            print("  FAIL  \(testCase.label): no result")
            failures += 1
            continue
        }
        let lowered = output.text.lowercased()
        let missing = testCase.mustContain.filter { !lowered.contains($0.lowercased()) }

        if testCase.mustContain.isEmpty {
            // Silence must not hallucinate words.
            let words = output.text.split(separator: " ").count
            if words > 2 {
                print("  FAIL  \(testCase.label): expected near-silence, got \(words) words")
                failures += 1
            } else {
                print("  ok    \(testCase.label): produced \(words) word(s)")
            }
        } else if missing.isEmpty {
            print(String(
                format: "  ok    %@ — %.0f× realtime, %d chars",
                testCase.label, output.realtimeFactor, output.text.count))
            print("        “\(output.text.prefix(90))\(output.text.count > 90 ? "…" : "")”")
        } else {
            print("  FAIL  \(testCase.label): missing \(missing)")
            print("        got: \(output.text)")
            failures += 1
        }
    }

    print(failures == 0 ? "\nAll checks passed." : "\n\(failures) check(s) failed.")
    exit(failures == 0 ? 0 : 1)

case "simulate-crash":
    // Streams a fixture through the real WavWriter and dies before finalizing,
    // exactly like a force-quit mid-sentence.
    guard args.count > 1 else { fail("usage: sensen-cli simulate-crash <source.wav> [dir]") }
    let source = URL(fileURLWithPath: args[1])
    let dir = args.count > 2
        ? URL(fileURLWithPath: args[2])
        : AppPaths.inflight
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

    guard let data = try? Data(contentsOf: source), data.count > WavWriter.headerBytes else {
        fail("cannot read \(source.path)")
    }
    var job = RecordingJob()
    job.state = .recording
    let destination = JobStore.wavURL(for: job, in: dir)
    JobStore.save(job, in: dir)

    do {
        let writer = try WavWriter(url: destination)
        let payload = data.dropFirst(WavWriter.headerBytes)
        let samples = payload.withUnsafeBytes { raw -> [Int16] in
            Array(raw.bindMemory(to: Int16.self))
        }
        // Write in realistic chunks, syncing as the recorder would.
        var index = 0
        let chunk = 1600
        while index < samples.count {
            let end = min(index + chunk, samples.count)
            try writer.append(Array(samples[index..<end]))
            index = end
            if index % (chunk * 20) == 0 { writer.sync() }
        }
        writer.sync()
        print("Wrote \(samples.count) frames to \(destination.lastPathComponent) — crashing now")
    } catch {
        fail(error.localizedDescription)
    }
    fflush(stdout)
    // No finalize(), no clean exit: the header stays zeroed, like a real crash.
    exit(9)

case "record":
    // Exercises the real capture path — engine, converter, incremental writer —
    // against whatever the default input device is.
    let seconds = Double(args.count > 1 ? args[1] : "3") ?? 3
    let dir = AppPaths.inflight
    AppPaths.ensure()

    var job = RecordingJob()
    let destination = JobStore.wavURL(for: job, in: dir)
    let recorder = RecorderEngine()
    recorder.onFailure = { print("  recorder problem: \($0)") }

    do {
        try recorder.start(writingTo: destination)
    } catch {
        fail(error.localizedDescription)
    }
    print("Recording \(seconds)s from the default input…")
    try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    let outcome = recorder.stop()
    print(String(
        format: "  wrote %d frames (%.2fs)%@",
        outcome.frames, outcome.duration, outcome.truncated ? " [truncated]" : ""))

    guard case .usable(let probe) = WavRecovery.probe(destination) else {
        fail("the recording did not come out as a readable WAV")
    }
    print(String(
        format: "  %@: %.2fs, %dHz mono, header %@",
        destination.lastPathComponent, probe.duration, probe.sampleRate,
        probe.needsRepair ? "UNFINALIZED" : "finalized"))

    job.state = .finalized
    job.durationSeconds = probe.duration
    JobStore.save(job, in: dir)

    let worker = await makeWorker()
    if let output = await transcribe(worker, destination) {
        print("\nHeard: \(output.text.isEmpty ? "(nothing — silence or room noise)" : output.text)")
    }
    JobStore.remove(job, in: dir)

case "preview":
    // Headless check of the live-preview loop: streams a fixture into the
    // PreviewEngine at real-time pace and prints each partial as it lands.
    guard args.count > 1 else { fail("usage: sensen-cli preview <file.wav>") }
    let url = URL(fileURLWithPath: args[1])

    let worker = await makeWorker()
    let engine = PreviewEngine(worker: worker)
    let partials = Atomic<[String]>([])
    engine.onPartial = { text in
        partials.mutate { $0.append(text) }
        print("  partial: \(text)")
    }

    guard let file = try? AVAudioFile(forReading: url),
          file.processingFormat.sampleRate == 16000,
          let pcm = AVAudioPCMBuffer(
            pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
          (try? file.read(into: pcm)) != nil,
          let channel = pcm.floatChannelData?[0]
    else { fail("cannot read \(url.lastPathComponent) as 16 kHz audio") }

    let samples = Array(UnsafeBufferPointer(start: channel, count: Int(pcm.frameLength)))
    let duration = Double(samples.count) / 16000.0

    print("Streaming \(String(format: "%.1f", duration))s at real-time pace…")
    engine.start()
    let chunk = 1600  // 100 ms
    var index = 0
    while index < samples.count {
        let end = min(index + chunk, samples.count)
        engine.consume(Array(samples[index..<end]))
        index = end
        try? await Task.sleep(nanoseconds: 100_000_000)
    }
    try? await Task.sleep(nanoseconds: 1_600_000_000)
    engine.stop()

    let count = partials.value.count
    print(count > 0 ? "\nPASS — \(count) live partial(s) while streaming" : "\nFAIL — no partials arrived")
    exit(count > 0 ? 0 : 1)

case "tidy":
    // Checks the on-device Apple Intelligence cleanup path.
    print("Tidy available: \(TidyService.isAvailable)")
    if let reason = TidyService.unavailableReason {
        print("Reason: \(reason)")
        exit(1)
    }
    let sample = args.count > 1
        ? args[1]
        : "um so basically the thing is uh we should we should ship the sensen app tomorrow I think"
    print("Input:  \(sample)")
    let started = Date()
    if let cleaned = await TidyService.tidy(sample) {
        print("Output: \(cleaned)")
        print(String(format: "Took %.1fs", Date().timeIntervalSince(started)))
    } else {
        print("Tidy declined (kept the original) — this is the safe fallback path.")
    }

case "gaze-probe":
    // Verifies Gaze Mode's aiming: warps the pointer to the given screen
    // point (or uses its current position), then acquires, raises and
    // focuses whatever is there — exactly what recording start does.
    if args.count > 2, let x = Double(args[1]), let y = Double(args[2]) {
        CGWarpMouseCursorPosition(CGPoint(x: x, y: y))
        usleep(150_000)
    }
    let pointer = CGEvent(source: nil)?.location ?? .zero
    print("Pointer at (\(Int(pointer.x)), \(Int(pointer.y))) — acquiring…")

    guard let target = GazeTargetService.acquireUnderPointer() else {
        print("Nothing acquirable there (desktop, our own UI, or AX refused).")
        exit(1)
    }
    print("App:        \(target.appName ?? "?") (\(target.bundleID ?? "?"), pid \(target.pid))")
    print("Text input: \(target.foundInput ? "found and focused" : "none found — window raised only")")
    if let frame = target.inputFrame {
        print(String(
            format: "Input box:  x=%.0f y=%.0f  %.0f×%.0f (Cocoa coords)",
            frame.origin.x, frame.origin.y, frame.width, frame.height))
    }
    usleep(400_000)
    let front = NSWorkspace.shared.frontmostApplication
    let raised = front?.processIdentifier == target.pid
    print("Frontmost:  \(front?.localizedName ?? "?") — \(raised ? "raise CONFIRMED" : "raise did not take")")
    exit(raised ? 0 : 1)

case "devices":
    let devices = AudioInputDevices.all()
    let defaultDevice = AudioInputDevices.defaultInput()
    print("Input devices:")
    for device in devices {
        let marker = device.id == defaultDevice?.id ? "  (system default)" : ""
        print("  \(device.name)\(marker)")
        print("      uid: \(device.uid)")
    }

case "recover":
    let dir = args.count > 1 ? URL(fileURLWithPath: args[1]) : AppPaths.inflight
    let files = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
    let wavs = files.filter { $0.hasSuffix(".wav") }.map { dir.appendingPathComponent($0) }
    guard !wavs.isEmpty else {
        print("Nothing to recover in \(dir.path)")
        exit(0)
    }
    print("Recovering \(wavs.count) file(s) from \(dir.path)")

    var usable: [URL] = []
    for wav in wavs {
        switch WavRecovery.probe(wav) {
        case .usable(let probe):
            if probe.needsRepair {
                WavRecovery.repair(wav)
                print(String(
                    format: "  repaired %@ (%.1fs, header said %d bytes)",
                    wav.lastPathComponent, probe.duration, probe.declaredDataBytes))
            } else {
                print(String(format: "  intact   %@ (%.1fs)", wav.lastPathComponent, probe.duration))
            }
            usable.append(wav)
        case .tooShort(let probe):
            print(String(format: "  too short %@ (%.2fs)", wav.lastPathComponent, probe.duration))
        case .invalid(let reason):
            print("  invalid  \(wav.lastPathComponent): \(reason)")
        }
    }

    guard !usable.isEmpty else { exit(1) }
    let worker = await makeWorker()
    for wav in usable {
        if let output = await transcribe(worker, wav) {
            print("\n\(wav.lastPathComponent):")
            print(output.text)
        }
    }

case "meeting-record":
    // Headless smoke test of meeting capture: mic + system audio into a
    // scratch data folder, then per-channel levels from the file on disk.
    guard args.count > 1, let seconds = Double(args[1]), seconds > 0 else {
        fail("usage: sensen-cli meeting-record <seconds>")
    }
    guard MeetingRecorder.isSupported else { fail("meeting capture needs macOS 14.2 or later") }
    let scratch = FileManager.default.temporaryDirectory
        .appendingPathComponent("sensen-meeting-\(Int(Date().timeIntervalSince1970))")
    AppPaths.rootOverride = scratch
    AppPaths.ensure()

    let recorder = MeetingRecorder()
    recorder.onFailure = { message in print("  failure: \(message)") }
    do {
        let session = try recorder.start()
        print("Recording meeting \(session.id) for \(seconds)s…")
    } catch {
        fail(error.localizedDescription)
    }
    try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    guard let finished = recorder.stop() else { fail("nothing was recorded") }

    let audio = finished.folder.appendingPathComponent(MeetingStore.audioFileName)
    print(String(format: "  duration   %.2fs", finished.durationSeconds))
    print("  folder     \(finished.folder.path)")
    print("  alignment  padded me \(finished.paddedMe) / them \(finished.paddedThem) frames, "
        + "dropped me \(finished.droppedMe) / them \(finished.droppedThem) frames")
    if let error = finished.error { print("  error      \(error)") }

    guard let data = try? Data(contentsOf: audio), data.count > WavWriter.headerBytes else {
        fail("could not read \(audio.path)")
    }
    let pcm: [Int16] = data.dropFirst(WavWriter.headerBytes).withUnsafeBytes {
        Array($0.bindMemory(to: Int16.self))
    }
    let (me, them) = MeetingMixer.deinterleave(pcm)
    func dbfs(_ rms: Double) -> String { rms > 0 ? String(format: "%.1f dBFS", 20 * log10(rms)) : "silent" }
    let meRMS = MeetingMixer.rms(me), themRMS = MeetingMixer.rms(them)
    print(String(format: "  me   (L)   RMS %.5f  %@", meRMS, dbfs(meRMS)))
    print(String(format: "  them (R)   RMS %.5f  %@", themRMS, dbfs(themRMS)))
    if let meta = try? String(contentsOf: finished.folder.appendingPathComponent(MeetingStore.metaFileName), encoding: .utf8) {
        print("  meta.json\n" + meta)
    }

case "meeting-transcribe":
    // Transcribes a meeting folder (audio.wav + meta.json) in place.
    guard args.count > 1 else { fail("usage: sensen-cli meeting-transcribe <meeting-folder>") }
    let folder = URL(fileURLWithPath: args[1], isDirectory: true)
    guard MeetingStore.readMeta(in: folder) != nil else { fail("no meta.json in \(folder.path)") }
    let worker = await makeWorker()
    let queue = MeetingTranscriptionQueue(worker: worker)
    let outcome = await queue.transcribe(folder)
    if let error = outcome.error { fail(error) }
    print(String(
        format: "Transcribed %.1fs of stereo audio (both channels) in %.2fs — %.0f× realtime, %d segments",
        outcome.audioSeconds, outcome.processingSeconds,
        outcome.processingSeconds > 0 ? outcome.audioSeconds / outcome.processingSeconds : 0, outcome.segments))
    if let md = try? String(contentsOf: folder.appendingPathComponent(MeetingStore.transcriptMarkdownName), encoding: .utf8) {
        print("\n" + md)
    }

case "meeting-relines":
    // Rebuilds a meeting's lines from its timeline.json with the current rules.
    guard args.count > 1 else { fail("usage: sensen-cli meeting-relines <meeting-folder>") }
    let folder = URL(fileURLWithPath: args[1], isDirectory: true)
    do {
        guard try MeetingStore.rebuildLines(in: folder) else { fail("no timeline.json in \(folder.path)") }
        print("Rebuilt the lines of \(folder.lastPathComponent)")
    } catch { fail(error.localizedDescription) }

case "speaker-name":
    // Says who a voice in a meeting is, as the app's "Who is this?" card does.
    guard args.count > 3 else { fail("usage: sensen-cli speaker-name <meeting-folder> <S1> <name>") }
    let folder = URL(fileURLWithPath: args[1], isDirectory: true)
    do {
        let person = try VoiceLibrary.assign(cluster: args[2], in: folder, to: .newPerson(args[3...].joined(separator: " ")))
        print("\(args[2]) is \(person.name) (\(person.embeddings.count) voice sample(s))")
    } catch { fail(error.localizedDescription) }

case "diarize":
    // Diarizes the "them" channel of one or more stereo meeting WAVs and
    // prints each voice, then how similar every pair of voices is.
    let files = args.dropFirst().filter { !$0.hasPrefix("--") }
    guard !files.isEmpty else { fail("usage: sensen-cli diarize <audio.wav>... [--unverified]") }
    SpeakerDiarizer.allowUnverified = args.contains("--unverified")
    let diarizer = SpeakerDiarizer()
    var voices: [(label: String, embedding: [Float])] = []
    for path in files {
        let url = URL(fileURLWithPath: path)
        let channels: (me: [Float], them: [Float])
        do { channels = try MeetingTranscriptionQueue.loadChannels(url) } catch { fail("\(path): \(error.localizedDescription)") }
        let out: SpeakerDiarizer.Output
        do { out = try await diarizer.diarize(channels.them) } catch { fail(error.localizedDescription) }
        let time = SpeakerClusters.speakingTime(out.turns)
        print(String(format: "%@ — %.0fs of audio, %d voice(s), %.1fs", url.lastPathComponent,
                     Double(channels.them.count) / 16000, out.embeddings.count, out.seconds))
        for turn in out.turns {
            print(String(format: "    %7.2f–%7.2f  %@", turn.start, turn.end, turn.cluster))
        }
        for id in out.embeddings.keys.sorted() {
            print(String(format: "    %@: %.1fs of speech", id, time[id] ?? 0))
            voices.append(("\(url.deletingPathExtension().lastPathComponent):\(id)", out.embeddings[id]!))
        }
    }
    print("\ncosine similarity")
    for i in voices.indices {
        for j in voices.indices where j > i {
            print(String(format: "    %.3f  %@  ~  %@", VoiceMath.cosine(voices[i].embedding, voices[j].embedding),
                         voices[i].label, voices[j].label))
        }
    }

default:
    print("""
        sensen-cli — headless side of Sensen

          selftest                 transcribe the fixtures and check the text
          transcribe <file.wav>    transcribe one file
          models                   model cache location and size
          simulate-crash <wav>     write a recording, then die before finalizing
          recover [dir]            repair and transcribe abandoned recordings
          tap-probe                report permissions and whether a tap can be made
          meeting-record <seconds> record mic + system audio, report levels per channel
          meeting-transcribe <dir> transcribe a meeting folder into transcript.json/.md
          diarize <wav>...         voices on the "them" channel, and how alike they are
          speaker-name <dir> <S1> <name>   name a voice in a meeting (learns it)

        SENSEN_DATA_DIR=<dir> runs against another data folder.
        """)
}
