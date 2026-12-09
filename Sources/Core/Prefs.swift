import Foundation

/// Audio (dictation and meetings) is deleted this long after it was
/// recorded, and never before its transcript exists. Transcripts are kept.
/// A meeting pinned with "Keep audio" is exempt, and so is dictation audio
/// when "Keep my dictation audio" is on.
enum AudioRetention {
    static let days = 30
    static var seconds: TimeInterval { Double(days) * 86_400 }
}

/// Settings live in UserDefaults and are read from several threads (delivery
/// runs off the main thread), so reads go straight to `UserDefaults`, which is
/// thread-safe. `SettingsModel` is the SwiftUI-facing wrapper.
enum Prefs {

    enum Key {
        static let hotkeyID = "hotkeyID"
        static let autoPaste = "autoPaste"
        static let saveHistory = "saveHistory"
        /// Retired in 2.0.0-beta.3; read once by the migration.
        static let retention = "audioRetention"
        static let keepDictationAudio = "keepDictationAudio"
        static let showInDock = "showInDock"
        static let retentionMigrated = "retentionMigrated30d"
        static let didOnboard = "didCompleteOnboarding"
        static let launchAtLogin = "launchAtLogin"
        static let livePreview = "livePreview"
        static let playSounds = "playSounds"
        static let inputDeviceUID = "inputDeviceUID"
        static let languageHint = "languageHint"
        static let tidyEnabled = "tidyEnabled"
        static let copyAfterInsert = "copyAfterInsert"
        static let allowUnverifiedModel = "allowUnverifiedModel"
        static let meetingConsentShown = "meetingConsentShown"
        static let meetingAudioRetention = "meetingAudioRetention"
        static let useCalendar = "useCalendar"
        static let excludedCalendarIDs = "excludedCalendarIDs"
        static let offerToRecordCalls = "offerToRecordCalls"
    }

    private static var defaults: UserDefaults { .standard }

    static func registerDefaults() {
        defaults.register(defaults: [
            Key.hotkeyID: HotkeySpec.default.id,
            Key.autoPaste: true,
            Key.saveHistory: true,
            Key.didOnboard: false,
            Key.launchAtLogin: false,
            Key.livePreview: true,
            Key.playSounds: true,
            Key.tidyEnabled: false,
            Key.useCalendar: false,
            Key.offerToRecordCalls: true,
        ])
    }

    static var hotkey: HotkeySpec {
        get { HotkeySpec.withID(defaults.string(forKey: Key.hotkeyID)) }
        set { defaults.set(newValue.id, forKey: Key.hotkeyID) }
    }

    /// Whether the one-time "let people know you're recording" note was shown.
    static var meetingConsentShown: Bool {
        get { defaults.bool(forKey: Key.meetingConsentShown) }
        set { defaults.set(newValue, forKey: Key.meetingConsentShown) }
    }

    /// Exempts dictation audio from the 30-day deletion. Off by default.
    static var keepDictationAudio: Bool {
        get { defaults.bool(forKey: Key.keepDictationAudio) }
        set { defaults.set(newValue, forKey: Key.keepDictationAudio) }
    }

    /// Shows Sensen in the Dock and ⌘-Tab, so it stays findable when a full
    /// menu bar hides its icon. On by default.
    static func showInDock(_ store: UserDefaults = .standard) -> Bool {
        store.object(forKey: Key.showInDock) as? Bool ?? true
    }
    static var showInDock: Bool {
        get { showInDock(defaults) }
        set { defaults.set(newValue, forKey: Key.showInDock) }
    }

