import XCTest

final class MeetingReaderTests: XCTestCase {

    private var root: URL!
    private var reader: MeetingReader { MeetingReader(root: root) }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("sensen-reader-\(UUID().uuidString)", isDirectory: true)
        try makeFixtures()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Fixtures

    /// Three finished meetings (one transcribed through the app's own
    /// encoder, one pending, one done by hand), one in flight, one broken.
    private func makeFixtures() throws {
        let model = TranscriptModel(name: "FluidInference/parakeet-tdt-0.6b-v3-coreml", version: "pinned test", hash: "abc")
        let file = MeetingTranscriptFile(model: model, transcribedAt: Date(timeIntervalSince1970: 1_796_000_000), segments: [
            TranscriptSegment(start: 3.2, end: 6.0, channel: .them, text: "Good morning everyone."),
            TranscriptSegment(start: 7.1, end: 9.0, channel: .me, text: "Let's look at the Roadmap first."),
            TranscriptSegment(start: 192.5, end: 195.0, channel: .them, text: "The roadmap ships in March."),
        ])
        try meeting("2026-12-08_1735", start: "2026-12-08T22:35:48.149Z", duration: 205.5, status: "done",
                    json: file.jsonData(), markdown: file.markdown(title: "Planning call"))
        try meeting("2026-12-07_0900", start: "2026-12-07T14:00:00.000Z", duration: 3725, status: "pending")
        let older = MeetingTranscriptFile(model: model, transcribedAt: Date(), segments: [
            TranscriptSegment(start: 1, end: 2, channel: .me, text: "roadmap? not today."),
        ])
        try meeting("2026-12-01_1000", start: "2026-12-01T15:00:00Z", duration: 60, status: "done",
                    json: older.jsonData(), markdown: older.markdown(title: "Older"))
        try meeting("inflight/2026-12-09_1200", start: "2026-12-09T17:00:00.000Z", duration: nil, status: nil)
        let broken = root.appendingPathComponent("meetings/garbage", isDirectory: true)
        try FileManager.default.createDirectory(at: broken, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: broken.appendingPathComponent("meta.json"))
    }

    private func meeting(_ id: String, start: String, duration: Double?, status: String?,
                         json: Data? = nil, markdown: String? = nil) throws {
        let folder = root.appendingPathComponent("meetings/\(id)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var meta: [String: Any] = [
            "schema_version": 1, "id": (id as NSString).lastPathComponent, "start": start,
            "app_version": "dev", "channels": ["me", "them"],
        ]
        if let duration { meta["duration_s"] = duration }
        if let status { meta["transcript_status"] = status }
        try JSONSerialization.data(withJSONObject: meta).write(to: folder.appendingPathComponent("meta.json"))
        try Data(count: 64).write(to: folder.appendingPathComponent("audio.wav"))
        if let json { try json.write(to: folder.appendingPathComponent("transcript.json")) }
        if let markdown { try Data(markdown.utf8).write(to: folder.appendingPathComponent("transcript.md")) }
    }

    // MARK: - list / show / search

    func testListIsNewestFirstAndSkipsInflightAndBrokenFolders() {
        let meetings = reader.list()
        XCTAssertEqual(meetings.map(\.id), ["2026-12-08_1735", "2026-12-07_0900", "2026-12-01_1000"])
        XCTAssertEqual(meetings[0].title, "Planning call")
        XCTAssertEqual(meetings[0].transcriptStatus, "done")
        XCTAssertEqual(meetings[0].durationSeconds, 205.5)
        XCTAssertTrue(meetings[0].hasTranscript)
        XCTAssertEqual(meetings[1].transcriptStatus, "pending")
        XCTAssertFalse(meetings[1].hasTranscript)
        XCTAssertTrue(meetings[1].title.hasPrefix("Meeting — "))
        XCTAssertEqual(reader.list(limit: 1).map(\.id), ["2026-12-08_1735"])
    }

    func testListOfMissingFolderIsEmpty() {
        XCTAssertEqual(MeetingReader(root: root.appendingPathComponent("nope")).list(), [])
    }

