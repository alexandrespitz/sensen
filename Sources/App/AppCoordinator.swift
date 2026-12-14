import AppKit
import Combine
import Foundation
import SwiftUI

/// Wires the pieces together and mirrors their state for the UI.
///
/// Deliberately a *projection*: the keyboard tap, the recorder and the
/// transcription queue all run without it. If the main thread hangs, the UI
/// goes stale — the dictation still lands on disk and still gets transcribed.
@MainActor
final class AppCoordinator: ObservableObject {

    /// One app, one coordinator. The menu bar scene and the hand-managed
    /// dashboard window both need to reach the same instance.
    static let shared: AppCoordinator = {
        // First, so a preview never opens the real history or recordings.
        _ = UIPreview.section
        return AppCoordinator()
    }()

    @Published private(set) var phase: RecordingController.Phase = .idle
    @Published private(set) var modelState: TranscriptionWorker.ModelState = .notReady
    @Published private(set) var permissions: PermissionsService.Snapshot
    @Published private(set) var tapStatus: EventTapService.Status = .stopped
    @Published private(set) var history: [HistoryEntry] = []
    @Published private(set) var pending: [RecordingJob] = []
    @Published private(set) var quarantined: [URL] = []
    @Published private(set) var level: Float = 0
    @Published private(set) var lastRecoveryNote: String?
    @Published private(set) var elapsed: TimeInterval = 0

    /// Meeting capture: set while a meeting is recording.
    @Published var meetingStartedAt: Date?
    @Published var meetingElapsed: TimeInterval = 0
    /// The calendar event being recorded, if it has one.
    @Published var recordingTitle: String?
    /// Meetings being transcribed, by id: how far along, 0 to 1.
    @Published var transcribing: [String: Double] = [:]
    /// True while start/stop is in flight (the first start may sit on a prompt).
    @Published private(set) var meetingBusy = false

    @Published var hotkey: HotkeySpec {
        didSet {
            guard hotkey != oldValue else { return }
            Prefs.hotkey = hotkey
            tap.updateSpec(hotkey)
        }
    }

    @Published var autoPaste: Bool { didSet { Prefs.autoPaste = autoPaste } }

    // Calendar (see AppCoordinator+Calendar.swift)
    @Published var useCalendar: Bool {
        didSet {
            guard useCalendar != oldValue else { return }
            Prefs.useCalendar = useCalendar
            useCalendar ? enableCalendar() : disableCalendar()
        }
    }
    @Published var excludedCalendarIDs: Set<String> {
        didSet {
            Prefs.excludedCalendarIDs = excludedCalendarIDs
            refreshCalendar()
        }
    }
    @Published var offerToRecordCalls: Bool {
        didSet {
            Prefs.offerToRecordCalls = offerToRecordCalls
            updateMicMonitor()
        }
    }
    @Published var calendarAccess: CalendarService.Access = .notDetermined
    @Published var calendars: [CalendarService.CalendarInfo] = []
    /// The event the menu bar offers: current, or starting within the hour.
    @Published var upcomingEvent: CalendarEvent?
    /// On now or starting within 10 minutes: what a recording started now belongs to.
    @Published var attachableEvent: CalendarEvent?
    /// The next few meetings today, for the Meetings page.
    @Published var todayEvents: [CalendarEvent] = []
    /// Every event read from the calendars, for the meeting-start notification.
    var calendarEvents: [CalendarEvent] = []
    /// Meetings already announced as starting (MeetingStartAlert.key).
    var announcedMeetingStarts: Set<String> = []
    let calendarService = CalendarService()
    let notifier = MeetingNotifier()
    var micMonitor: AnyObject?
    var calendarTimer: Timer?
    /// Google Calendar, signed in from Settings (Sources/Calendar).
    let google = UIPreview.section != nil ? GoogleAccounts(secrets: MemorySecretStore()) : GoogleAccounts()
    var googleTimer: Timer?
    var googleEvents: [CalendarEvent] = []
    var loggedEventFields: [String] = []
    /// macOS is set not to show Sensen's notifications, so no record offers.
    @Published var notificationsBlocked = false
    @Published var googleAccounts: [GoogleAccount] = []
    /// Account email → why its events couldn't be read.
    @Published var googleProblems: [String: String] = [:]
    @Published var googleSigningIn = false
    @Published var googleError: String?
    /// Meeting window navigation, so a notification can open a meeting.
    @Published var selectedMeetingID: String?
    @Published var selectedDictationID: UUID?
    @Published var selectedPersonID: UUID?
    @Published var windowSection: WindowSection = .meetings
    /// Bumped whenever a meeting folder changes, so the window reloads.
    @Published var meetingsVersion = 0
    /// Voice memory: the people the user has named.
    @Published var people: [VoicePerson] = []
    @Published var peopleMeetingCounts: [UUID: Int] = [:]
    @Published var peopleError: String?
    @Published var saveHistory: Bool { didSet { Prefs.saveHistory = saveHistory } }
    @Published var showInDock: Bool = Prefs.showInDock {
        didSet {
            Prefs.showInDock = showInDock
            NSApp.setActivationPolicy(showInDock ? .regular : .accessory)
            // Leaving the Dock deactivates the app; keep the window in front.
            if !showInDock { DispatchQueue.main.async { DashboardWindowController.shared.show() } }
        }
    }
    @Published var keepDictationAudio: Bool {
        didSet {
            Prefs.keepDictationAudio = keepDictationAudio
            controller.collectGarbage()
        }
    }
    @Published var launchAtLogin: Bool {
        didSet {
            guard launchAtLogin != LaunchAtLoginService.isEnabled else { return }
            LaunchAtLoginService.set(launchAtLogin)
        }
    }
    @Published var didCompleteOnboarding: Bool {
        didSet {
            Prefs.didCompleteOnboarding = didCompleteOnboarding
            // Skipping setup still consents to the model download — the app
            // is unusable without it and the user chose to proceed.
            if didCompleteOnboarding { beginModelDownload() }
        }
    }

