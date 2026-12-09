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
        if useCalendar && calendarAccess == .granted { refreshCalendar() }
        calendarTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshCalendar() }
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
        upcomingEvent = nil
    }

    func refreshCalendar() {
        calendarAccess = calendarService.access
        guard useCalendar, calendarAccess == .granted else {
            calendars = []
            upcomingEvent = nil
            return
        }
        calendars = calendarService.calendars()
        let now = Date()
        let events = calendarService.events(
            from: now.addingTimeInterval(-12 * 3600), to: now.addingTimeInterval(EventPicker.lookAhead + 60),
            excluding: excludedCalendarIDs)
        upcomingEvent = EventPicker.pick(events, now: now)
    }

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
}
