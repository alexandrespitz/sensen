import AppKit
import SwiftUI

struct GeneralTab: View {

    @ObservedObject var coordinator: AppCoordinator

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Settings").font(.system(size: 28, weight: .bold)).foregroundStyle(Look.text).padding(.bottom, 4)
                statusCard
                permissionsCard
                hotkeyCard
                microphoneCard
                learningCard
                settingsCard
                if coordinator.meetingsSupported {
                    calendarCard
                    aiToolsCard
                }
                aboutCard
            }
            .padding(.top, 48)
            .padding(.bottom, 40)
            .column()
        }
        .onAppear { coordinator.refreshInputDevices() }
    }

    // MARK: - Microphone & language

    private var microphoneCard: some View {
        SectionCard(
            title: "Microphone & language",
            subtitle: "Which mic Sensen listens to, and whether to pin one language."
        ) {
            Picker("Microphone", selection: $coordinator.inputDeviceUID) {
                Text("System default").tag(String?.none)
                ForEach(coordinator.inputDevices) { device in
                    Text(device.name).tag(String?.some(device.uid))
                }
            }
            .pickerStyle(.menu)
            .frame(maxWidth: 380)

            Picker("Language", selection: $coordinator.languageHint) {
                Text("Detect automatically").tag(String?.none)
                ForEach(coordinator.languageOptions, id: \.code) { option in
                    Text(option.name).tag(String?.some(option.code))
                }
            }
            .pickerStyle(.menu)
            .frame(maxWidth: 380)

            Text(
                "Auto-detect is right for normal use — you can switch languages "
                + "mid-sentence. Pin a language only if very short dictations "
                + "keep coming out in the wrong one."
            )
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Learning

    @State private var newTerm = ""
    @State private var newRuleHeard = ""
    @State private var newRuleReplacement = ""

    private var learningCard: some View {
        SectionCard(
            title: "Learning",
            subtitle: "Sensen gets better the more you fix it — all of it on this Mac, none of it uploaded."
        ) {
            if let learned = coordinator.justLearned {
                HStack(spacing: 8) {
                    Image(systemName: "graduationcap.fill").foregroundStyle(.blue)
                    Text(learned).font(.system(size: 12))
                    Spacer()
                    Button("OK") { coordinator.dismissJustLearned() }
                        .buttonStyle(.borderless)
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 7).fill(Color.blue.opacity(0.09)))
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Words and names it should know")
                    .font(.system(size: 12, weight: .medium))
                Text(
                    "Anything the model keeps mishearing — product names, people, jargon. "
                    + "Close-sounding words in a dictation get corrected to these."
                )
                .font(.system(size: 11))
                .foregroundStyle(.secondary)

                HStack {
                    TextField("Add a word — e.g. Kubernetes", text: $newTerm)
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 280)
                        .onSubmit { submitTerm() }
                    Button("Add") { submitTerm() }
                        .disabled(newTerm.trimmingCharacters(in: .whitespaces).isEmpty)
                }

                if !coordinator.vocabTerms.isEmpty {
                    FlowChips(items: coordinator.vocabTerms.map { ($0.id, $0.text) }) { id in
                        coordinator.removeVocabTerm(id: id)
                    }
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Text("Corrections")
                    .font(.system(size: 12, weight: .medium))
                Text(
                    "Exact replacements. Add your own, or let Sensen learn them: fix the "
                    + "same word twice while editing a transcript in History and the rule "
                    + "appears here."
                )
                .font(.system(size: 11))
                .foregroundStyle(.secondary)

                HStack {
                    TextField("When it writes…", text: $newRuleHeard)
                        .textFieldStyle(.roundedBorder)
                    Image(systemName: "arrow.right").font(.system(size: 10))
                        .foregroundStyle(.secondary)
                    TextField("…it should be", text: $newRuleReplacement)
                        .textFieldStyle(.roundedBorder)
                    Button("Add") {
                        coordinator.addRule(heard: newRuleHeard, replacement: newRuleReplacement)
                        newRuleHeard = ""
                        newRuleReplacement = ""
                    }
                    .disabled(
                        newRuleHeard.trimmingCharacters(in: .whitespaces).isEmpty
                            || newRuleReplacement.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                .frame(maxWidth: 480)

                ForEach(coordinator.correctionRules) { rule in
                    HStack(spacing: 8) {
                        Toggle("", isOn: Binding(
                            get: { rule.enabled },
                            set: { coordinator.setRule(id: rule.id, enabled: $0) }))
                        .labelsHidden()
                        .toggleStyle(.checkbox)

                        Text("“\(rule.heard)”").font(.system(size: 12))
                        Image(systemName: "arrow.right").font(.system(size: 9))
                            .foregroundStyle(.secondary)
                        Text("“\(rule.replacement)”").font(.system(size: 12, weight: .medium))

                        if rule.source == .learned {
                            Text("learned")
                                .font(.system(size: 9.5))
                                .padding(.horizontal, 5).padding(.vertical, 1)
                                .background(Capsule().fill(Color.blue.opacity(0.15)))
                                .foregroundStyle(.blue)
                        }
                        if rule.hits > 0 {
                            Text("used \(rule.hits)×")
                                .font(.system(size: 10))
                                .foregroundStyle(.tertiary)
                        }
                        Spacer()
                        Button {
                            coordinator.removeRule(id: rule.id)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                    }
                }
            }
        }
    }

    private func submitTerm() {
        coordinator.addVocabTerm(newTerm)
        newTerm = ""
    }

    // MARK: - Status

    private var statusCard: some View {
        SectionCard(title: "Status") {
            HStack(spacing: 10) {
                Image(systemName: coordinator.menuBarSymbol)
                    .font(.system(size: 15))
                    .foregroundStyle(coordinator.isRecording ? Color.red : Color.accentColor)
                    .frame(width: 20)

                VStack(alignment: .leading, spacing: 3) {
                    Text(coordinator.statusLine)
                        .font(.system(size: 13, weight: .medium))

                    if case .downloading(let fraction, _) = coordinator.modelState {
                        ProgressView(value: fraction)
                            .frame(maxWidth: 320)
                    } else if coordinator.lastRealtimeFactor > 0 {
                        Text(String(
                            format: "Last dictation transcribed %.0f× faster than real time.",
                            coordinator.lastRealtimeFactor))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()

                if case .failed = coordinator.modelState {
                    Button("Retry") { coordinator.retryModel() }
                }
            }

            if let note = coordinator.lastRecoveryNote {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.uturn.backward.circle.fill")
                        .foregroundStyle(.blue)
                    Text(note)
                        .font(.system(size: 12))
                    Spacer()
                    Button("Dismiss") { coordinator.dismissRecoveryNote() }
                        .buttonStyle(.borderless)
                }
                .padding(10)
                .background(
                    RoundedRectangle(cornerRadius: 7).fill(Color.blue.opacity(0.09)))
            }
        }
    }

    // MARK: - Permissions

    private var permissionsCard: some View {
        SectionCard(
            title: "Permissions",
            subtitle: "Sensen needs both to work. Grants take effect immediately — no restart."
        ) {
            permissionRow(
                name: "Microphone",
                detail: "To hear what you dictate.",
                access: coordinator.permissions.microphone,
                grant: { coordinator.requestMicrophone() },
                pane: .microphone)

            Divider()

            permissionRow(
                name: "Accessibility",
                detail: "To notice your dictation key and to paste for you.",
                access: coordinator.permissions.accessibility,
                grant: { coordinator.requestAccessibility() },
                pane: .accessibility)

            if coordinator.tapStatus == .notPermitted
                && coordinator.permissions.accessibility.isGranted
            {
                Divider()
                permissionRow(
                    name: "Input Monitoring",
                    detail: "This Mac also wants this one before it will let Sensen watch for the key.",
                    access: coordinator.permissions.inputMonitoring,
                    grant: { coordinator.permissionsService.requestInputMonitoring() },
                    pane: .inputMonitoring)
            }
        }
    }

    private func permissionRow(
        name: String,
        detail: String,
        access: PermissionsService.Access,
        grant: @escaping () -> Void,
        pane: PermissionsService.Pane
    ) -> some View {
        HStack(spacing: 10) {
            StatusDot(ok: access.isGranted)
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.system(size: 12, weight: .medium))
                Text(detail).font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Spacer()
            if access.isGranted {
                Text("Granted").font(.system(size: 11)).foregroundStyle(.secondary)
            } else if access == .notDetermined {
                Button("Grant", action: grant)
            } else {
                Button("Open Settings") { coordinator.openSettings(pane) }
            }
        }
    }

    // MARK: - Hotkey

    private var hotkeyCard: some View {
        SectionCard(
            title: "Dictation key",
            subtitle: "Tap it to start, tap again to stop. Hold it to dictate only while held."
        ) {
            Picker("Key", selection: $coordinator.hotkey) {
                ForEach(HotkeySpec.all, id: \.id) { spec in
                    Text("\(spec.symbol)  \(spec.displayName)").tag(spec)
                }
            }
            .pickerStyle(.menu)
            .frame(maxWidth: 320)

            if let note = coordinator.hotkey.note {
                HStack(alignment: .top, spacing: 7) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .font(.system(size: 11))
                    Text(note)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if coordinator.tapStatus != .running {
                Text(
                    coordinator.tapStatus == .notPermitted
                        ? "Sensen cannot watch the keyboard yet — grant Accessibility above."
                        : "Keyboard watching is starting up…"
                )
                .font(.system(size: 11))
                .foregroundStyle(.orange)
            }
        }
    }

    // MARK: - Settings

    @State private var confirmingDeleteAll = false

    private var settingsCard: some View {
        SectionCard(title: "Behaviour") {
            Toggle(isOn: $coordinator.showInDock) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Show in Dock")
                    Text("Sensen appears in the Dock and ⌘-Tab, and its window is always one click away. "
                        + "Off: menu bar only (a full menu bar can hide it; open Sensen from Spotlight to get the window).")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Toggle(isOn: $coordinator.autoPaste) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Paste automatically after dictating")
                    Text("The text is always copied. With this on, Sensen also types ⌘V for you.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }

            Toggle(isOn: $coordinator.livePreview) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Show live text while recording")
                    Text("The floating pill shows what the model is hearing, as you speak.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }

            Toggle(isOn: $coordinator.gazeMode) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Gaze Mode — look, talk, done")
                    Text(
                        "Hands-free: Sensen listens continuously and your pauses cut the "
                        + "sentences. Look at a text box — even a specific one, like a search "
                        + "bar versus a message bar — and it becomes the outlined target. "
                        + "Nothing is clicked and no windows move; what you say simply lands "
                        + "in the outlined box, even if you are already looking at the next "
                        + "one. The live text appears inside the box when the app allows it, "
                        + "otherwise on a small overlay docked to it. Double-tap your "
                        + "dictation key to turn this mode on or off anywhere; a single tap "
                        + "pauses listening. Works with any eye tracker that moves the "
                        + "pointer where you look; without one it follows the pointer. The "
                        + "microphone stays open while this is on.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Toggle(isOn: $coordinator.playSounds) {
                Text("Play a quiet sound when recording starts and stops")
            }

            Toggle(isOn: $coordinator.copyAfterInsert) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Also copy Gaze Mode insertions to the clipboard")
                    Text(
                        "Off by default: text inserted straight into the box "
                        + "you looked at skips the clipboard entirely — "
                        + "nothing for Universal Clipboard or clipboard "
                        + "managers to see.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }

            if coordinator.tidyAvailable {
                Toggle(isOn: $coordinator.tidyEnabled) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Tidy up dictations with Apple Intelligence")
                        Text(
                            "Removes “um”s and false starts, fixes punctuation — using the "
                            + "on-device model, so it still never leaves this Mac. Adds a few "
                            + "seconds per dictation (the first one after launch is slowest).")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }
            } else if let reason = coordinator.tidyUnavailableReason {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "sparkles").font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                    Text("Tidy-up with Apple Intelligence is off: \(reason)")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                }
            }

            Toggle(isOn: $coordinator.saveHistory) {
                Text("Keep a history of transcripts")
            }

            Toggle(isOn: $coordinator.launchAtLogin) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Start Sensen when I log in")
                    Text("Works best once Sensen lives in your Applications folder.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 4) {
                Text("Audio is deleted after \(AudioRetention.days) days")
                Text("Transcripts are always kept, and audio is never deleted before its transcript exists. "
                    + "To keep a meeting's audio, tick \u{201C}Keep audio\u{201D} in that meeting. Nothing is ever uploaded.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Toggle(isOn: $coordinator.keepDictationAudio) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Keep my dictation audio")
                    Text("Off: dictation recordings follow the \(AudioRetention.days)-day rule.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }

            HStack {
                Button("Show Data Folder") { coordinator.revealDataFolder() }
                Spacer()
                Button("Delete All Sensen Data…", role: .destructive) {
                    confirmingDeleteAll = true
                }
            }
            .confirmationDialog(
                "Delete everything Sensen has stored?",
                isPresented: $confirmingDeleteAll
            ) {
                Button("Delete All Data", role: .destructive) {
                    coordinator.deleteAllData()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(
                    "Removes all transcripts, learned vocabulary, kept "
                    + "recordings and settings, and restarts setup. Files you "
                    + "exported and anything already on the clipboard are not "
                    + "affected. The downloaded speech model stays (it "
                    + "contains nothing of yours) — remove it by deleting "
                    + "~/Library/Application Support/FluidAudio.")
            }
        }
    }

    // MARK: - Calendar

    private var calendarCard: some View {
        SectionCard(
            title: "Calendar & calls",
            subtitle: "Name recordings after your calendar events and offer Join & Record for the next one."
        ) {
            googleSection

            Divider()

            Toggle(isOn: Binding(
                get: { coordinator.useCalendar },
                set: { on in on ? coordinator.enableCalendar() : (coordinator.useCalendar = false) })
            ) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Also use calendars on this Mac")
                    Text("The accounts in System Settings → Internet Accounts, read through macOS. "
                         + "Events in both places are shown once.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if coordinator.useCalendar {
                switch coordinator.calendarAccess {
                case .denied:
                    HStack {
                        Text("Sensen isn't allowed to read your calendars.")
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                        Button("Open Privacy Settings") { coordinator.openCalendarPrivacySettings() }
                            .controlSize(.small)
                    }
                case .notDetermined:
                    Text("Waiting for permission…").font(.system(size: 11)).foregroundStyle(.secondary)
                case .granted:
                    if coordinator.calendars.isEmpty {
                        HStack {
                            Text("No calendars on this Mac. Add your Google or other accounts in Internet Accounts.")
                                .font(.system(size: 11)).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            Button("Open Internet Accounts") { coordinator.openInternetAccounts() }
                                .controlSize(.small)
                        }
                    } else {
                        calendarList
                    }
                }
            }

            Divider()

            Toggle(isOn: $coordinator.offerToRecordCalls) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Offer to record when a call starts")
                    Text("When a calendar meeting with a call link is starting, or another app starts using "
                         + "the microphone, Sensen shows a notification with a Join & Record or Record button. "
                         + "It never starts recording on its own.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    @ViewBuilder private var googleSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Google Calendar").font(.system(size: 12, weight: .medium))
            if !coordinator.googleConfigured {
                Text("Google sign-in isn't configured in this build.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            } else {
                Text("Read-only. Sensen signs in from this Mac straight to Google, with no Sensen server in "
                     + "between, and only reads your calendar list and events. Audio, transcripts and voices "
                     + "never go to Google.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                ForEach(coordinator.googleAccounts) { account in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Image(systemName: "person.crop.circle").foregroundStyle(.secondary)
                            Text(account.email).font(.system(size: 12, weight: .medium))
                            Spacer()
                            Button("Remove") { coordinator.removeGoogleAccount(account.subject) }
                                .controlSize(.small)
                                .help("Signs out: revokes Sensen's access at Google and deletes the sign-in from the Keychain.")
                        }
                        if let problem = coordinator.googleProblems[account.email] {
                            Text(problem).font(.system(size: 11)).foregroundStyle(.orange)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        ForEach(account.calendars) { calendar in
                            Toggle(calendar.title + (calendar.primary ? " (main)" : ""), isOn: Binding(
                                get: { calendar.enabled },
                                set: { coordinator.setGoogleCalendar(calendar.id, enabled: $0, account: account.subject) }))
                                .toggleStyle(.checkbox)
                                .padding(.leading, 22)
                        }
                    }
                }

                HStack {
                    if coordinator.googleSigningIn {
                        ProgressView().controlSize(.small)
                        Text("Finish signing in in your browser…").font(.system(size: 11)).foregroundStyle(.secondary)
                        Button("Cancel") { coordinator.cancelGoogleSignIn() }.controlSize(.small)
                    } else {
                        Button(coordinator.googleAccounts.isEmpty ? "Sign In with Google…" : "Add Another Google Account…") {
                            coordinator.addGoogleAccount()
                        }
                    }
                }
                if let error = coordinator.googleError {
                    Text(error).font(.system(size: 11)).foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var calendarList: some View {
        let groups = Dictionary(grouping: coordinator.calendars, by: \.source)
        return VStack(alignment: .leading, spacing: 6) {
            ForEach(groups.keys.sorted(), id: \.self) { source in
                Text(source).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                ForEach(groups[source] ?? []) { calendar in
                    Toggle(calendar.title, isOn: Binding(
                        get: { !coordinator.excludedCalendarIDs.contains(calendar.id) },
                        set: { _ in coordinator.toggleCalendarSelection(calendar.id) }))
                        .toggleStyle(.checkbox)
                        .padding(.leading, 8)
                }
            }
        }
    }

    // MARK: - AI tools

    @State private var copiedMCPCommand = false

    /// The helper inside this copy of the app, so the line is right wherever
    /// Sensen is installed (normally /Applications/Sensen.app).
    private var mcpCommand: String {
        let path = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/sensen").path
        let quoted = path.contains(" ") ? "\"\(path)\"" : path
        return "claude mcp add sensen -- \(quoted) mcp"
    }

    private var aiToolsCard: some View {
        SectionCard(
            title: "Use with Claude Code / AI tools",
            subtitle: "Let an AI tool list, read and search your meeting transcripts."
        ) {
            HStack(spacing: 8) {
                Text(mcpCommand)
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                    .lineLimit(2)
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.06)))
                Button(copiedMCPCommand ? "Copied" : "Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(mcpCommand, forType: .string)
                    copiedMCPCommand = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copiedMCPCommand = false }
                }
            }

            Text(
                "Paste it in Terminal once. The tool is read-only: it can't record, change or "
                + "delete anything, and it opens no network connection. But what it reads goes to "
                + "the AI tool you connect, and from there to that tool's model provider."
            )
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var aboutCard: some View {
        SectionCard(title: "Privacy") {
            Text(
                "Speech is transcribed on this Mac by NVIDIA's Parakeet v3 model, running on the "
                + "Neural Engine. Sensen never uploads your audio or your text. The only time it "
                + "uses the network is the one-off model download."
            )
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            Text(
                "One thing worth knowing: transcripts go to the normal macOS clipboard, which "
                + "syncs to your other Apple devices through Universal Clipboard and is readable "
                + "by clipboard manager apps."
            )
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            Text("Version \(appVersion) · 25 European languages, detected automatically")
                .font(.system(size: 10.5))
                .foregroundStyle(.tertiary)
        }
    }

    private var appVersion: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "1.0"
        return short
    }
}