    @Published var copyAfterInsert: Bool { didSet { Prefs.copyAfterInsert = copyAfterInsert } }

    @Published var livePreview: Bool { didSet { Prefs.livePreview = livePreview } }
    @Published var playSounds: Bool { didSet { Prefs.playSounds = playSounds } }
    @Published var tidyEnabled: Bool { didSet { Prefs.tidyEnabled = tidyEnabled } }
    /// Deliberately NOT persisted: Gaze Mode holds the microphone open, and a
    /// setting that silently resumes continuous listening at the next launch
    /// or login is not a setting a privacy-first app should have. Every
    /// session starts with it off; double-tap or the menu turns it on.
    @Published var gazeMode: Bool {
        didSet {
            guard gazeMode != oldValue else { return }
            if gazeMode { startGazeSession() } else { stopGazeSession() }
        }
    }
    /// Whether the continuous gaze session is currently hearing you.
    @Published private(set) var gazeListening = false
    @Published private(set) var gazeTargetName: String?

    /// nil = system default microphone.
    @Published var inputDeviceUID: String? {
        didSet { Prefs.inputDeviceUID = inputDeviceUID }
    }
    @Published private(set) var inputDevices: [AudioInputDevices.Device] = []

    /// nil = automatic language detection.
    @Published var languageHint: String? {
        didSet { Prefs.languageHint = languageHint }
    }

    @Published private(set) var vocabTerms: [VocabTerm] = []
    @Published private(set) var correctionRules: [CorrectionRule] = []
    @Published private(set) var justLearned: String?

    let permissionsService = PermissionsService()
    private let historyStore = HistoryStore()
    private let vocabularyStore = VocabularyStore()
    private let worker = TranscriptionWorker()
    private let tap = EventTapService()
    private let controller: RecordingController
    private let recovery: RecoveryManager
    let hud = HUDPanelController()
    private let preview: PreviewEngine
    private let gazeFollow = GazeFollowService()
    private let highlight = HighlightPanelController()

    private var recordingStartedAt: Date?
    private var elapsedTimer: Timer?
    private var gcTimer: Timer?
    private var hudDelayTask: Task<Void, Never>?
    private let meetingRecorder = MeetingRecorder()
    private lazy var meetingTranscripts = MeetingTranscriptionQueue(worker: worker)
    private var meetingTimer: Timer?

    init() {
        Prefs.registerDefaults()
        AppPaths.ensure()

        hotkey = Prefs.hotkey
        autoPaste = Prefs.autoPaste
        useCalendar = Prefs.useCalendar
        excludedCalendarIDs = Prefs.excludedCalendarIDs
        offerToRecordCalls = Prefs.offerToRecordCalls
        saveHistory = Prefs.saveHistory
        keepDictationAudio = Prefs.keepDictationAudio
        didCompleteOnboarding = Prefs.didCompleteOnboarding
        launchAtLogin = LaunchAtLoginService.isEnabled
        livePreview = Prefs.livePreview
        playSounds = Prefs.playSounds
        tidyEnabled = Prefs.tidyEnabled
        copyAfterInsert = Prefs.copyAfterInsert
        gazeMode = false  // session-only, never resumed from a previous run
        inputDeviceUID = Prefs.inputDeviceUID
        languageHint = Prefs.languageHint
        permissions = permissionsService.snapshot()

        controller = RecordingController(
            worker: worker, history: historyStore, vocabulary: vocabularyStore)
        recovery = RecoveryManager(worker: worker, controller: controller)
        preview = PreviewEngine(worker: worker)

        history = historyStore.all
        vocabTerms = vocabularyStore.terms
        correctionRules = vocabularyStore.rules
        wireCallbacks()
    }

