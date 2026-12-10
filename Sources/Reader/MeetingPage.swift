import Foundation

/// What the window shows about meetings, worked out from the stored files.
/// No UI here, so it can be tested.
enum MeetingPage {

    /// Consecutive lines by one speaker, read as one paragraph.
    struct Turn: Equatable, Identifiable {
        var id: Int
        /// "You", a name, "Speaker 3", or "Them" when voices weren't told apart.
        var speaker: String
        var isMe: Bool
        /// False for a voice nobody has named yet.
        var isNamed: Bool
        var cluster: String?
        var start: Double
        var end: Double
        var text: String
    }

    static let me = "You"
    /// A pause this long starts a new paragraph, also for the same speaker.
    static let longPause: Double = 20

    static func turns(_ segments: [MeetingReader.Segment]) -> [Turn] {
        var turns: [Turn] = []
        for s in segments {
            let text = s.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let isMe = s.channel == "me"
            let speaker = isMe ? me : MeetingReader.label(s)
            if let last = turns.last, last.speaker == speaker, last.isMe == isMe, s.start - last.end < longPause {
                turns[turns.count - 1].text += " " + text
                turns[turns.count - 1].end = max(last.end, s.end)
            } else {
                turns.append(Turn(
                    id: turns.count, speaker: speaker, isMe: isMe, isNamed: isMe || s.speaker?.isEmpty == false,
                    cluster: s.cluster, start: s.start, end: s.end, text: text))
            }
        }
        return turns
    }

    struct Item: Equatable, Identifiable {
        var meeting: MeetingReader.Meeting
        var turns: [Turn]
        var id: String { meeting.id }

        var isPending: Bool { meeting.transcriptStatus == "pending" || (meeting.transcriptStatus == "none" && meeting.hasAudio) }
        var isFailed: Bool { meeting.transcriptStatus == "failed" }
        var nothingSaid: Bool { !isPending && !isFailed && turns.isEmpty }
    }

    /// nil for a meeting that has no title of its own: those are stored under
    /// their date and time, which the page already shows.
    static func title(_ m: MeetingReader.Meeting) -> String? {
        m.event == nil && m.title.hasPrefix("Meeting — ") ? nil : m.title
    }

