import Foundation

/// Which apps using the microphone are worth a "Record this call?" offer.
/// Call apps always are. Browsers only while a calendar event is on (a Meet
/// or Zoom web call); otherwise a browser mic is a voice note, a dictation
/// site, anything. Every other app (Claude, ChatGPT, dictation tools, voice
/// memos) never is.
enum CallApps {

    /// Matched against the app's bundle ID and its helpers' (`<id>.helper`…).
    static let callApps: [String] = [
        "us.zoom",                           // Zoom and its helpers (us.zoom.xos, .aomhost, .CptHost)
        "com.microsoft.teams", "com.microsoft.teams2",
        "com.cisco.webexmeetingsapp", "Cisco-Systems.Spark",  // Webex
        "com.apple.FaceTime",
        "com.tinyspeck.slackmacgap",         // Slack huddles
        "com.hnc.Discord",
        "net.whatsapp.WhatsApp", "desktop.WhatsApp",
        "org.whispersystems.signal-desktop",
        "ru.keepcoder.Telegram",
        "co.teamport.around",                // Around
        "app.tuple.app",                     // Tuple
        "com.skype.skype",
        "com.ringcentral.glip",
    ]

    static let browsers: [String] = [
        "com.google.Chrome", "com.google.Chrome.beta", "com.google.Chrome.canary",
        "com.apple.Safari", "com.apple.WebKit",   // Safari's media runs in WebKit's GPU process
        "company.thebrowser.Browser",             // Arc
        "com.microsoft.edgemac",
        "com.brave.Browser",
        "org.mozilla.firefox",
        "com.vivaldi.Vivaldi",
        "com.operasoftware.Opera",
    ]

    static func shouldOffer(bundleID: String?, calendarEventIsOn: Bool) -> Bool {
        guard let id = bundleID?.lowercased(), !id.isEmpty else { return false }
        if matches(id, callApps) { return true }
        return calendarEventIsOn && matches(id, browsers)
    }

    /// Several apps can have the microphone at once (a note taker and the
    /// browser the call is in): the one to offer for, call apps first.
    static func appToOffer(among ids: [String?], calendarEventIsOn: Bool) -> String? {
        let ids = ids.compactMap { $0 }
        return ids.first { shouldOffer(bundleID: $0, calendarEventIsOn: false) }
            ?? ids.first { shouldOffer(bundleID: $0, calendarEventIsOn: calendarEventIsOn) }
    }

    private static func matches(_ id: String, _ list: [String]) -> Bool {
        list.contains { let base = $0.lowercased(); return id == base || id.hasPrefix(base + ".") }
    }
}
