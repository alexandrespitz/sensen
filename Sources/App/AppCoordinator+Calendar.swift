import AppKit
import Foundation

/// Which part of the window is showing.
enum WindowSection: String, CaseIterable, Identifiable {
    case meetings = "Meetings"
    case dictation = "Dictation"
    case people = "People"
    case settings = "Settings"
    var id: String { rawValue }
}

/// Calendar, Join & Record, and the "another app is using the mic" offer.
extension AppCoordinator {

    /// The event a recording started now should belong to: the menu's event,
    /// but only once it is about to start (10 minutes before) or under way.
    var attachableEvent: CalendarEvent? {
        guard let event = upcomingEvent, event.start.timeIntervalSinceNow <= EventPicker.lookBehind else { return nil }
        return event
    }

    func startCalendarAndMicWatch() {
        notifier.configure()
        notifier.onRecord = { [weak self] in
            guard let self, !self.isInMeeting else { return }
            self.startMeeting(event: self.attachableEvent?.meetingEvent)
        }
        notifier.onOpenMeeting = { [weak self] id in self?.openMeeting(id) }
        calendarService.onChange = { [weak self] in self?.refreshCalendar() }
        calendarAccess = calendarService.access
        googleAccounts = google.accounts
        refreshCalendar()
        refreshGoogle()
        // The menu re-picks the next event every minute from what it has;
        // Google is asked again every five.
        calendarTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshCalendar() }
        }
        googleTimer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshGoogle() }
        }
        updateMicMonitor()
    }

    /// Turning "Use my calendar" on, or the menu's calendar row, asks for
    /// access the first time.
    func enableCalendar() {
        Task { @MainActor in
            let granted = await calendarService.requestAccess()
            calendarAccess = calendarService.access
            if granted {
                if !useCalendar { useCalendar = true }
                refreshCalendar()
            } else if useCalendar {
                useCalendar = false
            }
        }
    }

    func disableCalendar() {
        refreshCalendar()
    }

    /// Settings, where calendars are connected.
    func showCalendarSettings() {
        windowSection = .settings
        DashboardWindowController.shared.show()
    }

    /// Any calendar source on: a Google account, or this Mac's calendars.
    var hasCalendarSource: Bool { !googleAccounts.isEmpty || (useCalendar && calendarAccess == .granted) }

    func refreshCalendar() {
        calendarAccess = calendarService.access
        let now = Date()
        var mac: [CalendarEvent] = []
        if useCalendar, calendarAccess == .granted {
            calendars = calendarService.calendars()
            mac = calendarService.events(
                from: now.addingTimeInterval(-12 * 3600), to: now.addingTimeInterval(EventPicker.lookAhead + 60),
                excluding: excludedCalendarIDs)
        } else {
            calendars = []
        }
        let events = CalendarMerge.merge([googleEvents, mac])
        upcomingEvent = hasCalendarSource ? EventPicker.pick(events, now: now) : nil
    }

    // MARK: - Google

    /// Reads today and the next two days from every signed-in account.
    func refreshGoogle() {
        guard !google.accounts.isEmpty else {
            googleEvents = []
            googleProblems = [:]
            refreshCalendar()
            return
        }
        Task { @MainActor in
            let start = Calendar.current.startOfDay(for: Date())
            let result = await google.events(from: start, to: start.addingTimeInterval(3 * 86_400))
            googleEvents = result.events
            googleProblems = result.problems
            // Counts only: no titles, no tokens.
            let enabled = google.accounts.reduce(0) { $0 + $1.calendars.filter(\.enabled).count }
            Log.info("Google: \(google.accounts.count) account(s), \(enabled) calendar(s) read, "
                + "\(result.events.count) event(s) in the next 3 days, "
                + Self.linkSummary(result.events))
            for (email, problem) in result.problems { Log.error("Google: \(email): \(problem)") }
            googleAccounts = google.accounts
            refreshCalendar()
        }
    }

    func addGoogleAccount() {
        guard !googleSigningIn else { return }
        googleSigningIn = true
        googleError = nil
        Task { @MainActor in
            defer { googleSigningIn = false }
            do {
                let account = try await google.signIn { NSWorkspace.shared.open($0) }
                Log.info("Google: signed in \(account.email), \(account.calendars.count) calendar(s) listed, "
                    + "\(account.calendars.filter(\.enabled).count) ticked")
                googleAccounts = google.accounts
                NSApp.activate(ignoringOtherApps: true)
                refreshGoogle()
            } catch GoogleAuthError.listener(_) where !googleSigningIn {
                // Cancelled.
            } catch {
                googleError = error.localizedDescription
                Log.error("Google sign-in failed: \(error.localizedDescription)")
            }
        }
    }

    func cancelGoogleSignIn() {
        google.cancelSignIn()
        googleSigningIn = false
    }

    func removeGoogleAccount(_ subject: String) {
        Task { @MainActor in
            await google.remove(subject)
            googleAccounts = google.accounts
            refreshGoogle()
        }
    }

    func setGoogleCalendar(_ calendarID: String, enabled: Bool, account subject: String) {
        google.setCalendar(calendarID, enabled: enabled, account: subject)
        googleAccounts = google.accounts
        refreshGoogle()
    }

    var googleConfigured: Bool { GoogleClient.configured != nil }

    /// Opens the event's call link and starts recording it.
    func joinAndRecord() {
        guard let event = upcomingEvent else { return }
        if let link = event.link { NSWorkspace.shared.open(link) }
        if !isInMeeting { startMeeting(event: event.meetingEvent) }
    }

    func toggleCalendarSelection(_ id: String) {
        if excludedCalendarIDs.contains(id) { excludedCalendarIDs.remove(id) } else { excludedCalendarIDs.insert(id) }
    }

    func openCalendarPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars") {
            NSWorkspace.shared.open(url)
        }
    }

    func openInternetAccounts() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Internet-Accounts-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Mic offer

    func updateMicMonitor() {
        guard #available(macOS 14.2, *) else { return }
        if offerToRecordCalls {
            if micMonitor == nil {
                let monitor = MicActivityMonitor()
                monitor.onOtherAppStartedMic = { [weak self] bundleID in
                    Task { @MainActor in self?.otherAppStartedMic(bundleID) }
                }
                monitor.start()
                micMonitor = monitor
            }
        } else {
            (micMonitor as? MicActivityMonitor)?.stop()
            micMonitor = nil
        }
    }

    private func otherAppStartedMic(_ bundleID: String?) {
        // Never during dictation, Gaze Mode or a meeting already recording.
        guard offerToRecordCalls, !isInMeeting, !meetingBusy, !isRecording, !gazeMode else { return }
        guard CallApps.shouldOffer(bundleID: bundleID, calendarEventIsOn: attachableEvent != nil) else {
            Log.info("Mic in use by \(bundleID ?? "another app"); not a call app, no offer")
            return
        }
        let app = bundleID
            .flatMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
            .map { FileManager.default.displayName(atPath: $0.path).replacingOccurrences(of: ".app", with: "") }
        Log.info("Mic in use by \(bundleID ?? "another app"); offering to record")
        notifier.offerToRecord(title: attachableEvent?.title, app: app)
    }

    // MARK: - Window

    func openMeeting(_ id: String) {
        windowSection = .meetings
        selectedMeetingID = id
        DashboardWindowController.shared.show()
    }

    /// Where each event's call link came from, as counts: no titles, no URLs.
    static func linkSummary(_ events: [CalendarEvent]) -> String {
        var conference = 0, location = 0, notes = 0, none = 0
        for e in events {
            if e.conferenceURL != nil { conference += 1 }
            else if MeetingLink.find(url: nil, location: e.location, notes: nil) != nil { location += 1 }
            else if MeetingLink.find(url: nil, location: nil, notes: e.notes) != nil { notes += 1 }
            else { none += 1 }
        }
        return "call links: \(conference) from Google's conference data, \(location) from the location, "
            + "\(notes) from the description, \(none) without"
    }
}