    /// Everyone there, without me: the voices with a name first, then invited
    /// people who weren't recognised. `mine` is how I appear on invitations.
    static func others(_ item: Item, mine: Set<String>) -> [String] {
        var names: [String] = []
        func add(_ name: String) {
            if !names.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) { names.append(name) }
        }
        for t in item.turns where !t.isMe && t.isNamed { add(t.speaker) }
        for p in item.meeting.event?.attendees ?? [] {
            let name = p.name?.trimmingCharacters(in: .whitespaces) ?? ""
            let email = p.email ?? ""
            guard !mine.contains(name.lowercased()), !mine.contains(email.lowercased()) else { continue }
            let shown = name.isEmpty ? String(email.prefix { $0 != "@" }) : name
            if !shown.isEmpty { add(shown) }
        }
        return names
    }

    /// "8:56 PM · Ms. Alvarez, you"
    static func subtitle(_ item: Item, mine: Set<String>) -> String {
        let time = item.meeting.start.formatted(date: .omitted, time: .shortened)
        if item.isFailed { return "\(time) · couldn't be transcribed" }
        if item.nothingSaid { return "\(time) · nothing was said" }
        let others = others(item, mine: mine)
        guard !others.isEmpty else { return time }
        let shown = others.count > 2 ? [others[0], "\(others.count - 1) others"] : others
        return "\(time) · " + (shown + ["you"]).joined(separator: ", ")
    }

    // MARK: - Days

    struct Day<Entry: Identifiable>: Identifiable {
        var date: Date
        var entries: [Entry]
        var id: Date { date }
    }

    /// `entries` are newest first, and stay that way.
    static func days<Entry>(_ entries: [Entry], calendar: Calendar = .current, date: (Entry) -> Date) -> [Day<Entry>] {
        var days: [Day<Entry>] = []
        for entry in entries {
            let day = calendar.startOfDay(for: date(entry))
            if days.last?.date == day { days[days.count - 1].entries.append(entry) }
            else { days.append(Day(date: day, entries: [entry])) }
        }
        return days
    }

    /// Today, Yesterday, the weekday within the last week, then the date.
    static func dayName(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        let ago = calendar.dateComponents(
            [.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day ?? 0
        if ago == 0 { return "Today" }
        if ago == 1 { return "Yesterday" }
        if (2...6).contains(ago) { return date.formatted(.dateTime.weekday(.wide)) }
        let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: now)
        return sameYear ? date.formatted(.dateTime.month(.wide).day())
            : date.formatted(.dateTime.month(.wide).day().year())
    }

    // MARK: - Words

    /// "6 s", "3 min 28 s", "1 h 5 min".
    static func length(_ seconds: Double?) -> String {
        guard let seconds else { return "" }
        let total = Int(seconds.rounded())
        if total < 60 { return "\(total) s" }
        if total < 3600 { return total % 60 == 0 ? "\(total / 60) min" : "\(total / 60) min \(total % 60) s" }
        return total / 60 % 60 == 0 ? "\(total / 3600) h" : "\(total / 3600) h \(total / 60 % 60) min"
    }

    /// Up to two letters for a person's circle.
    static func initials(_ name: String) -> String {
        let words = name.split { !$0.isLetter && !$0.isNumber }
            .filter { !["mr", "mrs", "ms", "dr"].contains($0.lowercased()) }
        guard let first = words.first?.first else { return "?" }
        guard words.count > 1, let last = words.last?.first else { return String(first).uppercased() }
        return "\(first)\(last)".uppercased()
    }

    /// A colour number per name. It comes from the name, so a person looks the
    /// same in every meeting; when two people in one meeting land on the same
    /// colour, the second takes the next free one.
    static func colors(_ names: [String], of count: Int) -> [String: Int] {
        var result: [String: Int] = [:]
        for name in names where result[name] == nil {
            var hash: UInt32 = 2_166_136_261
            for byte in name.lowercased().utf8 { hash = (hash ^ UInt32(byte)) &* 16_777_619 }
            var slot = Int(hash % UInt32(count))
            if result.count < count { while result.values.contains(slot) { slot = (slot + 1) % count } }
            result[name] = slot
        }
        return result
    }

    static func fileName(_ m: MeetingReader.Meeting) -> String {
        let name = title(m) ?? "Untitled recording"
        return "\(m.id.prefix(10)) " + String(name.map { "/:\\".contains($0) ? "-" : $0 }) + ".md"
    }

    /// Whole days until retention removes the audio; 0 means today.
    static func daysLeft(from kept: Date, days: Int, now: Date = Date()) -> Int {
        max(0, Int((kept.addingTimeInterval(Double(days) * 86_400).timeIntervalSince(now) / 86_400).rounded(.up)))
    }

    // MARK: - Search

    static func find(_ needle: String, in text: String) -> Range<String.Index>? {
        text.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive])
    }

    /// The words around the first match, or nil when there is none.
    static func snippet(_ needle: String, in text: String, before: Int = 24, after: Int = 60) -> String? {
        guard let hit = find(needle, in: text) else { return nil }
        var from = text.index(hit.lowerBound, offsetBy: -before, limitedBy: text.startIndex) ?? text.startIndex
        if from > text.startIndex, let space = text[from..<hit.lowerBound].firstIndex(of: " ") { from = text.index(after: space) }
        let to = text.index(hit.upperBound, offsetBy: after, limitedBy: text.endIndex) ?? text.endIndex
        return (from > text.startIndex ? "…" : "") + text[from..<to].replacingOccurrences(of: "\n", with: " ")
    }

    struct Hit: Identifiable {
        var item: Item
        /// What was said, or nil when only the title or a name matched.
        var snippet: String?
        /// With the snippet: a lazy list kept showing the row of an earlier
        /// search when only the words around the match had changed.
        var id: String { "\(item.id) \(snippet ?? "")" }
    }

    static func search(_ needle: String, in items: [Item], mine: Set<String>) -> [Hit] {
        items.compactMap { item in
            if let said = item.turns.lazy.compactMap({ snippet(needle, in: $0.text) }).first {
                return Hit(item: item, snippet: said)
            }
            let about = ([title(item.meeting)] + others(item, mine: mine)).compactMap { $0 }
            return about.contains { find(needle, in: $0) != nil } ? Hit(item: item, snippet: nil) : nil
        }
    }
}
