import Foundation

/// Where Sensen keeps its data, and the permissions/exclusions that apply to it.
///
/// Everything lives under `~/Library/Application Support/Sensen` with 0700 on
/// directories and 0600 on files. Audio is excluded from Time Machine — the
/// exclusion is re-applied on every create and move because macOS drops the
/// resource value during common file operations.
enum AppPaths {

    static let appName = "Sensen"

    /// Overridable so the CLI and tests can run against a scratch directory.
    nonisolated(unsafe) static var rootOverride: URL?

    static var root: URL {
        if let rootOverride { return rootOverride }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent(appName, isDirectory: true)
    }

    static var recordings: URL { root.appendingPathComponent("recordings", isDirectory: true) }
    static var inflight: URL { recordings.appendingPathComponent("inflight", isDirectory: true) }
    static var done: URL { recordings.appendingPathComponent("done", isDirectory: true) }
    static var quarantine: URL { recordings.appendingPathComponent("quarantine", isDirectory: true) }
    /// Meetings: one folder each (stereo audio.wav + meta.json). A meeting
    /// is written under `inflight/` and moved up a level when it stops.
    static var meetings: URL { root.appendingPathComponent("meetings", isDirectory: true) }
    static var meetingsInflight: URL { meetings.appendingPathComponent("inflight", isDirectory: true) }
    static var historyFile: URL { root.appendingPathComponent("history.json") }
    static var vocabularyFile: URL { root.appendingPathComponent("vocabulary.json") }
    static var lockFile: URL { root.appendingPathComponent("sensen.lock") }
    static var logFile: URL { root.appendingPathComponent("sensen.log") }

    static var allDirectories: [URL] {
        [root, recordings, inflight, done, quarantine, meetings, meetingsInflight]
    }

    /// Creates the directory tree if needed. Safe to call repeatedly.
    @discardableResult
    static func ensure() -> Bool {
        let fm = FileManager.default
        migrateLegacyDataIfNeeded(fm)
        do {
            for dir in allDirectories {
                if !fm.fileExists(atPath: dir.path) {
                    try fm.createDirectory(
                        at: dir, withIntermediateDirectories: true,
                        attributes: [.posixPermissions: 0o700])
                } else {
                    try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
                }
            }
            excludeFromBackup(recordings)
            excludeFromBackup(meetings)
            // Best effort; modern Spotlight largely ignores this, but it costs nothing.
            let marker = recordings.appendingPathComponent(".metadata_never_index")
            if !fm.fileExists(atPath: marker.path) {
                fm.createFile(atPath: marker.path, contents: Data())
            }
            return true
        } catch {
            Log.error("AppPaths.ensure failed: \(error.localizedDescription)")
            return false
        }
    }

    /// Earlier names of the app, newest first: it began life as "Parakeet"
    /// (before the model lent its name back), then shipped as "Blurt".
    static let legacyAppNames = ["Blurt", "Parakeet"]

    /// The bundle ID the app shipped under as Blurt; its settings live there.
    static let legacyBundleID = "com.alexspitz.blurt"

    private static func migrateLegacyDataIfNeeded(_ fm: FileManager) {
        guard rootOverride == nil else { return }
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        migrateLegacyData(in: base, to: root, fm: fm)
        if Bundle.main.bundleIdentifier == "com.alexspitz.sensen" {
            let defaults = UserDefaults.standard
            migrateLegacyDefaults(defaults.persistentDomain(forName: legacyBundleID), to: defaults)
        }
    }

    /// Carries an existing data folder (history, learned rules, recordings)
    /// across a rename, once, before anything is created at the new path.
    /// Takes the newest legacy folder that exists; never touches an existing
    /// destination. A move keeps the 0700/0600 permissions; `ensure()`
    /// re-applies the backup exclusion right after. Returns the folder moved.
    @discardableResult
    static func migrateLegacyData(in base: URL, to destination: URL,
                                  fm: FileManager = .default) -> URL? {
        guard !fm.fileExists(atPath: destination.path) else { return nil }
        for name in legacyAppNames {
            let old = base.appendingPathComponent(name, isDirectory: true)
            guard fm.fileExists(atPath: old.path) else { continue }
            return (try? fm.moveItem(at: old, to: destination)) != nil ? old : nil
        }
        return nil
    }

    /// Copies settings saved under the old bundle ID, once. Keys already set
    /// under the new ID win; the old domain is left in place.
    static func migrateLegacyDefaults(_ old: [String: Any]?, to new: UserDefaults) {
        let doneKey = "migratedLegacyDefaults"
        guard !new.bool(forKey: doneKey) else { return }
        for (key, value) in old ?? [:] where new.object(forKey: key) == nil {
            new.set(value, forKey: key)
        }
        new.set(true, forKey: doneKey)
    }

    /// Marks a file or directory as excluded from Time Machine backups.
    /// Must be re-applied after every create/move — the flag does not survive them.
    static func excludeFromBackup(_ url: URL) {
        var u = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? u.setResourceValues(values)
    }

    /// Tightens permissions on a freshly created file.
    static func protectFile(_ url: URL) {
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: url.path)
        excludeFromBackup(url)
    }

    static func revealInFinder() {
        ensure()
        NSWorkspaceReveal.reveal(root)
    }
}

/// Tiny indirection so `AppPaths` stays usable from the command-line target,
/// where pulling in AppKit for one call would be silly.
enum NSWorkspaceReveal {
    static func reveal(_ url: URL) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = [url.path]
        try? p.run()
    }
}
