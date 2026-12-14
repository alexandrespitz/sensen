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

    func startCalendarAndMicWatch() {
        notifier.configure()
        notifier.onRecord = { [weak self] in
            guard let self, !self.isInMeeting else { return }
            self.startMeeting(event: self.attachableEvent?.meetingEvent)
        }
        notifier.onOpenMeeting = { [weak self] id in self?.openMeeting(id) }
        notifier.onJoinAndRecord = { [weak self] key in
            guard let self else { return }
            let event = self.calendarEvents.first { MeetingStartAlert.key($0) == key }
            Log.info("Join & Record from the meeting-start notification (event \(event == nil ? "gone" : "found"))")
            if let event { self.joinAndRecord(event) }
        }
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

    /// Settings, where calendars are connected and permissions are given.
    func showSettings() {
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
                from: now.addingTimeInterval(-12 * 3600), to: max(now.addingTimeInterval(EventPicker.lookAhead + 60),
                        Calendar.current.startOfDay(for: now).addingTimeInterval(86_400)),
                excluding: excludedCalendarIDs)
        } else {
            calendars = []
        }
        let events = CalendarMerge.merge([googleEvents, mac])
        show(hasCalendarSource ? events : [], now: now)
    }

    func show(_ events: [CalendarEvent], now: Date = Date()) {
        upcomingEvent = EventPicker.pick(events, now: now)
        attachableEvent = EventPicker.current(events, now: now)
        todayEvents = EventPicker.today(events, now: now)
        calendarEvents = events
        announceMeetingStart(events, now: now)
    }

    /// Like Granola: when a meeting with a call link is about to start, a
    /// notification with a Join & Record button. Nothing starts on its own.
    private func announceMeetingStart(_ events: [CalendarEvent], now: Date) {
        guard UIPreview.section == nil else { return }
        let due = MeetingStartAlert.due(events, now: now, announced: announcedMeetingStarts)
        guard let event = due.first else { return }
        announcedMeetingStarts.formUnion(due.map(MeetingStartAlert.key))
        guard offerToRecordCalls, !isInMeeting, !meetingBusy else { return }
        Log.info("Meeting with a call link is starting; offering Join & Record")
        let title = event.title
        notifier.offerMeetingStart(title: title, key: MeetingStartAlert.key(event)) { [weak self] in
            self?.notificationsBlocked = true
            self?.hud.show(
                .message("\(title) is starting. To join and record it, click Join & Record in Sensen's menu."),
                autoHideAfter: 12)
        }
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
            logEventFields(result.events)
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

    /// Opens the event's call link, if it has one, and starts recording it.
    func joinAndRecord(_ event: CalendarEvent? = nil) {
        guard let event = event ?? upcomingEvent else { return }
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
                monitor.onOtherAppsStartedMic = { [weak self] bundleIDs in
                    Task { @MainActor in self?.otherAppsStartedMic(bundleIDs) }
                }
                monitor.start()
                micMonitor = monitor
            }
        } else {
            (micMonitor as? MicActivityMonitor)?.stop()
            micMonitor = nil
        }
    }

    private func otherAppsStartedMic(_ bundleIDs: [String?]) {
        // Never during dictation, Gaze Mode or a meeting already recording.
        guard offerToRecordCalls, !isInMeeting, !meetingBusy, !isRecording, !gazeMode else { return }
        let names = bundleIDs.map { $0 ?? "another app" }.joined(separator: ", ")
        refreshCalendar()
        let eventIsOn = attachableEvent != nil
        guard let bundleID = CallApps.appToOffer(among: bundleIDs, calendarEventIsOn: eventIsOn) else {
            Log.info("Mic in use by \(names); no offer (calendar event on: \(eventIsOn))")
            return
        }
        let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
            .map { FileManager.default.displayName(atPath: $0.path).replacingOccurrences(of: ".app", with: "") }
        Log.info("Mic in use by \(names); offering to record")
        let title = attachableEvent?.title
        notifier.offerToRecord(title: title, app: app) { [weak self] in
            Log.info("Notifications are off for Sensen; showing the offer on screen instead")
            self?.notificationsBlocked = true
            self?.hud.show(
                .message("\(title ?? "A call") is on. To record it, click Start Meeting in Sensen's menu or window."),
                autoHideAfter: 12)
        }
    }

    func checkNotifications() {
        guard UIPreview.section == nil else { return }
        Task { @MainActor in notificationsBlocked = await notifier.isBlocked() }
    }

    func openNotificationSettings() {
        let id = Bundle.main.bundleIdentifier ?? ""
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(id)") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Window

    func openMeeting(_ id: String) {
        windowSection = .meetings
        selectedMeetingID = id
        DashboardWindowController.shared.show()
    }

    /// For "why wasn't my meeting picked up": today's events as times and
    /// which fields hold something, once each time they change. Never what
    /// the fields say.
    private func logEventFields(_ events: [CalendarEvent]) {
        let lines = events.filter { Calendar.current.isDateInToday($0.start) }.map(Self.fieldSummary)
        guard lines != loggedEventFields else { return }
        loggedEventFields = lines
        for line in lines { Log.info("Google event \(line)") }
    }

    static func fieldSummary(_ e: CalendarEvent) -> String {
        func has(_ s: String?) -> String { s?.isEmpty == false ? "yes" : "no" }
        let from = e.conferenceURL != nil ? "conference data"
            : MeetingLink.find(url: nil, location: e.location, notes: nil) != nil ? "location"
            : MeetingLink.find(url: nil, location: nil, notes: e.notes) != nil ? "description" : "none"
        let f = ISO8601DateFormatter()
        return "\(f.string(from: e.start))–\(f.string(from: e.end)): location \(has(e.location)), "
            + "description \(has(e.notes)), conference \(e.conferenceURL == nil ? "no" : "yes"), "
            + "all-day \(e.isAllDay ? "yes" : "no"), declined \(e.declined ? "yes" : "no"), link from \(from)"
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
