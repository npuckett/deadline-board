import XCTest
@testable import Deadlines

final class MCPServerTests: XCTestCase {
    private var fileURL: URL!
    private var changes = 0
    private let toronto = TimeZone(identifier: "America/Toronto")!
    // 2026-12-28T12:00:00Z
    private let now = Date(timeIntervalSince1970: 1_798_459_200)

    override func setUp() {
        super.setUp()
        changes = 0
        fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("MCPServerTests-\(UUID().uuidString)")
            .appendingPathComponent("deadlines.json")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        super.tearDown()
    }

    private func makeStore() -> DeadlineStore {
        DeadlineStore(fileURL: fileURL, reloadsWidgets: false)
    }

    private func makeServer() -> MCPServer {
        MCPServer(
            store: makeStore(), timeZone: toronto, now: { self.now },
            defaultOffsets: { [Deadline.Offset.oneDay] }, didChange: { self.changes += 1 }
        )
    }

    private func send(_ server: MCPServer, _ message: [String: Any]) throws -> [String: Any]? {
        let line = String(decoding: try JSONSerialization.data(withJSONObject: message), as: UTF8.self)
        guard let reply = server.handle(line: line) else { return nil }
        XCTAssertFalse(reply.contains("\n"), "stdio messages must be single lines")
        return try JSONSerialization.jsonObject(with: Data(reply.utf8)) as? [String: Any]
    }

    @discardableResult
    private func call(
        _ server: MCPServer, _ tool: String, _ arguments: [String: Any] = [:]
    ) throws -> (text: String, isError: Bool) {
        let reply = try send(server, [
            "jsonrpc": "2.0", "id": 1, "method": "tools/call",
            "params": ["name": tool, "arguments": arguments],
        ])
        let result = try XCTUnwrap(reply?["result"] as? [String: Any])
        let content = try XCTUnwrap(result["content"] as? [[String: Any]])
        return (try XCTUnwrap(content.first?["text"] as? String), try XCTUnwrap(result["isError"] as? Bool))
    }

    private func date(_ iso: String) -> Date {
        ISO8601DateFormatter().date(from: iso)!
    }

    // MARK: Protocol

    func testInitializeNegotiatesVersion() throws {
        for (requested, expected) in [("2024-11-05", "2024-11-05"), ("1999-01-01", "2025-06-18")] {
            let reply = try send(makeServer(), [
                "jsonrpc": "2.0", "id": "a", "method": "initialize", "params": ["protocolVersion": requested],
            ])
            XCTAssertEqual(reply?["id"] as? String, "a")
            XCTAssertEqual((reply?["result"] as? [String: Any])?["protocolVersion"] as? String, expected)
        }
    }

    func testNotificationsGetNoReply() throws {
        XCTAssertNil(try send(makeServer(), ["jsonrpc": "2.0", "method": "notifications/initialized"]))
    }

    func testProtocolErrors() throws {
        let server = makeServer()
        XCTAssertTrue(try XCTUnwrap(server.handle(line: "{nope")).contains("-32700"))
        XCTAssertTrue(try XCTUnwrap(server.handle(line: "[]")).contains("-32600"))
        let unknown = try send(server, ["jsonrpc": "2.0", "id": 1, "method": "nope"])
        XCTAssertEqual((unknown?["error"] as? [String: Any])?["code"] as? Int, -32601)
    }

