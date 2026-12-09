import FluidAudio
import Foundation

/// Who spoke when on the "them" channel, on this Mac: FluidAudio's offline
/// pipeline (pyannote segmentation + WeSpeaker embeddings + VBx clustering).
/// The models are downloaded once from Hugging Face and checked against the
/// hashes in `DiarizerIntegrity` before Core ML is allowed to load them.
final class SpeakerDiarizer: @unchecked Sendable {

    struct Output {
        var turns: [SpeakerTurn]
        /// Cluster id ("S1"…) → its voice embedding (centroid, 256 floats).
        var embeddings: [String: [Float]]
        var seconds: Double
    }

    enum DiarizerError: LocalizedError {
        case untrusted(String)
        var errorDescription: String? {
            switch self {
            case .untrusted(let why): return why
            }
        }
    }

    /// Set only by the CLI while pinning new model hashes.
    nonisolated(unsafe) static var allowUnverified = false

    private var manager: OfflineDiarizerManager?
    private let lock = NSLock()

    static var modelsDirectory: URL { OfflineDiarizerModels.defaultModelsDirectory() }
    static var repoDirectory: URL { modelsDirectory.appendingPathComponent(Repo.diarizer.folderName) }

    /// Downloads (first time), verifies and loads the models.
    func prepare() async throws -> OfflineDiarizerManager {
        if let manager = lock.withLock({ self.manager }) { return manager }
        let directory = Self.modelsDirectory
        if DiarizerIntegrity.verify(repoDirectory: Self.repoDirectory) != .verified {
            Log.info("Downloading the speaker models")
            try await ModelHub.download(.diarizer, to: directory, variant: "offline")
        }
        let verdict = DiarizerIntegrity.verify(repoDirectory: Self.repoDirectory)
        guard verdict == .verified || Prefs.allowUnverifiedModel || Self.allowUnverified else {
            throw DiarizerError.untrusted(
                "The speaker models on disk do not match the ones this build of Sensen was tested with, "
                    + "so Sensen will not load them. Speakers are left unlabeled.")
        }
        let models = try await OfflineDiarizerModels.load(from: directory)
        let manager = OfflineDiarizerManager()
        manager.initialize(models: models)
        lock.withLock { self.manager = manager }
        return manager
    }

    /// Diarizes 16 kHz mono samples.
    func diarize(_ samples: [Float]) async throws -> Output {
        let started = Date()
        let manager = try await prepare()
        let result = try await manager.process(audio: samples)
        var turns = result.segments.map {
            SpeakerTurn(start: Double($0.startTimeSeconds), end: Double($0.endTimeSeconds), cluster: $0.speakerId)
        }
        var embeddings = result.speakerDatabase ?? [:]
        if embeddings.isEmpty {
            // Older builds leave the database empty: average the segments'.
            var sums: [String: ([Float], Float)] = [:]
            for s in result.segments where !s.embedding.isEmpty {
                let w = s.endTimeSeconds - s.startTimeSeconds
                var entry = sums[s.speakerId] ?? ([Float](repeating: 0, count: s.embedding.count), 0)
                for i in entry.0.indices { entry.0[i] += s.embedding[i] * w }
                entry.1 += w
                sums[s.speakerId] = entry
            }
            embeddings = sums.mapValues { sum, w in sum.map { $0 / max(w, 1e-6) } }
        }
        let relabeled = SpeakerClusters.relabel(turns: turns, embeddings: embeddings)
        turns = relabeled.turns
        return Output(turns: turns, embeddings: relabeled.embeddings, seconds: Date().timeIntervalSince(started))
    }
}