    func testListJSONShape() throws {
        let data = try MeetingReader.jsonData(reader.list(limit: 1))
        let first = try XCTUnwrap((try JSONSerialization.jsonObject(with: data) as? [[String: Any]])?.first)
        XCTAssertEqual(first["id"] as? String, "2026-12-08_1735")
        XCTAssertEqual(first["start"] as? String, "2026-12-08T22:35:48.149Z")
        XCTAssertEqual(first["duration_s"] as? Double, 205.5)
        XCTAssertEqual(first["transcript_status"] as? String, "done")
        XCTAssertEqual(first["title"] as? String, "Planning call")
    }

    func testShowReturnsTheFilesAsWritten() throws {
        let md = try reader.markdown(id: "2026-12-08_1735")
        XCTAssertTrue(md.hasPrefix("# Planning call\n"))
        XCTAssertTrue(md.contains("[00:03:12] Them: The roadmap ships in March."))
        let json = try reader.transcriptJSON(id: "2026-12-08_1735")
        let onDisk = try Data(contentsOf: root.appendingPathComponent("meetings/2026-12-08_1735/transcript.json"))
        XCTAssertEqual(json, onDisk)
        XCTAssertEqual(try reader.segments(id: "2026-12-08_1735").map(\.channel), ["them", "me", "them"])
    }

    func testShowErrors() {
        XCTAssertThrowsError(try reader.markdown(id: "2026-12-07_0900")) {
            XCTAssertEqual($0 as? MeetingReader.ReadError, .noTranscript("2026-12-07_0900"))
        }
        XCTAssertThrowsError(try reader.markdown(id: "nope")) {
            XCTAssertEqual($0 as? MeetingReader.ReadError, .noSuchMeeting("nope"))
        }
        for sneaky in ["../meetings/2026-12-08_1735", "..", "inflight", "inflight/2026-12-09_1200", ""] {
            XCTAssertThrowsError(try reader.markdown(id: sneaky), sneaky)
        }
    }

    func testSearchIsCaseInsensitiveAndNewestFirst() {
        let matches = reader.search("ROADMAP")
        XCTAssertEqual(matches.map(\.meetingID), ["2026-12-08_1735", "2026-12-08_1735", "2026-12-01_1000"])
        XCTAssertEqual(matches[0].channel, "me")
        XCTAssertEqual(matches[0].timestamp, "00:00:07")
        XCTAssertEqual(matches[0].line, "[00:00:07] Me: Let's look at the Roadmap first.")
        XCTAssertEqual(matches[1].timestamp, "00:03:12")
        XCTAssertEqual(matches[1].channel, "them")
        XCTAssertEqual(reader.search("roadmap", limit: 1).count, 1)
        XCTAssertEqual(reader.search("   "), [])
        XCTAssertEqual(reader.search("nothing like this"), [])
    }

    func testRootComesFromSensenHome() {
        XCTAssertEqual(MeetingReader.defaultRoot(environment: ["SENSEN_HOME": "/tmp/x"]).path, "/tmp/x")
        XCTAssertTrue(MeetingReader.defaultRoot(environment: [:]).path.hasSuffix("Application Support/Sensen"))
    }

    // MARK: - MCP

