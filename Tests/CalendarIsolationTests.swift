import XCTest

/// Google lives in Sources/Calendar and nowhere else. The code that touches
/// audio, transcripts, voices and meetings must not reach the network, and
/// must not know the Google module exists. If one of these fails, the change
/// is moving data toward Google: stop and rethink it.
final class CalendarIsolationTests: XCTestCase {

    private let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()

    private func swiftFiles(_ folder: String) throws -> [URL] {
        let dir = repo.appendingPathComponent(folder)
        let items = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        return items.filter { $0.pathExtension == "swift" }
    }

    /// Code with no comments or string contents, so a mention in prose
    /// doesn't count but any real use does.
    private func code(_ url: URL) throws -> String {
        try String(contentsOf: url, encoding: .utf8)
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> Substring in
                if let r = line.range(of: "//") { return line[..<r.lowerBound] }
                return line
            }
            .joined(separator: "\n")
    }

    /// Every type the Calendar module declares.
    private func calendarModuleTypes() throws -> Set<String> {
        var names: Set<String> = []
        let pattern = try NSRegularExpression(pattern: #"(?:class|struct|enum|protocol|actor)\s+([A-Z]\w*)"#)
        for file in try swiftFiles("Sources/Calendar") {
            let text = try code(file)
            for m in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                names.insert(String(text[Range(m.range(at: 1), in: text)!]))
            }
        }
        // Nested helper names too generic to search for on their own.
        return names.subtracting(["Item", "Event", "When", "Person", "Conference", "EntryPoint", "Reply",
                                  "CalendarList", "EventList", "KeychainError", "CodingKeys"])
    }

    /// The audio, transcription, speaker and meeting code.
    private func protectedFiles() throws -> [URL] {
        let services = try swiftFiles("Sources/Services").filter {
            // The update check is the one other network call, and the EventKit
            // reader is the Mac calendar; neither is audio or meeting code.
            !["UpdateChecker.swift", "CalendarService.swift"].contains($0.lastPathComponent)
        }
        return try swiftFiles("Sources/Core") + swiftFiles("Sources/Reader") + swiftFiles("Sources/SensenTool") + services
    }

    func testAudioAndMeetingCodeNeverReachesTheNetworkOrGoogle() throws {
        let banned = try calendarModuleTypes().union(["URLSession", "URLRequest", "googleapis", "accounts.google"])
        XCTAssertTrue(banned.contains("GoogleAccounts"), "the scan found the module's types")
        var hits: [String] = []
        for file in try protectedFiles() {
            let text = try code(file)
            for name in banned {
                let pattern = "\\b" + NSRegularExpression.escapedPattern(for: name) + "\\b"
                if text.range(of: pattern, options: .regularExpression) != nil {
                    hits.append("\(file.lastPathComponent): \(name)")
                }
            }
        }
        XCTAssertEqual(hits, [], "audio/meeting code references the network or the Google module")
        XCTAssertGreaterThan(try protectedFiles().count, 20, "the scan covers the real folders")
    }

    func testCalendarModuleDoesNotTouchMeetingData() throws {
        let banned = ["MeetingStore", "MeetingTranscript", "PeopleStore", "VoiceLibrary", "MeetingSpeakers",
                      "AppPaths", "WavWriter", "TranscriptionWorker", "MeetingReader", "HistoryStore"]
        for file in try swiftFiles("Sources/Calendar") {
            let text = try code(file)
            for name in banned where text.contains(name) {
                XCTFail("\(file.lastPathComponent) uses \(name)")
            }
        }
    }

    func testCalendarModuleOnlyNamesGooglesHosts() throws {
        let urls = try NSRegularExpression(pattern: #"https?://([A-Za-z0-9.\-]+)"#)
        for file in try swiftFiles("Sources/Calendar") {
            let text = try String(contentsOf: file, encoding: .utf8)
            for m in urls.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                let host = String(text[Range(m.range(at: 1), in: text)!])
                XCTAssertTrue(GoogleHosts.allowed.contains(host) || host == "127.0.0.1",
                              "\(file.lastPathComponent) names \(host)")
            }
        }
    }

    func testOnlyTheCalendarModuleAndUpdateCheckerUseURLSession() throws {
        var users: [String] = []
        for folder in ["Sources/Core", "Sources/Reader", "Sources/Services", "Sources/App", "Sources/UI",
                       "Sources/Calendar", "Sources/SensenTool", "Sources/CLI"] {
            for file in try swiftFiles(folder) where try code(file).contains("URLSession") {
                users.append("\(folder)/\(file.lastPathComponent)")
            }
        }
        XCTAssertEqual(users.sorted(), ["Sources/Calendar/GoogleOAuth.swift", "Sources/Services/UpdateChecker.swift"])
    }
}
