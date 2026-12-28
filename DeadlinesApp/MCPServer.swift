import Foundation

/// A small Model Context Protocol server: newline-delimited JSON-RPC over
/// stdin/stdout, with tools to list, add, update, and delete deadlines.
/// Nothing but JSON-RPC may be written to stdout; diagnostics go to stderr.
final class MCPServer {
    private struct ToolError: Error {
        let message: String
        init(_ message: String) { self.message = message }
    }

    private static let latestProtocol = "2025-06-18"
    private static let supportedProtocols = ["2024-11-05", latestProtocol]

    /// The offsets the app's own form offers, keyed as "14d", "12h", ...
    private static let reminderOffsets: [(name: String, seconds: TimeInterval)] =
        Deadline.Offset.all.map { (reminderName($0), $0) }

    private let store: DeadlineStore
    private let timeZone: TimeZone
    private let now: () -> Date
    private let defaultOffsets: () -> [TimeInterval]
    private let didChange: () -> Void

    /// - Parameter didChange: called after each successful write.
    init(
        store: DeadlineStore,
        timeZone: TimeZone = .current,
        now: @escaping () -> Date = Date.init,
        defaultOffsets: @escaping () -> [TimeInterval] = Deadline.Offset.loadDefaults,
        didChange: @escaping () -> Void
    ) {
        self.store = store
        self.timeZone = timeZone
        self.now = now
        self.defaultOffsets = defaultOffsets
        self.didChange = didChange
    }

    /// Serves requests until stdin closes.
    func run() {
        while let line = readLine() {
            guard !line.allSatisfy(\.isWhitespace), let reply = handle(line: line) else { continue }
            FileHandle.standardOutput.write(Data((reply + "\n").utf8))
        }
    }

    // MARK: JSON-RPC

