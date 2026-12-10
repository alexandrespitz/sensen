import AppKit
import SwiftUI

@main
struct SensenApp: App {

    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @ObservedObject private var coordinator = AppCoordinator.shared

    var body: some Scene {
        MenuBarExtra {
            MenuBarView(coordinator: coordinator)
        } label: {
            if coordinator.isInMeeting {
                Image(nsImage: MeetingIndicator.image(elapsed: coordinator.meetingElapsed))
            } else {
                Image(systemName: coordinator.menuBarSymbol)
            }
        }
        .menuBarExtraStyle(.menu)
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") { coordinator.showSettings() }.keyboardShortcut(",")
            }
            CommandMenu("Meeting") {
                // Fixed title and always on: SwiftUI doesn't refresh this item
                // when a recording starts. toggleMeeting checks the state.
                Button("Start or Stop Meeting") { coordinator.toggleMeeting() }
                    .keyboardShortcut("m", modifiers: [.command, .shift])
            }
        }
    }
}

/// Startup order matters: take the single-instance lock before anything touches
/// the recordings directory, because holding that lock for the whole session is
/// what lets recovery treat "still in inflight/" as "abandoned".
final class AppDelegate: NSObject, NSApplicationDelegate {

    private let instanceGuard = SingleInstanceGuard()

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let section = UIPreview.section {
            // Debug builds only: the window alone, against a scratch data
            // folder, with no hotkey, microphone, calendar or Keychain.
            NSApp.setActivationPolicy(.regular)
            MainActor.assumeIsolated {
                let env = ProcessInfo.processInfo.environment
                AppCoordinator.shared.windowSection = section
                AppCoordinator.shared.selectedMeetingID = env["SENSEN_UI_PREVIEW_MEETING"]
                NSApp.appearance = env["SENSEN_UI_PREVIEW_LOOK"].flatMap {
                    NSAppearance(named: $0 == "light" ? .aqua : .darkAqua)
                }
                UIPreview.fill(AppCoordinator.shared)
                DashboardWindowController.shared.show()
                // SENSEN_UI_PREVIEW_THEN=Meetings switches page after 2 s, to
                // check going from one page to another.
                if let next = ProcessInfo.processInfo.environment["SENSEN_UI_PREVIEW_THEN"].flatMap(WindowSection.init) {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { AppCoordinator.shared.windowSection = next }
                }
            }
            return
        }
        guard instanceGuard.acquire() else {
            let alert = NSAlert()
            alert.messageText = "Sensen is already running"
            alert.informativeText =
                "Look for Sensen in the Dock or the menu bar. If it is in neither, "
                + "quit the other copy from Activity Monitor and open Sensen again."
            alert.alertStyle = .warning
            alert.runModal()
            NSApp.terminate(nil)
            return
        }

        NSApp.setActivationPolicy(Prefs.showInDock ? .regular : .accessory)

        MainActor.assumeIsolated {
            let coordinator = AppCoordinator.shared
            coordinator.start()
            if !coordinator.didCompleteOnboarding {
                DashboardWindowController.shared.show()
            }
        }
    }

    /// Sensen lives in the menu bar, which can hide its icon when the bar is
    /// full. Opening Sensen again (Finder, Spotlight, Launchpad, `open -a`)
    /// brings its window up instead of doing nothing.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        MainActor.assumeIsolated { DashboardWindowController.shared.show() }
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated {
            AppCoordinator.shared.shutdown()
        }
        instanceGuard.release()
    }
}

/// The dashboard is a hand-managed window rather than a SwiftUI `Window` scene:
/// a menu bar app needs to open it from places SwiftUI's scene plumbing cannot
/// reach, such as launch-time onboarding.
/// `SENSEN_UI_PREVIEW=People SENSEN_DATA_DIR=/tmp/x Sensen.app/Contents/MacOS/Sensen`
/// opens just the window, for checking layouts. Debug builds only.
enum UIPreview {
    static let section: WindowSection? = {
        #if DEBUG
        let env = ProcessInfo.processInfo.environment
        guard let name = env["SENSEN_UI_PREVIEW"], let dir = env["SENSEN_DATA_DIR"], !dir.isEmpty else { return nil }
        AppPaths.rootOverride = URL(fileURLWithPath: dir, isDirectory: true)
        return WindowSection(rawValue: name) ?? .meetings
        #else
        return nil
        #endif
    }()

    /// SENSEN_UI_PREVIEW_STATE=events, quiet or recording: made-up meetings
    /// for checking the Meetings page.
    @MainActor static func fill(_ c: AppCoordinator) {
        #if DEBUG
        guard let state = ProcessInfo.processInfo.environment["SENSEN_UI_PREVIEW_STATE"] else { return }
        c.googleAccounts = [GoogleAccount(subject: "preview", email: "alex@example.com", calendars: [])]
        func event(_ title: String, in minutes: Double, link: Bool) -> CalendarEvent {
            let start = Date().addingTimeInterval(minutes * 60)
            return CalendarEvent(
                id: title, title: title, start: start, end: start.addingTimeInterval(1800), isAllDay: false,
                calendarID: "c", calendarTitle: "Work", attendees: [], declined: false,
                conferenceURL: link ? URL(string: "https://meet.google.com/abc-defg-hij") : nil)
        }
        if state != "quiet" {
            c.show([event("Weekly planning", in: 12, link: true), event("Coffee with Dana", in: 40, link: false),
                    event("Quarterly roadmap review with the whole product and design team", in: 90, link: true)])
        }
        c.notificationsBlocked = state == "blocked"
        if state == "transcribing" { c.transcribing = Dictionary(uniqueKeysWithValues: MeetingReader(root: AppPaths.root).list().map { ($0.id, 0.4) }) }
        if state == "recording" {
            c.meetingStartedAt = Date().addingTimeInterval(-754)
            c.meetingElapsed = 754
            c.recordingTitle = "Weekly planning"
        }
        #endif
    }
}

@MainActor
final class DashboardWindowController {

    static let shared = DashboardWindowController()

    private var window: NSWindow?

    func show() {
        if let window {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            AppCoordinator.shared.refreshPending()
            return
        }

        let hosting = NSHostingController(
            rootView: DashboardView(coordinator: AppCoordinator.shared))
        // The window decides its own size. Left to SwiftUI, a page whose ideal
        // height is taller than the window (People, with its wrapped intro)
        // grows the hosting view past the window, and AppKit shows its bottom:
        // the sidebar rows and the page header end up above the visible area.
        hosting.sizingOptions = []
        let window = NSWindow(contentViewController: hosting)
        window.contentMinSize = NSSize(width: 900, height: 600)
        window.title = "Sensen"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 1080, height: 720))
        window.center()

        self.window = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        // Opening the window shouldn't put the cursor in the search field.
        DispatchQueue.main.async { window.makeFirstResponder(nil) }
        AppCoordinator.shared.refreshPending()
    }
}
