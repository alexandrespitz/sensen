import Foundation

/// A short piece of one channel of a meeting recording, as a mono WAV in
/// memory: what the "Who is this?" card plays. Nothing is written to disk.
enum MeetingClip {

    static func wav(from audio: URL, channel: Int = 1, start: Double, end: Double) -> Data? {
        guard case .usable(let probe) = WavRecovery.probe(audio, channels: [2]),
              let data = try? Data(contentsOf: audio, options: .mappedIfSafe)
        else { return nil }
        let rate = probe.sampleRate
        let first = max(0, Int(start * Double(rate)))
        let last = min(probe.frames, Int(end * Double(rate)))
        guard last > first else { return nil }
        var samples = Data(capacity: (last - first) * 2)
        data.withUnsafeBytes { raw in
            let pcm = raw.baseAddress!.advanced(by: WavWriter.headerBytes).assumingMemoryBound(to: Int16.self)
            for i in first..<last {
                var s = pcm[2 * i + channel]
                withUnsafeBytes(of: &s) { samples.append(contentsOf: $0) }
            }
        }
        return WavWriter.header(sampleRate: rate, channels: 1, dataBytes: samples.count) + samples
    }
}