    private func send(_ server: MCPServer, _ object: [String: Any]) throws -> [String: Any] {
        let line = try JSONSerialization.data(withJSONObject: object)
        let response = try XCTUnwrap(server.handle(line))
        XCTAssertFalse(response.contains(0x0A), "a stdio message must be one line")
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: response) as? [String: Any])
    }

    private func toolText(_ response: [String: Any]) throws -> (text: String, isError: Bool) {
        let result = try XCTUnwrap(response["result"] as? [String: Any])
        let content = try XCTUnwrap(result["content"] as? [[String: Any]])
        return (try XCTUnwrap(content.first?["text"] as? String), result["isError"] as? Bool ?? false)
    }

    func testInitializeNegotiatesTheProtocolVersion() throws {
        let server = MCPServer(reader: reader)
        let r = try send(server, ["jsonrpc": "2.0", "id": 1, "method": "initialize",
                                  "params": ["protocolVersion": "2025-06-18", "capabilities": [:],
                                             "clientInfo": ["name": "test", "version": "1"]]])
        XCTAssertEqual(r["id"] as? Int, 1)
        let result = try XCTUnwrap(r["result"] as? [String: Any])
        XCTAssertEqual(result["protocolVersion"] as? String, "2025-06-18")
        XCTAssertNotNil((result["capabilities"] as? [String: Any])?["tools"])
        XCTAssertEqual((result["serverInfo"] as? [String: Any])?["name"] as? String, "sensen")

        let future = try send(server, ["jsonrpc": "2.0", "id": "a", "method": "initialize",
                                       "params": ["protocolVersion": "2099-01-01"]])
        XCTAssertEqual(future["id"] as? String, "a")
        XCTAssertEqual((future["result"] as? [String: Any])?["protocolVersion"] as? String,
                       MCPServer.supportedProtocolVersions[0])
    }

    func testNotificationsGetNoReplyAndErrorsAreJSONRPC() throws {
        let server = MCPServer(reader: reader)
        XCTAssertNil(server.handle(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8)))
        XCTAssertNil(server.handle(Data("  ".utf8)))
        let parse = try XCTUnwrap(server.handle(Data("{nope".utf8)))
        XCTAssertTrue(String(decoding: parse, as: UTF8.self).contains("-32700"))
        let unknown = try send(server, ["jsonrpc": "2.0", "id": 2, "method": "resources/list"])
        XCTAssertEqual((unknown["error"] as? [String: Any])?["code"] as? Int, -32601)
        let badTool = try send(server, ["jsonrpc": "2.0", "id": 3, "method": "tools/call",
                                        "params": ["name": "delete_meeting", "arguments": [:]]])
        XCTAssertEqual((badTool["error"] as? [String: Any])?["code"] as? Int, -32602)
        let ping = try send(server, ["jsonrpc": "2.0", "id": 4, "method": "ping"])
        XCTAssertNotNil(ping["result"])
    }

    func testToolsListHasThreeReadOnlyToolsWithSchemas() throws {
        let r = try send(MCPServer(reader: reader), ["jsonrpc": "2.0", "id": 1, "method": "tools/list"])
        let tools = try XCTUnwrap((r["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        XCTAssertEqual(Set(tools.compactMap { $0["name"] as? String }),
                       ["list_meetings", "get_transcript", "search_transcripts"])
        for tool in tools {
            let schema = try XCTUnwrap(tool["inputSchema"] as? [String: Any])
            XCTAssertEqual(schema["type"] as? String, "object")
            XCTAssertEqual((tool["annotations"] as? [String: Any])?["readOnlyHint"] as? Bool, true)
        }
    }

    func testToolCalls() throws {
        let server = MCPServer(reader: reader)
        func call(_ name: String, _ args: [String: Any]) throws -> (text: String, isError: Bool) {
            try toolText(send(server, ["jsonrpc": "2.0", "id": 9, "method": "tools/call",
                                       "params": ["name": name, "arguments": args]]))
        }
        let list = try call("list_meetings", ["limit": 2])
        XCTAssertFalse(list.isError)
        let listed = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(list.text.utf8)) as? [[String: Any]])
        XCTAssertEqual(listed.compactMap { $0["id"] as? String }, ["2026-12-08_1735", "2026-12-07_0900"])

        let md = try call("get_transcript", ["id": "2026-12-08_1735"])
        XCTAssertTrue(md.text.contains("[00:00:03] Them: Good morning everyone."))
        let json = try call("get_transcript", ["id": "2026-12-08_1735", "format": "json"])
        XCTAssertTrue(json.text.contains("\"schema_version\""))

        let found = try call("search_transcripts", ["query": "march"])
        let matches = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(found.text.utf8)) as? [[String: Any]])
        XCTAssertEqual(matches.first?["meeting_id"] as? String, "2026-12-08_1735")
        XCTAssertEqual(matches.first?["channel"] as? String, "them")

        XCTAssertTrue(try call("get_transcript", ["id": "../etc"]).isError)
        XCTAssertTrue(try call("get_transcript", [:]).isError)
        XCTAssertTrue(try call("list_meetings", ["limit": 0]).isError)
        XCTAssertTrue(try call("list_meetings", ["limit": true]).isError)
        XCTAssertTrue(try call("search_transcripts", ["query": ""]).isError)
    }

    /// The whole session over a real pipe, as Claude Code drives it.
    func testRoundTripThroughAPipe() throws {
        let toServer = Pipe(), fromServer = Pipe()
        let server = MCPServer(reader: reader)
        let done = expectation(description: "server exits at EOF")
        Thread.detachNewThread {
            server.run(input: toServer.fileHandleForReading, output: fromServer.fileHandleForWriting)
            try? fromServer.fileHandleForWriting.close()
            done.fulfill()
        }
        let requests = [
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"t","version":"1"}}}"#,
            #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
            #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#,
            #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"get_transcript","arguments":{"id":"2026-12-08_1735"}}}"#,
        ]
        // Split the last request across two writes to exercise line buffering.
        let all = Data((requests.joined(separator: "\n") + "\n").utf8)
        toServer.fileHandleForWriting.write(all.prefix(all.count - 20))
        toServer.fileHandleForWriting.write(all.suffix(20))
        try toServer.fileHandleForWriting.close()
        wait(for: [done], timeout: 10)

        let output = fromServer.fileHandleForReading.readDataToEndOfFile()
        let lines = output.split(separator: 0x0A)
        XCTAssertEqual(lines.count, 3, "one reply per request, none for the notification")
        let replies = try lines.map { try XCTUnwrap(try JSONSerialization.jsonObject(with: Data($0)) as? [String: Any]) }
        XCTAssertEqual(replies.compactMap { $0["id"] as? Int }, [1, 2, 3])
        XCTAssertTrue(try toolText(replies[2]).text.contains("Planning call"))
    }

    // MARK: - Read-only

    /// Running every command and tool leaves the folder exactly as it was.
    func testReadingChangesNothingOnDisk() throws {
        let before = try snapshot()
        let server = MCPServer(reader: reader)
        _ = reader.list()
        _ = try? reader.markdown(id: "2026-12-08_1735")
        _ = try? reader.transcriptJSON(id: "2026-12-07_0900")
        _ = reader.search("roadmap")
        for (name, args) in [("list_meetings", [String: Any]()), ("get_transcript", ["id": "2026-12-08_1735"]),
                             ("search_transcripts", ["query": "good"])] {
            _ = server.call(name, arguments: args)
        }
        XCTAssertEqual(try snapshot(), before)
    }

    private func snapshot() throws -> [String: String] {
        var out: [String: String] = [:]
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey, .isDirectoryKey]
        let e = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys))
        for case let url as URL in e {
            let v = try url.resourceValues(forKeys: Set(keys))
            out[url.path] = "\(v.fileSize ?? -1) \(v.contentModificationDate?.timeIntervalSince1970 ?? 0)"
        }
        return out
    }

    /// No source of the reader or its tool uses an API that writes, moves,
    /// deletes, records or opens a socket. (Writing to stdout/stderr through
    /// FileHandle.write is the only output, and the scan allows it.)
    func testReaderSourcesUseNoWritingAPIs() throws {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let banned = [
            "write(to", "writeToFile", "forWritingAtPath", "forWritingTo", "forUpdating", "createFile",
            "createDirectory", "removeItem", "moveItem", "copyItem", "trashItem", "replaceItem", "linkItem",
            "createSymbolicLink", "setAttributes", "setResourceValue", "fopen", "open(", "unlink", "rename(",
            "mkdir", "truncate", "AppPaths", "MeetingStore", "WavWriter", "AVAudio", "AudioRecorder",
            "URLSession", "NWConnection", "NWListener", "socket", "bind(", "CFSocket", "Process(", "posix_spawn",
            "UserDefaults",
        ]
        var scanned = 0
        for dir in ["Sources/Reader", "Sources/SensenTool"] {
            let folder = repo.appendingPathComponent(dir)
            let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "swift" }
            for file in files {
                scanned += 1
                let code = try String(contentsOf: file, encoding: .utf8)
                    .split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
                    .joined(separator: "\n")
                for word in banned {
                    XCTAssertFalse(code.contains(word), "\(file.lastPathComponent) uses \(word)")
                }
            }
        }
        XCTAssertGreaterThanOrEqual(scanned, 3)
    }
}