    /// One-time move from the old retention pickers to the 30-day rule.
    ///
    /// Meeting audio used to be kept forever unless a limit was picked, so
    /// meetings recorded under "Keep meeting audio" (the old default) are
    /// pinned: nothing recorded before this version loses its audio without
    /// the user choosing. A 7- or 30-day choice needs no pins. Dictation's old
    /// 1-day / 7-day / immediate choices all become the 30-day default, with
    /// "Keep my dictation audio" off. Returns how many meetings were pinned.
    @discardableResult
    static func migrateRetention(store: UserDefaults = .standard, pin: () -> Int) -> Int {
        guard !store.bool(forKey: Key.retentionMigrated) else { return 0 }
        let oldMeeting = store.string(forKey: Key.meetingAudioRetention) ?? "keep"
        let pinned = oldMeeting == "keep" ? pin() : 0
        store.removeObject(forKey: Key.meetingAudioRetention)
        store.removeObject(forKey: Key.retention)
        store.set(true, forKey: Key.retentionMigrated)
        return pinned
    }

    /// Read the Mac's calendars to name meetings and offer Join & Record.
    /// Off until the user turns it on (that is when access is requested).
    static var useCalendar: Bool {
        get { defaults.bool(forKey: Key.useCalendar) }
        set { defaults.set(newValue, forKey: Key.useCalendar) }
    }

    /// Calendars the user unticked.
    static var excludedCalendarIDs: Set<String> {
        get { Set(defaults.stringArray(forKey: Key.excludedCalendarIDs) ?? []) }
        set { defaults.set(newValue.sorted(), forKey: Key.excludedCalendarIDs) }
    }

    /// Offer (never start) a recording when another app starts using the mic.
    static var offerToRecordCalls: Bool {
        get { defaults.bool(forKey: Key.offerToRecordCalls) }
        set { defaults.set(newValue, forKey: Key.offerToRecordCalls) }
    }

    static var autoPaste: Bool {
        get { defaults.bool(forKey: Key.autoPaste) }
        set { defaults.set(newValue, forKey: Key.autoPaste) }
    }

    static var saveHistory: Bool {
        get { defaults.bool(forKey: Key.saveHistory) }
        set { defaults.set(newValue, forKey: Key.saveHistory) }
    }

    static var didCompleteOnboarding: Bool {
        get { defaults.bool(forKey: Key.didOnboard) }
        set { defaults.set(newValue, forKey: Key.didOnboard) }
    }

    static var launchAtLogin: Bool {
        get { defaults.bool(forKey: Key.launchAtLogin) }
        set { defaults.set(newValue, forKey: Key.launchAtLogin) }
    }

    static var livePreview: Bool {
        get { defaults.bool(forKey: Key.livePreview) }
        set { defaults.set(newValue, forKey: Key.livePreview) }
    }

    static var playSounds: Bool {
        get { defaults.bool(forKey: Key.playSounds) }
        set { defaults.set(newValue, forKey: Key.playSounds) }
    }

    /// nil = whatever the system default input is.
    static var inputDeviceUID: String? {
        get { defaults.string(forKey: Key.inputDeviceUID) }
        set { defaults.set(newValue, forKey: Key.inputDeviceUID) }
    }

    /// ISO code ("fr") to pin the recognizer to one language; nil = auto-detect.
    static var languageHint: String? {
        get { defaults.string(forKey: Key.languageHint) }
        set { defaults.set(newValue, forKey: Key.languageHint) }
    }

    static var tidyEnabled: Bool {
        get { defaults.bool(forKey: Key.tidyEnabled) }
        set { defaults.set(newValue, forKey: Key.tidyEnabled) }
    }

    /// Whether direct gaze insertions should also land on the clipboard.
    /// Off by default: the point of insertion is that the words go only
    /// where you aimed them.
    /// Escape hatch for people who deliberately want to run a newer upstream
    /// model than this build pins. Off by default, and there is no UI for it:
    /// `defaults write com.alexspitz.sensen allowUnverifiedModel -bool true`.
    static var allowUnverifiedModel: Bool {
        defaults.bool(forKey: Key.allowUnverifiedModel)
    }

    static var copyAfterInsert: Bool {
        get { defaults.bool(forKey: Key.copyAfterInsert) }
        set { defaults.set(newValue, forKey: Key.copyAfterInsert) }
    }
}