    // MARK: - Startup

    func start() {
        // First: it also runs the one-time retention migration, before any pruning.
        recoverMeetings()
        startCalendarAndMicWatch()
        reloadPeople()
        tap.start(spec: hotkey)
        permissionsService.startPolling()
        controller.collectGarbage()
        refreshPending()

        gcTimer = Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.controller.collectGarbage()
                MeetingStore.pruneAudio()
            }
        }

        // The ~480 MB model download is the app's only network activity, and it
        // does not start until the user has been shown what it is: onboarding
        // triggers it from its download step (or by finishing/skipping setup).
        // Returning users have already consented.
        if didCompleteOnboarding {
            beginModelDownload()
        }

        // One-shot verification hook: `defaults write com.alexspitz.sensen
        // debugGazeProbe -bool true`, relaunch, park the pointer somewhere,
        // and the result of a real gaze acquisition lands in the log. Exists
        // because a terminal-launched process cannot hold the Accessibility
        // grant this app has.
        if UserDefaults.standard.bool(forKey: "debugGazeProbe") {
            UserDefaults.standard.set(false, forKey: "debugGazeProbe")
            Task.detached(priority: .utility) {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                if let target = GazeTargetService.acquireUnderPointer() {
                    let frame = target.inputFrame.map {
                        String(format: "%.0f,%.0f %.0f×%.0f", $0.origin.x, $0.origin.y, $0.width, $0.height)
                    } ?? "none"
                    // Judge the raise from inside: frontmost right after,
                    // before anything else can steal focus back.
                    try? await Task.sleep(nanoseconds: 400_000_000)
                    let front = NSWorkspace.shared.frontmostApplication
                    let raised = front?.processIdentifier == target.pid
                    Log.info(
                        "GazeProbe: app=\(target.appName ?? "?") pid=\(target.pid) "
                            + "input=\(target.foundInput) frame=\(frame) "
                            + "raise=\(raised ? "CONFIRMED" : "failed, front=\(front?.localizedName ?? "?")")")
                } else {
                    Log.info("GazeProbe: nothing acquired under the pointer")
                }
            }
        }
    }

    func shutdown() {
        // Finish the meeting properly; if this is skipped (crash, force-quit)
        // recovery picks it up at the next launch.
        meetingRecorder.stop()
        if gazeMode { stopGazeSession() }
        controller.finalizeForShutdown()
        tap.stop()
        permissionsService.stopPolling()
        elapsedTimer?.invalidate()
        gcTimer?.invalidate()
    }

    private func runRecovery() {
        let report = recovery.scan()
        refreshPending()
        guard !report.isEmpty else { return }

        var parts: [String] = []
        if report.total == 1 {
            parts.append("Recovered a dictation from before the last quit")
        } else if report.total > 1 {
            parts.append("Recovered \(report.total) dictations from before the last quit")
        }
        if !report.quarantined.isEmpty {
            parts.append("\(report.quarantined.count) recording(s) need attention")
        }
        let note = parts.joined(separator: " · ")
        lastRecoveryNote = note
        hud.show(.message(note), autoHideAfter: 6)
    }

    // MARK: - Wiring

    private func wireCallbacks() {
        historyStore.onChange = { [weak self] entries in
            Task { @MainActor in self?.history = entries }
        }

        worker.onStateChange = { [weak self] state in
            Task { @MainActor in
                guard let self else { return }
                self.modelState = state
                // Gaze Mode may have been switched on before the model was
                // ready — bring the session up now.
                if state.isReady && self.gazeMode && !self.controller.gazeListening {
                    self.startGazeSession()
                }
            }
        }

        tap.onStatusChange = { [weak self] status in
            Task { @MainActor in self?.tapStatus = status }
        }

        tap.onCommand = { [weak self] command in
            Task { @MainActor in self?.handle(command) }
        }

        permissionsService.onChange = { [weak self] snapshot in
            Task { @MainActor in
                guard let self else { return }
                let wasBlocked = !self.permissions.accessibility.isGranted
                self.permissions = snapshot
                // The tap could not be created before the grant — try again now.
                if wasBlocked && snapshot.accessibility.isGranted && self.tapStatus != .running {
                    self.tap.start(spec: self.hotkey)
                }
            }
        }

        controller.onPhase = { [weak self] phase in
            Task { @MainActor in self?.apply(phase) }
        }

        controller.onLevel = { [weak self] level in
            Task { @MainActor in self?.level = level }
        }

        controller.onSamples = { [weak self] samples in
            self?.preview.consume(samples)
        }

        preview.onPartial = { [weak self] text in
            guard let self else { return }
            // In Gaze Mode the partial streams into the box itself when the
            // app allows it; the pill only carries it otherwise.
            self.controller.updateGazePartial(text)
            Task { @MainActor in
                if !self.controller.inBoxActive {
                    self.hud.updatePartial(text)
                }
            }
        }

        controller.onPendingChanged = { [weak self] in
            Task { @MainActor in self?.refreshPending() }
        }

        controller.onGazeEvent = { [weak self] event in
            Task { @MainActor in
                guard let self else { return }
                switch event {
                case .listeningStarted:
                    self.gazeListening = true
                case .listeningStopped(let reason):
                    self.gazeListening = false
                    if let reason {
                        self.hud.show(.message(reason), autoHideAfter: 4)
                    }
                case .utteranceBegan:
                    self.playSound(start: true)
                    if self.livePreview { self.preview.start() }
                    self.recordingStartedAt = Date()
                    self.startElapsedTimer()
                    self.hud.show(.recording)
                case .utteranceEnded:
                    self.playSound(start: false)
                    self.preview.stop()
                    self.stopElapsedTimer()
                }
            }
        }

        vocabularyStore.onChange = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.vocabTerms = self.vocabularyStore.terms
                self.correctionRules = self.vocabularyStore.rules
            }
        }
    }

    private func handle(_ command: HotkeyStateMachine.Command) {
        // Double-tap anywhere flips Gaze Mode itself — no mousing to the menu.
        if command == .doubleTap {
            gazeMode.toggle()
            hud.show(
                .message(gazeMode ? "Gaze Mode on — look, talk, done" : "Gaze Mode off"),
                autoHideAfter: 2)
            return
        }

        // In Gaze Mode the key has one job: pause and resume the always-on
        // listening. Utterances are cut by your pauses, not by key presses.
        if gazeMode {
            switch command {
            case .startRecording, .stopAndTranscribe:
                toggleGazeListening()
            default:
                break
            }
            return
        }

        switch command {
        case .startRecording:
            guard modelState.isReady else {
                hud.show(.message(modelStatusMessage), autoHideAfter: 2.5)
                return
            }
            guard permissions.microphone.isGranted else {
                hud.show(.message("Sensen needs microphone access"), autoHideAfter: 3)
                return
            }
            controller.startRecording()
        case .stopAndTranscribe:
            controller.stopRecording()
        case .cancelRecording:
            controller.cancelRecording()
        case .doubleTap, .enteredHoldMode, .enteredToggleMode, .armHoldTimer, .cancelHoldTimer:
            break  // doubleTap is intercepted above; the rest are hints
        }
    }

    private func apply(_ phase: RecordingController.Phase) {
        self.phase = phase
        switch phase {
        case .recording:
            recordingStartedAt = Date()
            startElapsedTimer()
            if livePreview { preview.start() }
            playSound(start: true)
            // Short grace period so a keyboard shortcut that merely brushed the
            // hotkey never flashes UI.
            hudDelayTask?.cancel()
            hudDelayTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 150_000_000)
                guard !Task.isCancelled, let self, self.controller.isRecording else { return }
                self.hud.show(.recording)
            }
        case .transcribing:
            stopElapsedTimer()
            preview.stop()
            playSound(start: false)
            hudDelayTask?.cancel()
            hud.show(.transcribing)
        case .delivered(_, let pasted, let note):
            stopElapsedTimer()
            hudDelayTask?.cancel()
            if let note {
                hud.show(.message(note), autoHideAfter: 3)
            } else {
                hud.show(.done(pasted: pasted), autoHideAfter: 1.2)
            }
        case .discarded(let reason):
            stopElapsedTimer()
            preview.stop()
            hudDelayTask?.cancel()
            if reason == "too short" {
                hud.hide()
            } else {
                hud.show(.message(reason.prefix(1).uppercased() + reason.dropFirst()), autoHideAfter: 2)
            }
        case .failed(let message):
            stopElapsedTimer()
            preview.stop()
            hudDelayTask?.cancel()
            hud.show(.message(message), autoHideAfter: 4)
        case .idle:
            stopElapsedTimer()
            preview.stop()
            hudDelayTask?.cancel()
            hud.hide()
        }
    }

    /// Two quiet clicks so you know the mic state without looking. Subtle on
    /// purpose — this fires dozens of times a day.
    private func playSound(start: Bool) {
        guard playSounds else { return }
        let sound = NSSound(named: start ? "Pop" : "Bottle")
        sound?.volume = 0.28
        sound?.play()
    }

    // MARK: - Gaze Mode session

    /// Look around → focus follows → talk → text lands where you were looking.
    /// The follow service watches the pointer (your eye tracker's output), the
    /// controller listens continuously and cuts utterances at your pauses.
    private func startGazeSession() {
        guard modelState.isReady, permissions.microphone.isGranted,
              permissions.accessibility.isGranted
        else {
            // Not ready yet — start() retries when the model comes up.
            return
        }

        controller.gazeDeliveryProvider = { [weak self] in
            self?.gazeFollow.currentTarget
        }
        gazeFollow.onTarget = { [weak self] target in
            Task { @MainActor in
                guard let self else { return }
                self.gazeTargetName = target.appName
                let anchor = target.inputFrame
                self.hud.setAnchor(anchor, inside: true)
                if let anchor {
                    self.highlight.show(around: anchor)
                } else {
                    self.highlight.hide()
                }
            }
        }
        gazeFollow.start()

        do {
            try controller.startGazeListening()
        } catch {
            hud.show(.message("Gaze Mode: \(error.localizedDescription)"), autoHideAfter: 4)
            gazeFollow.stop()
        }
    }

    private func stopGazeSession() {
        gazeFollow.stop()
        controller.stopGazeListening()
        highlight.hide()
        hud.setAnchor(nil, inside: false)
        gazeTargetName = nil
    }

    private func toggleGazeListening() {
        if controller.gazeListening {
            controller.stopGazeListening()
            hud.show(.message("Gaze Mode paused"), autoHideAfter: 1.5)
        } else {
            do {
                try controller.startGazeListening()
                hud.show(.message("Gaze Mode listening"), autoHideAfter: 1.5)
            } catch {
                hud.show(.message(error.localizedDescription), autoHideAfter: 3)
            }
        }
    }

    private func startElapsedTimer() {
        elapsedTimer?.invalidate()
        elapsed = 0
        elapsedTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let started = self.recordingStartedAt else { return }
                self.elapsed = Date().timeIntervalSince(started)
                self.hud.update(elapsed: self.elapsed, level: self.level)
            }
        }
    }

    private func stopElapsedTimer() {
        elapsedTimer?.invalidate()
        elapsedTimer = nil
        recordingStartedAt = nil
        level = 0
    }

    // MARK: - Actions from the UI

    func toggleDictation() {
        if gazeMode {
            toggleGazeListening()
            return
        }
        if controller.isRecording {
            controller.stopRecording()
        } else if modelState.isReady {
            controller.startRecording()
        }
    }

    private var modelDownloadStarted = false

    /// Starts the one-time model download (and recovery once the model is
    /// up). Idempotent; called from onboarding's download step, from setup
    /// completion, and at launch for users who already onboarded.
    func beginModelDownload() {
        guard !modelDownloadStarted else { return }
        modelDownloadStarted = true
        Task { [weak self] in
            guard let self else { return }
            await self.worker.prepare()
            await MainActor.run { self.runRecovery() }
        }
    }

    func retryModel() {
        Task { [weak self] in
            guard let self else { return }
            await self.worker.prepare()
            await MainActor.run { self.runRecovery() }
        }
    }

    func retry(job: RecordingJob) {
        controller.retry(jobID: job.id)
        refreshPending()
    }

    func discard(job: RecordingJob) {
        // Through the controller, so an in-flight transcription of this job
        // is tombstoned — deleted must stay deleted even if a result lands
        // seconds later.
        controller.deleteJob(id: job.id, in: AppPaths.inflight)
        refreshPending()
    }

    func transcribeQuarantined(_ url: URL) {
        WavRecovery.repair(url)
        let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent) ?? UUID()
        controller.enqueueTranscription(id: id, url: url, source: .recovered)
    }

    func deleteQuarantined(_ url: URL) {
        let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent)
        if let id {
            controller.deleteJob(id: id, in: url.deletingLastPathComponent())
        } else {
            try? FileManager.default.removeItem(at: url)
            let manifest = url.deletingPathExtension().appendingPathExtension("json")
            try? FileManager.default.removeItem(at: manifest)
        }
        refreshPending()
    }

    func copyToClipboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func deleteHistory(id: UUID) { historyStore.delete(id: id) }
    /// Clear History means clear: the visible list AND the transcript
    /// copies kept inside committed recording manifests. The audio itself and
    /// the learning data stay (they have their own controls); exported files
    /// and the clipboard are outside anyone's reach.
    func clearHistory() {
        historyStore.clear()
        controller.redactCommittedManifests()
    }

    /// Factory reset: history, learned vocabulary, recordings, quarantine,
    /// log and settings. The downloaded speech model is left in place (it
    /// contains nothing of yours); the dialog tells the user how to remove it.
    func deleteAllData() {
        gazeMode = false
        controller.finalizeForShutdown()
        historyStore.clear()
        vocabularyStore.clearAll()
        try? FileManager.default.removeItem(at: AppPaths.root)
        AppPaths.ensure()
        if let bundleID = Bundle.main.bundleIdentifier {
            UserDefaults.standard.removePersistentDomain(forName: bundleID)
        }
        Prefs.registerDefaults()
        hotkey = Prefs.hotkey
        autoPaste = Prefs.autoPaste
        saveHistory = Prefs.saveHistory
        keepDictationAudio = Prefs.keepDictationAudio
        livePreview = Prefs.livePreview
        playSounds = Prefs.playSounds
        tidyEnabled = Prefs.tidyEnabled
        copyAfterInsert = Prefs.copyAfterInsert
        inputDeviceUID = nil
        languageHint = nil
        didCompleteOnboarding = false
        refreshPending()
    }
    func revealDataFolder() { AppPaths.revealInFinder() }

    /// A hand edit in the History tab — the learning loop's food. The stored
    /// entry is updated, and the diff feeds the vocabulary store; the same fix
    /// made twice becomes a rule.
    func editHistory(id: UUID, newText: String) {
        guard let entry = history.first(where: { $0.id == id }) else { return }
        let trimmed = newText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != entry.text else { return }

        var updated = entry
        updated.rawText = updated.rawText ?? entry.text
        updated.text = trimmed
        historyStore.upsert(updated)

        let promoted = vocabularyStore.learn(from: entry.text, to: trimmed)
        if !promoted.isEmpty {
            let described = promoted
                .map { "“\($0.heard)” → “\($0.replacement)”" }
                .joined(separator: ", ")
            justLearned = "Learned \(described) — future dictations get this automatically."
        }
    }

    func dismissJustLearned() { justLearned = nil }

    func addVocabTerm(_ text: String) { vocabularyStore.addTerm(text) }
    func removeVocabTerm(id: UUID) { vocabularyStore.removeTerm(id: id) }
    func addRule(heard: String, replacement: String) {
        vocabularyStore.addRule(heard: heard, replacement: replacement, source: .manual)
    }
    func setRule(id: UUID, enabled: Bool) { vocabularyStore.setRule(id: id, enabled: enabled) }
    func removeRule(id: UUID) { vocabularyStore.removeRule(id: id) }

    func refreshInputDevices() {
        inputDevices = AudioInputDevices.all()
    }

    var languageOptions: [(code: String, name: String)] {
        TranscriptionWorker.supportedLanguages
    }

    var tidyAvailable: Bool { TidyService.isAvailable }
    var tidyUnavailableReason: String? { TidyService.unavailableReason }

    /// Writes the whole history to a Markdown file of the user's choosing.
    func exportHistory() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "sensen-dictation.md"
        panel.title = "Export Transcripts"
        guard panel.runModal() == .OK, let url = panel.url else { return }

        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short

        var lines = ["# Sensen transcripts", ""]
        for entry in history.sorted(by: { $0.date < $1.date }) {
            lines.append("## \(formatter.string(from: entry.date))")
            if entry.recovered { lines.append("*(recovered after a crash)*") }
            lines.append("")
            lines.append(entry.text)
            lines.append("")
        }
        do {
            try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
            // Owner-only, matching the rest of the app's files. Deliberately
            // NOT excluded from backups: an export the user chose to make is
            // the user's file, not ours to hide from their Time Machine.
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            Log.error("Export failed: \(error.localizedDescription)")
        }
    }

    func requestMicrophone() {
        permissionsService.requestMicrophone { [weak self] _ in
            Task { @MainActor in self?.permissions = self?.permissionsService.snapshot() ?? .init(
                microphone: .denied, accessibility: .denied, inputMonitoring: .denied) }
        }
    }

    func requestAccessibility() { permissionsService.requestAccessibility() }
    func openSettings(_ pane: PermissionsService.Pane) { permissionsService.openSettings(pane) }

    func refreshPending() {
        pending = recovery.pendingJobs()
        quarantined = recovery.quarantinedFiles()
    }

    func dismissRecoveryNote() { lastRecoveryNote = nil }

    // MARK: - Updates

    @Published private(set) var checkingForUpdates = false

    /// Manual only: runs when the user picks "Check for Updates…". One GET to
    /// GitHub, then an alert. Never downloads or installs anything.
    func checkForUpdates() {
        guard !checkingForUpdates else { return }
        checkingForUpdates = true
        let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        Task { @MainActor in
            let outcome = await UpdateChecker.check(currentVersion: current)
            checkingForUpdates = false
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            switch outcome {
            case .upToDate(let version):
                alert.messageText = "Sensen is up to date"
                alert.informativeText = "You have version \(version), the newest release."
            case .available(let version, let page):
                alert.messageText = "Sensen \(version) is available"
                alert.informativeText = "You have version \(current). Sensen doesn't download updates itself: "
                    + "the release page has the new DMG and its SHA-256."
                alert.addButton(withTitle: "Open Release Page")
                alert.addButton(withTitle: "Later")
                if alert.runModal() == .alertFirstButtonReturn { NSWorkspace.shared.open(page) }
                return
            case .noReleases:
                alert.messageText = "No releases found"
                alert.informativeText = "There are no published Sensen releases on GitHub yet. "
                    + "You have version \(current)."
            case .failed(let why):
                alert.alertStyle = .warning
                alert.messageText = "Couldn't check for updates"
                alert.informativeText = why
            }
            alert.runModal()
        }
    }

    // MARK: - Meetings

    var isInMeeting: Bool { meetingStartedAt != nil }
    var meetingsSupported: Bool { MeetingRecorder.isSupported }

    var canToggleMeeting: Bool {
        meetingsSupported && !meetingBusy && (isInMeeting || permissions.microphone.isGranted || UIPreview.section != nil)
    }

    func toggleMeeting() {
        guard !meetingBusy else { return }
        // No microphone yet: Settings is where it's allowed.
        guard canToggleMeeting else { return showSettings() }
        isInMeeting ? stopMeeting() : startMeeting(event: attachableEvent?.meetingEvent)
    }

    func startMeeting(event: MeetingEvent?) {
        guard !isInMeeting, !meetingBusy else { return }
        if !Prefs.meetingConsentShown {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "Record this meeting?"
            alert.informativeText = "Let people know you're recording; some places require everyone's consent."
            alert.addButton(withTitle: "Start Recording")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            Prefs.meetingConsentShown = true
        }

        meetingBusy = true
        recordingTitle = event?.title
        let recorder = meetingRecorder
        recorder.onSilentSystemAudio = { [weak self] in
            Task { @MainActor in
                self?.hud.show(
                    .message("No sound from other apps yet. If that's wrong, allow Sensen in System Settings › "
                        + "Privacy & Security › Screen & System Audio Recording."),
                    autoHideAfter: 10)
            }
        }
        recorder.onFailure = { [weak self] message in
            Task { @MainActor in
                self?.hud.show(.message("Meeting recording stopped: \(message)"), autoHideAfter: 6)
                self?.stopMeeting()
            }
        }
        // Off the main thread: the first start waits on the system-audio prompt.
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try recorder.start(event: event) }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.meetingBusy = false
                switch result {
                case .success(let session):
                    self.notifier.withdrawRecordOffer()
                    self.notifier.withdrawMeetingStart()
                    self.meetingStartedAt = session.start
                    self.meetingElapsed = 0
                    self.meetingTimer?.invalidate()
                    self.meetingTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                        Task { @MainActor in
                            guard let self, let started = self.meetingStartedAt else { return }
                            self.meetingElapsed = Date().timeIntervalSince(started)
                        }
                    }
                case .failure(let error):
                    Log.error("Meeting did not start: \(error.localizedDescription)")
                    self.hud.show(.message(error.localizedDescription), autoHideAfter: 6)
                }
            }
        }
    }

    private func stopMeeting() {
        guard isInMeeting else { return }
        meetingBusy = true
        meetingTimer?.invalidate()
        meetingTimer = nil
        let recorder = meetingRecorder
        DispatchQueue.global(qos: .userInitiated).async {
            let finished = recorder.stop()
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.meetingBusy = false
                self.meetingStartedAt = nil
                self.meetingElapsed = 0
                self.meetingsVersion += 1
                if let finished {
                    self.meetingTranscripts.enqueue(finished.folder)
                    self.selectedMeetingID = finished.folder.lastPathComponent
                    let minutes = Int(finished.durationSeconds / 60)
                    let seconds = Int(finished.durationSeconds) % 60
                    self.hud.show(.message(String(format: "Meeting saved — %d:%02d", minutes, seconds)),
                                  autoHideAfter: 4)
                }
            }
        }
    }

    func setKeepAudio(_ keep: Bool, meetingID: String) {
        MeetingStore.setKeepAudio(keep, in: AppPaths.meetings.appendingPathComponent(meetingID, isDirectory: true))
        meetingsVersion += 1
    }

    func renameMeeting(_ id: String, to title: String) {
        if !MeetingStore.setTitle(title, in: meetingFolder(id)) {
            hud.show(.message("Couldn't save the new title"), autoHideAfter: 6)
        }
        meetingsVersion += 1
    }

    /// To the Trash, so it can be put back.
    func deleteMeeting(_ id: String) {
        do {
            try FileManager.default.trashItem(at: meetingFolder(id), resultingItemURL: nil)
            if selectedMeetingID == id { selectedMeetingID = nil }
        } catch {
            hud.show(.message("Couldn't delete the meeting: \(error.localizedDescription)"), autoHideAfter: 6)
        }
        meetingsVersion += 1
        reloadPeople()
    }

    func transcribeAgain(_ id: String) {
        meetingTranscripts.enqueue(meetingFolder(id))
        meetingsVersion += 1
    }

    func exportMeeting(_ meeting: MeetingReader.Meeting) {
        guard let text = try? MeetingReader(root: AppPaths.root).markdown(id: meeting.id) else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = MeetingPage.fileName(meeting)
        panel.title = "Export Transcript"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try Data(text.utf8).write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            hud.show(.message("Couldn't export: \(error.localizedDescription)"), autoHideAfter: 6)
        }
    }

    private func meetingTranscribed(_ outcome: MeetingTranscriptionQueue.Outcome) {
        transcribing[outcome.folder.lastPathComponent] = nil
        meetingsVersion += 1
        // Deleted while it was waiting or being transcribed.
        guard FileManager.default.fileExists(atPath: outcome.folder.path) else { return }
        if let error = outcome.error {
            hud.show(.message("Meeting transcript failed: \(error)"), autoHideAfter: 6)
        } else {
            hud.show(.message("Meeting transcript ready"), autoHideAfter: 4)
            if outcome.unknownSpeakers > 0 {
                notifier.askWhoIsThis(
                    meetingID: outcome.folder.lastPathComponent,
                    meetingTitle: MeetingStore.title(for: outcome.folder),
                    unknownCount: outcome.unknownSpeakers)
            }
        }
        reloadPeople()
    }

    func revealMeetings() {
        AppPaths.ensure()
        NSWorkspaceReveal.reveal(AppPaths.meetings)
    }

    /// Meetings a crash or force-quit left in inflight/: repaired and kept.
    /// Then everything without a finished transcript is queued (it waits for
    /// the model), and old audio is pruned per the retention setting.
    private func recoverMeetings() {
        let recovered = MeetingStore.recoverAbandoned()
        meetingTranscripts.onFinished = { [weak self] outcome in
            Task { @MainActor in self?.meetingTranscribed(outcome) }
        }
        meetingTranscripts.onProgress = { [weak self] id, done in
            Task { @MainActor in self?.transcribing[id] = done }
        }
        for folder in MeetingStore.awaitingTranscription() {
            meetingTranscripts.enqueue(folder)
        }
        let pinned = Prefs.migrateRetention(pin: MeetingStore.pinAllAudio)
        if pinned > 0 { Log.info("Retention: pinned the audio of \(pinned) meeting(s) recorded under 'Keep meeting audio'") }
        MeetingStore.pruneAudio()
        guard !recovered.isEmpty else { return }
        let note = recovered.count == 1
            ? "Recovered a meeting from before the last quit"
            : "Recovered \(recovered.count) meetings from before the last quit"
        lastRecoveryNote = note
        hud.show(.message(note), autoHideAfter: 6)
    }

    nonisolated static func clock(_ interval: TimeInterval) -> String {
        let total = Int(interval)
        return total >= 3600
            ? String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
            : String(format: "%d:%02d", total / 60, total % 60)
    }

    // MARK: - Derived UI state

    var isRecording: Bool {
        if case .recording = phase { return true }
        return false
    }

    var isTranscribing: Bool { phase == .transcribing }

    var menuBarSymbol: String {
        if isRecording { return "mic.fill" }
        if isTranscribing { return "waveform" }
        if gazeMode && modelState.isReady {
            return gazeListening ? "eye" : "eye.slash"
        }
        switch modelState {
        case .downloading, .verifying, .loading: return "arrow.down.circle"
        case .failed: return "exclamationmark.triangle"
        case .notReady: return "mic.slash"
        case .ready: return permissions.readyToDictate ? "mic" : "mic.slash"
        }
    }

    var statusLine: String {
        if isInMeeting { return "Recording meeting — \(Self.clock(meetingElapsed))" }
        if isRecording { return "Recording…" }
        if isTranscribing { return "Transcribing…" }
        if !permissions.microphone.isGranted { return "Needs microphone access" }
        if !permissions.accessibility.isGranted { return "Needs Accessibility access" }
        return modelStatusMessage
    }

    var modelStatusMessage: String {
        switch modelState {
        case .notReady: return "Starting up…"
        case .downloading(let fraction, let detail):
            return "Downloading model — \(Int(fraction * 100))% (\(detail))"
        case .verifying: return "Checking the model…"
        case .loading: return "Loading model…"
        case .ready: return "Ready — tap \(hotkey.displayName) to dictate"
        case .failed(let why): return "Model problem: \(why)"
        }
    }

    var lastRealtimeFactor: Double { worker.lastRealtimeFactor }
}