    func testToolsList() throws {
        let reply = try send(makeServer(), ["jsonrpc": "2.0", "id": 1, "method": "tools/list"])
        let tools = try XCTUnwrap((reply?["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        XCTAssertEqual(
            tools.compactMap { $0["name"] as? String },
            ["list_deadlines", "add_deadline", "update_deadline", "delete_deadline"]
        )
    }

    // MARK: Tools

    func testAddUsesLocalTimeWithoutOffset() throws {
        let reply = try call(makeServer(), "add_deadline", [
            "title": " Paper ", "due": "2027-01-08T17:00",
            "link": "https://example.com/a", "reminders": ["2h", "1d"],
        ])
        XCTAssertFalse(reply.isError, reply.text)
        XCTAssertTrue(reply.text.contains("2027-01-08T17:00:00-05:00"), reply.text)

        let saved = try XCTUnwrap(DeadlineStore.load(from: fileURL).first)
        XCTAssertEqual(saved.title, "Paper")
        XCTAssertEqual(saved.due, date("2027-01-08T22:00:00Z"))
        XCTAssertEqual(saved.url?.absoluteString, "https://example.com/a")
        XCTAssertEqual(saved.notifyOffsets, [Deadline.Offset.oneDay, Deadline.Offset.twoHours])
        XCTAssertEqual(changes, 1)
    }

    func testAddHonorsOffsetAndDefaultReminders() throws {
        let server = makeServer()
        try call(server, "add_deadline", ["title": "A", "due": "2027-01-08T17:00:00+01:00"])
        try call(server, "add_deadline", ["title": "B", "due": "2027-01-08T17:00Z", "reminders": [String]()])
        let saved = DeadlineStore.load(from: fileURL)
        XCTAssertEqual(saved.map(\.due), [date("2027-01-08T16:00:00Z"), date("2027-01-08T17:00:00Z")])
        XCTAssertEqual(saved.map(\.notifyOffsets), [[Deadline.Offset.oneDay], []])
    }

    func testRejectsBadInputWithoutWriting() throws {
        let server = makeServer()
        let good = "2027-01-08T17:00"
        let bad: [[String: Any]] = [
            ["title": "x"],
            ["title": "  ", "due": good],
            ["title": "x", "due": "2027-01-08"],
            ["title": "x", "due": "next Friday"],
            ["title": "x", "due": "2027-02-30T17:00"],
            ["title": "x", "due": "2027-01-08T25:00"],
            ["title": "x", "due": "2020-01-08T17:00"],
            ["title": "x", "due": good, "link": "example.com"],
            ["title": "x", "due": good, "link": "file:///etc/hosts"],
            ["title": "x", "due": good, "link": "https://"],
            ["title": "x", "due": good, "reminders": ["5d"]],
            ["title": "x", "due": good, "reminder": ["1d"]],
        ]
        for arguments in bad {
            XCTAssertTrue(try call(server, "add_deadline", arguments).isError, "accepted \(arguments)")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
        XCTAssertEqual(changes, 0)
    }

    func testUpdateChangesOnlyGivenFields() throws {
        let original = Deadline(
            title: "Before", due: date("2027-01-08T22:00:00Z"), url: URL(string: "https://example.com"),
            notifyOffsets: [Deadline.Offset.oneDay], createdAt: date("2026-12-01T00:00:00Z")
        )
        makeStore().add(original)
        let server = makeServer()
        let id = original.id.uuidString

        XCTAssertFalse(try call(server, "update_deadline", ["id": id, "title": "After"]).isError)
        var expected = original
        expected.title = "After"
        XCTAssertEqual(DeadlineStore.load(from: fileURL), [expected])

        XCTAssertFalse(try call(server, "update_deadline", ["id": id, "link": NSNull()]).isError)
        expected.url = nil
        XCTAssertEqual(DeadlineStore.load(from: fileURL), [expected])

        XCTAssertTrue(try call(server, "update_deadline", ["id": id]).isError)
        XCTAssertTrue(try call(server, "update_deadline", ["id": id, "title": "x", "due": "soon"]).isError)
        XCTAssertTrue(try call(server, "update_deadline", ["id": UUID().uuidString, "title": "x"]).isError)
        XCTAssertEqual(DeadlineStore.load(from: fileURL), [expected])
        XCTAssertEqual(changes, 2)
    }

    func testDeleteRemovesOnlyTheMatch() throws {
        let store = makeStore()
        let keep = Deadline(title: "Keep", due: date("2027-01-08T22:00:00Z"), notifyOffsets: [])
        let drop = Deadline(title: "Drop", due: date("2027-01-09T22:00:00Z"), notifyOffsets: [])
        store.add(keep)
        store.add(drop)
        let server = makeServer()
        XCTAssertFalse(try call(server, "delete_deadline", ["id": drop.id.uuidString]).isError)
        XCTAssertTrue(try call(server, "delete_deadline", ["id": drop.id.uuidString]).isError)
        XCTAssertEqual(DeadlineStore.load(from: fileURL).map(\.title), ["Keep"])
    }

    func testListHidesPastUnlessAsked() throws {
        let store = makeStore()
        store.add(Deadline(title: "Gone", due: now.addingTimeInterval(-60), notifyOffsets: []))
        store.add(Deadline(title: "Ahead", due: now.addingTimeInterval(7200), notifyOffsets: []))
        let server = makeServer()
        let upcoming = try call(server, "list_deadlines").text
        XCTAssertTrue(upcoming.contains("Ahead"))
        XCTAssertFalse(upcoming.contains("Gone"))
        XCTAssertTrue(try call(server, "list_deadlines", ["include_past": true]).text.contains("Gone"))
    }

    // MARK: Protecting the file

    func testUndecodableFileIsNeverOverwritten() throws {
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        let damaged = Data("[{\"title\": \"half a rec".utf8)
        try damaged.write(to: fileURL)

        let server = makeServer()
        XCTAssertTrue(try call(server, "list_deadlines").isError)
        XCTAssertTrue(try call(server, "add_deadline", ["title": "x", "due": "2027-01-08T17:00"]).isError)
        XCTAssertTrue(try call(server, "delete_deadline", ["id": UUID().uuidString]).isError)
        // The app's own path must not wipe it either.
        makeStore().add(Deadline(title: "x", due: now, notifyOffsets: []))
        XCTAssertEqual(try Data(contentsOf: fileURL), damaged)
        XCTAssertEqual(changes, 0)
    }

    func testStaleStoreKeepsChangesMadeElsewhere() throws {
        let app = makeStore()   // loaded before the server writes
        try call(makeServer(), "add_deadline", ["title": "From MCP", "due": "2027-01-08T17:00"])
        app.add(Deadline(title: "From app", due: date("2027-01-09T22:00:00Z"), notifyOffsets: []))
        XCTAssertEqual(DeadlineStore.load(from: fileURL).map(\.title), ["From MCP", "From app"])
        XCTAssertEqual(app.deadlines.count, 2)
    }
}