    /// Handles one message. Returns nil when no reply is due (notifications).
    func handle(line: String) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: Data(line.utf8), options: .fragmentsAllowed) else {
            return Self.error(id: NSNull(), code: -32700, message: "Parse error")
        }
        guard let request = json as? [String: Any] else {
            return Self.error(id: NSNull(), code: -32600, message: "Invalid request")
        }
        guard let method = request["method"] as? String else {
            // A reply to a request we never send needs no answer.
            if request["result"] != nil || request["error"] != nil { return nil }
            return Self.error(id: request["id"] ?? NSNull(), code: -32600, message: "Invalid request")
        }
        guard let id = request["id"] else { return nil }
        let params = request["params"] as? [String: Any] ?? [:]

        switch method {
        case "initialize":
            let requested = params["protocolVersion"] as? String ?? ""
            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            return Self.result(id: id, [
                "protocolVersion": Self.supportedProtocols.contains(requested) ? requested : Self.latestProtocol,
                "capabilities": ["tools": [String: Any]()],
                "serverInfo": ["name": "deadlines", "version": version ?? "0"],
            ])
        case "ping":
            return Self.result(id: id, [:])
        case "tools/list":
            return Self.result(id: id, ["tools": Self.tools])
        case "tools/call":
            guard let name = params["name"] as? String, let tool = handler(for: name) else {
                return Self.error(id: id, code: -32602, message: "Unknown tool")
            }
            return Self.result(id: id, call(name: name, tool, arguments: params["arguments"]))
        default:
            return Self.error(id: id, code: -32601, message: "Method not found: \(method)")
        }
    }

    private static func result(id: Any, _ result: [String: Any]) -> String {
        serialize(["jsonrpc": "2.0", "id": id, "result": result])
    }

    private static func error(id: Any, code: Int, message: String) -> String {
        serialize(["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]])
    }

    private static func serialize(_ object: Any, pretty: Bool = false) -> String {
        var options: JSONSerialization.WritingOptions = [.sortedKeys, .withoutEscapingSlashes]
        if pretty { options.insert(.prettyPrinted) }
        // Only ever given values built here or parsed from JSON.
        return String(decoding: try! JSONSerialization.data(withJSONObject: object, options: options), as: UTF8.self)
    }

    // MARK: Tools

    private typealias Handler = ([String: Any]) throws -> Any

    private func handler(for name: String) -> Handler? {
        switch name {
        case "list_deadlines": list
        case "add_deadline": add
        case "update_deadline": update
        case "delete_deadline": delete
        default: nil
        }
    }

    /// Tool failures are results with `isError`, so the model can read them.
    private func call(name: String, _ tool: Handler, arguments: Any?) -> [String: Any] {
        do {
            guard let arguments = (arguments ?? [String: Any]()) as? [String: Any] else {
                throw ToolError("arguments must be an object.")
            }
            let known = Self.argumentNames(of: name)
            if let unknown = arguments.keys.sorted().first(where: { !known.contains($0) }) {
                throw ToolError("Unknown argument \"\(unknown)\". \(name) takes: \(known.sorted().joined(separator: ", ")).")
            }
            let text = Self.serialize(try tool(arguments), pretty: true)
            return ["content": [["type": "text", "text": text]], "isError": false]
        } catch {
            let message = (error as? ToolError)?.message
                ?? "The deadlines file could not be read or written, so nothing was changed: \(error)"
            return ["content": [["type": "text", "text": message]], "isError": true]
        }
    }

    private func list(_ arguments: [String: Any]) throws -> Any {
        var includePast = false
        if let value = arguments["include_past"] {
            guard let flag = value as? Bool else { throw ToolError("include_past must be true or false.") }
            includePast = flag
        }
        let all = try store.current()
        let shown = includePast
            ? all.sorted { $0.due < $1.due }
            : DeadlineStore.upcoming(in: all, asOf: now())
        return ["deadlines": shown.map(describe)]
    }

    private func add(_ arguments: [String: Any]) throws -> Any {
        let deadline = Deadline(
            title: try title(arguments["title"]),
            due: try due(arguments["due"]),
            url: try link(arguments["link"]),
            notifyOffsets: try arguments["reminders"].map(reminders) ?? defaultOffsets()
        )
        try store.mutate { $0.append(deadline) }
        didChange()
        return ["added": describe(deadline)]
    }

    private func update(_ arguments: [String: Any]) throws -> Any {
        let id = try identifier(arguments["id"])
        guard arguments.count > 1 else {
            throw ToolError("Nothing to update. Give at least one of title, due, link, reminders.")
        }
        // Validate everything before touching the store.
        let newTitle = try arguments["title"].map(title)
        let newDue = try arguments["due"].map(due)
        let newLink = try arguments["link"].map(link)   // .some(nil) clears it
        let newReminders = try arguments["reminders"].map(reminders)

        var updated: Deadline?
        try store.mutate { deadlines in
            guard let index = deadlines.firstIndex(where: { $0.id == id }) else { throw Self.notFound(id) }
            if let newTitle { deadlines[index].title = newTitle }
            if let newDue { deadlines[index].due = newDue }
            if let newLink { deadlines[index].url = newLink }
            if let newReminders { deadlines[index].notifyOffsets = newReminders }
            updated = deadlines[index]
        }
        didChange()
        return ["updated": updated.map(describe) ?? [:]]
    }

    private func delete(_ arguments: [String: Any]) throws -> Any {
        let id = try identifier(arguments["id"])
        var deleted: Deadline?
        try store.mutate { deadlines in
            guard let index = deadlines.firstIndex(where: { $0.id == id }) else { throw Self.notFound(id) }
            deleted = deadlines.remove(at: index)
        }
        didChange()
        return ["deleted": deleted.map(describe) ?? [:]]
    }

    private static func notFound(_ id: UUID) -> ToolError {
        ToolError("No deadline has id \(id.uuidString). Use list_deadlines to find ids.")
    }

    private func describe(_ deadline: Deadline) -> [String: Any] {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = timeZone
        return [
            "id": deadline.id.uuidString,
            "title": deadline.title,
            "due": formatter.string(from: deadline.due),
            "link": deadline.url?.absoluteString ?? NSNull(),
            "reminders": deadline.notifyOffsets.map(Self.reminderName),
            "remaining": Countdown.label(from: now(), to: deadline.due),
        ]
    }

    // MARK: Argument parsing

    private func identifier(_ value: Any?) throws -> UUID {
        guard let text = value as? String, let id = UUID(uuidString: text) else {
            throw ToolError("id must be a deadline id from list_deadlines.")
        }
        return id
    }

    private func title(_ value: Any?) throws -> String {
        let title = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !title.isEmpty else { throw ToolError("title must be a non-empty string.") }
        return title
    }

    private func due(_ value: Any?) throws -> Date {
        let pattern = #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}(:\d{2})?(Z|[+-]\d{2}:\d{2})?$"#
        guard let text = value as? String, text.range(of: pattern, options: .regularExpression) != nil else {
            throw ToolError("due must be an ISO 8601 date and time, such as 2027-01-08T17:00 (this Mac's local time) or 2027-01-08T17:00:00-05:00.")
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.isLenient = false
        for format in ["yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd'T'HH:mmXXXXX", "yyyy-MM-dd'T'HH:mm:ssXXXXX"] {
            formatter.dateFormat = format
            guard let date = formatter.date(from: text) else { continue }
            // A passed deadline would never show in the widget.
            guard date > now() else { throw ToolError("due \(text) is already in the past.") }
            return date
        }
        throw ToolError("due \(text) is not a real date and time.")
    }

    /// Null or an empty string means no link. Same rule as the app's form.
    private func link(_ value: Any?) throws -> URL? {
        guard let value, !(value is NSNull) else { return nil }
        let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if text == "" { return nil }
        guard let text, let url = URL(string: text),
              ["http", "https"].contains(url.scheme?.lowercased()),
              url.host()?.isEmpty == false
        else {
            throw ToolError("link must be a full http(s) URL.")
        }
        return url
    }

    private func reminders(_ value: Any) throws -> [TimeInterval] {
        let names = Self.reminderOffsets.map(\.name)
        guard let requested = value as? [String], requested.allSatisfy(names.contains) else {
            throw ToolError("reminders must be a list drawn from: \(names.joined(separator: ", ")).")
        }
        return Self.reminderOffsets.filter { requested.contains($0.name) }.map(\.seconds)
    }

    private static func reminderName(_ offset: TimeInterval) -> String {
        let hours = Int(offset / 3600)
        return hours % 24 == 0 ? "\(hours / 24)d" : "\(hours)h"
    }

    // MARK: Schemas

    private static func argumentNames(of tool: String) -> [String] {
        let schema = tools.first { $0["name"] as? String == tool }?["inputSchema"] as? [String: Any]
        return (schema?["properties"] as? [String: Any]).map { Array($0.keys) } ?? []
    }

    private static let tools: [[String: Any]] = {
        let id: [String: Any] = ["type": "string", "description": "Deadline id from list_deadlines."]
        let title: [String: Any] = ["type": "string", "description": "Short title shown in the widget."]
        let due: [String: Any] = [
            "type": "string",
            "description": "ISO 8601 date and time, e.g. 2027-01-08T17:00. Without an offset it is this Mac's local time. Must be in the future.",
        ]
        let reminders: [String: Any] = [
            "type": "array",
            "items": ["type": "string", "enum": reminderOffsets.map(\.name)],
        ]
        func described(_ schema: [String: Any], _ text: String) -> [String: Any] {
            schema.merging(["description": text]) { $1 }
        }
        func tool(
            _ name: String, _ description: String, _ properties: [String: Any],
            required: [String] = [], readOnly: Bool = false, destructive: Bool = false
        ) -> [String: Any] {
            [
                "name": name,
                "description": description,
                "inputSchema": [
                    "type": "object", "properties": properties,
                    "required": required, "additionalProperties": false,
                ] as [String: Any],
                "annotations": [
                    "readOnlyHint": readOnly, "destructiveHint": destructive, "openWorldHint": false,
                ],
            ]
        }
        return [
            tool("list_deadlines", "List the deadlines in the Deadlines widget, soonest first.", [
                "include_past": ["type": "boolean", "description": "Also list deadlines that have passed. Default false."],
            ], readOnly: true),
            tool("add_deadline", "Add a deadline to the Deadlines widget.", [
                "title": title,
                "due": due,
                "link": ["type": "string", "description": "Optional http(s) URL opened by clicking the widget row."],
                "reminders": described(reminders, "How long before due to send reminders. Omit for the user's defaults; [] for none."),
            ], required: ["title", "due"]),
            tool("update_deadline", "Change a deadline. Fields left out keep their value.", [
                "id": id,
                "title": title,
                "due": due,
                "link": ["type": ["string", "null"], "description": "http(s) URL; null or empty removes the link."],
                "reminders": described(reminders, "Replaces all reminders; [] removes them."),
            ], required: ["id"], destructive: true),
            tool("delete_deadline", "Permanently delete a deadline.", ["id": id], required: ["id"], destructive: true),
        ]
    }()
}
