import AVFoundation
import SwiftUI

/// Plays one recording. Meetings have me on the left and everyone else on the
/// right, which is tiring on headphones, so both are mixed to the middle.
@MainActor
final class RecordingPlayer: ObservableObject {
    @Published private(set) var time: Double = 0
    @Published private(set) var isPlaying = false
    @Published private(set) var duration: Double = 0

    private var file: AVAudioFile?
    private var engine: AVAudioEngine?
    private var node: AVAudioPlayerNode?
    private var timer: Timer?
    private var startedAt: Double = 0
    /// Stopping a node also ends its last buffer; this tells that apart from
    /// reaching the end.
    private var run = 0

    func open(_ url: URL) {
        close()
        file = try? AVAudioFile(forReading: url)
        duration = file.map { Double($0.length) / $0.processingFormat.sampleRate } ?? 0
        time = 0
    }

    func close() {
        pause()
        file = nil
    }

    func toggle() { isPlaying ? pause() : play(from: time >= duration - 0.05 ? 0 : time) }

    func seek(to second: Double) {
        let second = min(max(0, second), duration)
        if isPlaying { play(from: second) } else { time = second }
    }

    func play(from second: Double) {
        stopNode()
        guard let file else { return }
        let rate = file.processingFormat.sampleRate
        let first = AVAudioFramePosition(min(max(0, second), duration) * rate)
        guard first < file.length, let mono = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1) else { return }

        // A new engine each time follows a change of headphones or speakers.
        let engine = AVAudioEngine(), node = AVAudioPlayerNode(), middle = AVAudioMixerNode()
        engine.attach(node)
        engine.attach(middle)
        engine.connect(node, to: middle, format: file.processingFormat)
        engine.connect(middle, to: engine.mainMixerNode, format: mono)
        guard (try? engine.start()) != nil else { return }
        run += 1
        let thisRun = run
        node.scheduleSegment(
            file, startingFrame: first, frameCount: AVAudioFrameCount(file.length - first), at: nil,
            completionCallbackType: .dataPlayedBack
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.run == thisRun else { return }
                self.stopNode()
                self.time = 0
            }
        }
        node.play()
        self.engine = engine
        self.node = node
        startedAt = Double(first) / rate
        time = startedAt
        isPlaying = true
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    func pause() {
        tick()
        stopNode()
    }

    private func tick() {
        guard isPlaying, let engine, engine.isRunning else {
            if isPlaying { stopNode() }  // the output device went away
            return
        }
        guard let node, let at = node.lastRenderTime, let played = node.playerTime(forNodeTime: at) else { return }
        time = min(duration, startedAt + max(0, Double(played.sampleTime) / played.sampleRate))
    }

    private func stopNode() {
        run += 1
        timer?.invalidate()
        timer = nil
        node?.stop()
        engine?.stop()
        node = nil
        engine = nil
        isPlaying = false
    }
}

/// Play, position, and what happens to the audio.
struct AudioBar<Trailing: View>: View {
    @ObservedObject var player: RecordingPlayer
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(spacing: 14) {
            Button { player.toggle() } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 13)).foregroundStyle(.white)
                    .frame(width: 34, height: 34)
                    .background(Circle().fill(Look.ink))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(player.isPlaying ? "Pause" : "Play")
            Text("\(MeetingReader.duration(player.time)) / \(MeetingReader.duration(player.duration))")
                .font(.system(size: 12)).monospacedDigit().foregroundStyle(Look.soft).fixedSize()
            track
            trailing
        }
        .bar()
    }

    private var track: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Look.line)
                Capsule().fill(Look.text)
                    .frame(width: player.duration > 0 ? g.size.width * player.time / player.duration : 0)
            }
            .frame(height: 4)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onEnded {
                player.seek(to: player.duration * $0.location.x / max(1, g.size.width))
            })
        }
        .accessibilityElement()
        .accessibilityLabel("Position")
        .accessibilityValue(MeetingReader.duration(player.time))
        .accessibilityAdjustableAction { player.seek(to: player.time + ($0 == .increment ? 10 : -10)) }
    }
}

extension View {
    func bar() -> some View {
        font(.system(size: 12))
            .padding(.horizontal, 20)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: 64)
            .overlay(alignment: .top) { Rectangle().fill(Look.line).frame(height: 1) }
    }
}
