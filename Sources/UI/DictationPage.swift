import AppKit
import SwiftUI

/// One dictation: the text, and the recording while Sensen still has it.
struct DictationPage: View {

    @ObservedObject var coordinator: AppCoordinator
    @State private var confirmingClear = false
    @State private var editing: HistoryEntry?
    @State private var editText = ""
    @State private var copied: UUID?
    @State private var player = RecordingPlayer()

    var body: some View {
        let entry = coordinator.openDictation
        Page {
            if let entry {
                Button(copied == entry.id ? "Copied" : "Copy") {
                    coordinator.copyToClipboard(entry.text)
                    copied = entry.id
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copied = nil }
                }
                .buttonStyle(SoftButton())
                MoreMenu {
                    Button("Edit…") { editText = entry.text; editing = entry }
                    Button("Delete") { coordinator.deleteHistory(id: entry.id) }
                    Divider()
                    Button("Export All Dictation…") { coordinator.exportHistory() }
                    Button("Clear All Dictation…", role: .destructive) { confirmingClear = true }
                }
            }
        } content: {
            VStack(spacing: 0) {
                attentionBanner.padding(.horizontal, 20).padding(.bottom, 16)
                if let entry {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            Text(facts(entry)).font(.system(size: 13)).foregroundStyle(Look.soft)
                            Text(entry.text).font(.system(size: 17)).lineSpacing(7)
                                .foregroundStyle(Look.text).textSelection(.enabled)
                            if entry.recovered {
                                Text("Recovered after an interruption.").font(.system(size: 12)).foregroundStyle(Look.soft)
                            }
                        }
                        .padding(.top, 4)
                        .padding(.bottom, 40)
                        .column()
                    }
                    audio(entry)
                } else {
                    EmptyPage(title: "Nothing dictated yet",
                              detail: "Tap \(coordinator.hotkey.displayName) anywhere and start talking.") {}
                }
            }
        }
        .onAppear { open(entry) }
        .onChange(of: entry?.id) { _, _ in open(coordinator.openDictation) }
        .onChange(of: coordinator.isInMeeting) { _, recording in if recording { player.pause() } }
        .onDisappear { player.close() }
        .confirmationDialog("Delete every saved transcript?", isPresented: $confirmingClear) {
            Button("Delete All", role: .destructive) { coordinator.clearHistory() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                "Deletes every saved transcript, including the copies kept "
                + "with retained recordings. Kept audio, learned vocabulary, "
                + "exported files and the clipboard are not affected. This "
                + "cannot be undone.")
        }
        .sheet(item: $editing) { editSheet($0) }
    }

    private func facts(_ entry: HistoryEntry) -> String {
        [entry.date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day()),
         entry.date.formatted(date: .omitted, time: .shortened),
         MeetingPage.length(entry.duration),
         DictationApps.name(entry)].compactMap { $0 }.joined(separator: " · ")
    }

    private func audioURL(_ entry: HistoryEntry) -> URL? {
        let url = AppPaths.done.appendingPathComponent("\(entry.id.uuidString).wav")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    private func open(_ entry: HistoryEntry?) {
        player.close()
        if let url = entry.flatMap(audioURL) { player.open(url) }
    }

    @ViewBuilder private func audio(_ entry: HistoryEntry) -> some View {
        if audioURL(entry) != nil {
            AudioBar(player: player) {
                if !coordinator.keepDictationAudio {
                    let kept = JobStore.load(AppPaths.done.appendingPathComponent("\(entry.id.uuidString).json"))?.retentionReference
                    Text(AudioRetention.label(MeetingPage.daysLeft(from: kept ?? entry.date, days: AudioRetention.days)))
                        .foregroundStyle(Look.soft).fixedSize()
                }
            }
        }
    }

    // MARK: - Recordings that need a look

    @ViewBuilder
    private var attentionBanner: some View {
        if !coordinator.pending.isEmpty || !coordinator.quarantined.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(coordinator.pending, id: \.id) { job in
                    HStack(spacing: 8) {
                        Image(systemName: "clock.arrow.circlepath").foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(pendingTitle(job))
                                .font(.system(size: 12, weight: .medium))
                            if let error = job.lastError {
                                Text(error).font(.system(size: 10.5)).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        Button("Transcribe") { coordinator.retry(job: job) }
                        Button("Delete") { coordinator.discard(job: job) }
                    }
                }

                ForEach(coordinator.quarantined, id: \.self) { url in
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("A recording could not be read")
                                .font(.system(size: 12, weight: .medium))
                            Text(url.lastPathComponent)
                                .font(.system(size: 10.5)).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Try Anyway") { coordinator.transcribeQuarantined(url) }
                        Button("Play") { NSWorkspace.shared.open(url) }
                        Button("Delete") { coordinator.deleteQuarantined(url) }
                    }
                }
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.orange.opacity(0.1)))
        }
    }

    private func pendingTitle(_ job: RecordingJob) -> String {
        let when = job.startedAt.formatted(date: .abbreviated, time: .shortened)
        if let duration = job.durationSeconds {
            return String(format: "A %.0f second recording from %@ is waiting", duration, when)
        }
        return "A recording from \(when) is waiting"
    }

    /// Editing a transcript is also how Sensen learns: the diff between what
    /// it wrote and what you meant feeds the correction rules.
    private func editSheet(_ entry: HistoryEntry) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Edit transcript")
                .font(.system(size: 14, weight: .semibold))
            Text("Fix the same word in two different transcripts and Sensen starts fixing it for you.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)

            TextEditor(text: $editText)
                .font(.system(size: 13))
                .frame(minHeight: 140)
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color.primary.opacity(0.12), lineWidth: 1))

            if let raw = entry.rawText, raw != entry.text {
                VStack(alignment: .leading, spacing: 3) {
                    Text("The model originally heard:")
                        .font(.system(size: 10.5)).foregroundStyle(.tertiary)
                    Text(raw)
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }

            HStack {
                Spacer()
                Button("Cancel") { editing = nil }
                Button("Save") {
                    coordinator.editHistory(id: entry.id, newText: editText)
                    editing = nil
                }
                .keyboardShortcut(.defaultAction)
                .disabled(editText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 520)
    }
}

/// The name of the app a dictation went into.
@MainActor
enum DictationApps {
    private static var names: [String: String] = [:]
    /// Dictations from before the app was kept with the text: their
    /// recordings still know it.
    private static let older: [UUID: String] = Dictionary(
        JobStore.loadAll(in: AppPaths.done).compactMap { job in
            job.source == .live && job.deliveryMode != "copy" ? job.frontAppBundleID.map { (job.id, $0) } : nil
        }, uniquingKeysWith: { a, _ in a })

    static func name(_ entry: HistoryEntry) -> String? {
        guard let id = entry.appBundleID ?? older[entry.id] else { return nil }
        if let name = names[id] { return name.isEmpty ? nil : name }
        let name = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)
            .map { FileManager.default.displayName(atPath: $0.path).replacingOccurrences(of: ".app", with: "") }
        names[id] = name ?? ""
        return name
    }
}
