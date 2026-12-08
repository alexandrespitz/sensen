import Foundation

// `sensen`: the read-only reader for meetings Sensen has recorded.
// It never writes, deletes or records anything (see Sources/Reader).
// Bundled in the app as Sensen.app/Contents/Helpers/sensen.

let usage = """
    sensen: read meetings recorded by Sensen on this Mac (read-only)

    usage:
      sensen meetings list [--limit N] [--json]
      sensen meetings show <id> [--json]
      sensen meetings search <text> [--json]
      sensen mcp                 run an MCP server on stdin/stdout

    Data: $SENSEN_HOME if set, otherwise ~/Library/Application Support/Sensen
    """

func fail(_ message: String, code: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(code)
}

func out(_ string: String) {
    FileHandle.standardOutput.write(Data(string.utf8))
}

func outJSON<T: Encodable>(_ value: T) {
    do { out(String(decoding: try MeetingReader.jsonData(value), as: UTF8.self) + "\n") }
    catch { fail("could not encode JSON: \(error)") }
}

let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
let reader = MeetingReader()
var args = Array(CommandLine.arguments.dropFirst())
let json = args.contains("--json")
args.removeAll { $0 == "--json" }

func takeOption(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name) else { return nil }
    guard i + 1 < args.count else { fail("\(name) needs a value") }
    let value = args[i + 1]
    args.removeSubrange(i...(i + 1))
    return value
}

switch (args.first, args.dropFirst().first) {
case ("mcp", _):
    MCPServer(reader: reader, version: version).run()

case ("meetings", "list"):
    var limit: Int?
    if let raw = takeOption("--limit") {
        guard let n = Int(raw), n >= 1 else { fail("--limit must be a positive number") }
        limit = n
    }
    let meetings = reader.list(limit: limit)
    if json { outJSON(meetings); break }
    if meetings.isEmpty { out("No meetings in \(reader.meetingsFolder.path)\n"); break }
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm"
    for m in meetings {
        let duration = MeetingReader.duration(m.durationSeconds).padding(toLength: 8, withPad: " ", startingAt: 0)
        let status = m.transcriptStatus.padding(toLength: 8, withPad: " ", startingAt: 0)
        out("\(m.id)  \(f.string(from: m.start))  \(duration)\(status)\(m.title)\n")
    }

case ("meetings", "show"):
    guard args.count == 3 else { fail("usage: sensen meetings show <id> [--json]") }
    do {
        if json { out(String(decoding: try reader.transcriptJSON(id: args[2]), as: UTF8.self) + "\n") }
        else { out(try reader.markdown(id: args[2])) }
    } catch { fail("\(error)") }

case ("meetings", "search"):
    guard args.count >= 3 else { fail("usage: sensen meetings search <text> [--json]") }
    let query = args[2...].joined(separator: " ")
    let matches = reader.search(query)
    if json { outJSON(matches); break }
    if matches.isEmpty { fail("No matches for \"\(query)\".") }
    for m in matches { out("\(m.meetingID)  \(m.line)\n") }

case ("--version", _):
    out("sensen \(version)\n")

case ("-h", _), ("--help", _), ("help", _), (nil, _):
    out(usage + "\n")

default:
    fail(usage, code: 2)
}
