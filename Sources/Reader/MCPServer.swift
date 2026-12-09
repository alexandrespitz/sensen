import Foundation

/// A small stdio MCP server (JSON-RPC 2.0, one message per line) over
/// MeetingReader. Every tool is read-only, and it never opens a socket: the
/// only transport is the stdin/stdout pipe of the process that started it.
///
/// `handle(_:)` is pure (one line in, at most one line out), so tests drive it
/// directly or through a pipe.
struct MCPServer {

    static let serverName = "sensen"
    /// Newest first. If a client asks for one of these we answer with it,
    /// otherwise we offer the newest and let the client decide.
    static let supportedProtocolVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]

    let reader: MeetingReader
    var version: String = "dev"

    // MARK: - Transport

    /// Reads newline-delimited requests until the input closes, writing each
    /// response as one line. stdin/stdout by default; tests pass a pipe.
    func run(input: FileHandle = .standardInput, output: FileHandle = .standardOutput) {
        var buffer = Data()
        while true {
            let chunk = input.availableData
            if chunk.isEmpty { break }  // EOF
            buffer.append(chunk)
            while let newline = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<newline]
                buffer = Data(buffer[buffer.index(after: newline)...])
                if let response = handle(Data(line)) { output.write(response + Data("\n".utf8)) }
            }
        }
        if let response = handle(buffer) { output.write(response + Data("\n".utf8)) }
    }

    // MARK: - JSON-RPC

    /// Handles one message. Returns nil for notifications and empty lines.
    func handle(_ line: Data) -> Data? {
        if line.allSatisfy({ $0 == 0x20 || $0 == 0x09 || $0 == 0x0D }) { return nil }
        guard let object = try? JSONSerialization.jsonObject(with: line) else {
            return Self.error(id: NSNull(), code: -32700, message: "Parse error")
        }
        guard let message = object as? [String: Any],
              message["jsonrpc"] as? String == "2.0",
              let method = message["method"] as? String
        else {
            // A response sent to us, or garbage: answer only if it carries an id.
            if let message = object as? [String: Any], message["method"] == nil { return nil }
            return Self.error(id: (object as? [String: Any])?["id"] ?? NSNull(), code: -32600, message: "Invalid Request")
        }
        guard let id = message["id"], !(id is NSNull) else { return nil }  // a notification
        let params = message["params"] as? [String: Any] ?? [:]

        switch method {
        case "initialize":
            return Self.result(id: id, initialize(params))
        case "ping":
            return Self.result(id: id, [String: Any]())
        case "tools/list":
            return Self.result(id: id, ["tools": Self.tools])
        case "tools/call":
            guard let name = params["name"] as? String, Self.toolNames.contains(name) else {
                return Self.error(id: id, code: -32602, message: "Unknown tool: \(params["name"] ?? "none")")
            }
            return Self.result(id: id, call(name, arguments: params["arguments"] as? [String: Any] ?? [:]))
        default:
            return Self.error(id: id, code: -32601, message: "Method not found: \(method)")
        }
    }

    private func initialize(_ params: [String: Any]) -> [String: Any] {
        let asked = params["protocolVersion"] as? String
        let chosen = asked.flatMap { Self.supportedProtocolVersions.contains($0) ? $0 : nil }
            ?? Self.supportedProtocolVersions[0]
        return [
            "protocolVersion": chosen,
            "capabilities": ["tools": ["listChanged": false]],
            "serverInfo": ["name": Self.serverName, "title": "Sensen meetings", "version": version],
            "instructions": "Read-only access to meetings recorded and transcribed on this Mac by Sensen. "
                + "Use list_meetings to find a meeting id, get_transcript to read it, "
                + "search_transcripts to find where something was said.",
        ]
    }

    // MARK: - Tools

    static let toolNames: Set<String> = ["list_meetings", "get_transcript", "search_transcripts"]

    private static let readOnly: [String: Any] = [
        "readOnlyHint": true, "destructiveHint": false, "idempotentHint": true, "openWorldHint": false,
    ]

    static let tools: [[String: Any]] = [
        [
            "name": "list_meetings",
            "title": "List meetings",
            "description": "Lists meetings recorded by Sensen on this Mac, newest first, with id, start time "
                + "(ISO 8601), duration in seconds, title and transcript_status (pending, done, failed or none).",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "limit": ["type": "integer", "minimum": 1, "description": "Most meetings to return. Default 20."],
                ],
                "additionalProperties": false,
            ],
            "annotations": readOnly,
        ],
        [
            "name": "get_transcript",
            "title": "Get a meeting transcript",
            "description": "Returns one meeting's transcript. Markdown has one line per segment like "
                + "\"[00:03:12] Me: …\". Me is the Mac's user. Other people are labelled by name when "
                + "the user has named their voice, else \"Speaker 2\" and so on, else Them. "
                + "JSON is transcript.json: segments with start_s, end_s, channel, speaker (name or null), "
                + "cluster and text.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "id": ["type": "string", "description": "Meeting id from list_meetings, e.g. 2026-12-08_1735."],
                    "format": ["type": "string", "enum": ["markdown", "json"], "description": "Default markdown."],
                ],
                "required": ["id"],
                "additionalProperties": false,
            ],
            "annotations": readOnly,
        ],
        [
            "name": "search_transcripts",
            "title": "Search transcripts",
            "description": "Case-insensitive text search across all meeting transcripts. Returns matches with "
                + "meeting_id, timestamp, start_s, channel and the matching line, newest meeting first.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "query": ["type": "string", "minLength": 1, "description": "Text to look for."],
                    "limit": ["type": "integer", "minimum": 1, "description": "Most matches to return. Default 50."],
                ],
                "required": ["query"],
                "additionalProperties": false,
            ],
            "annotations": readOnly,
        ],
    ]

    /// Runs a tool. Problems with the arguments or the data come back as a
    /// result with isError, as MCP asks, so the model can see and fix them.
    func call(_ name: String, arguments: [String: Any]) -> [String: Any] {
        do {
            switch name {
            case "list_meetings":
                let limit = try Self.positiveInt(arguments["limit"], name: "limit") ?? 20
                return try Self.text(MeetingReader.jsonData(reader.list(limit: limit)))
            case "get_transcript":
                guard let id = arguments["id"] as? String else { throw ToolError("id is required") }
                switch arguments["format"] as? String ?? "markdown" {
                case "markdown": return Self.text(try reader.markdown(id: id))
                case "json": return try Self.text(reader.transcriptJSON(id: id))
                default: throw ToolError("format must be markdown or json")
                }
            case "search_transcripts":
                guard let query = arguments["query"] as? String,
                      !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                else { throw ToolError("query is required") }
                let limit = try Self.positiveInt(arguments["limit"], name: "limit") ?? 50
                return try Self.text(MeetingReader.jsonData(reader.search(query, limit: limit)))
            default:
                throw ToolError("Unknown tool \(name)")
            }
        } catch {
            return ["content": [["type": "text", "text": "\(error)"]], "isError": true]
        }
    }

    struct ToolError: Error, CustomStringConvertible {
        var description: String
        init(_ description: String) { self.description = description }
    }

    private static func positiveInt(_ value: Any?, name: String) throws -> Int? {
        guard let value, !(value is NSNull) else { return nil }
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue == number.doubleValue.rounded(), number.intValue >= 1
        else { throw ToolError("\(name) must be a positive integer") }
        return number.intValue
    }

    private static func text(_ string: String) -> [String: Any] {
        ["content": [["type": "text", "text": string]], "isError": false]
    }

    private static func text(_ data: Data) throws -> [String: Any] {
        text(String(decoding: data, as: UTF8.self))
    }

    // MARK: - Encoding

    static func result(id: Any, _ result: [String: Any]) -> Data {
        encode(["jsonrpc": "2.0", "id": id, "result": result])
    }

    static func error(id: Any, code: Int, message: String) -> Data {
        encode(["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]])
    }

    /// Single-line JSON: stdio transport messages must not contain newlines.
    private static func encode(_ object: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]))
            ?? Data(#"{"jsonrpc":"2.0","id":null,"error":{"code":-32603,"message":"Internal error"}}"#.utf8)
    }
}
