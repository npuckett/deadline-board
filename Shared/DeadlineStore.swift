import Foundation
import Observation
import WidgetKit

/// Loads and saves `deadlines.json` in the App Group container.
///
/// The app holds an observable instance. The widget, which runs briefly and
/// exits, uses the static `load(from:)` instead of instantiating the class.
@Observable
final class DeadlineStore {
    /// Set by the host app at launch; called after any in-process save so the
    /// app can refresh its own instance and reschedule notifications — e.g.
    /// when AddDeadlineIntent saves through a separate store instance. Never
    /// set in the widget process.
    static var onSave: (() -> Void)?

    /// Distributed notification posted by the MCP server process after it
    /// writes, so the running app reloads. Carries no userInfo, which the
    /// sandbox would reject.
    static let changedExternally = Notification.Name("com.puckett.Deadlines.storeChanged")

    private(set) var deadlines: [Deadline]

    private let fileURL: URL
    private let reloadsWidgets: Bool

    /// - Parameters:
    ///   - fileURL: override in tests to avoid the App Group container.
    ///   - reloadsWidgets: false in tests so saving doesn't touch WidgetCenter.
    init(fileURL: URL = AppGroup.storeURL, reloadsWidgets: Bool = true) {
        self.fileURL = fileURL
        self.reloadsWidgets = reloadsWidgets
        self.deadlines = Self.load(from: fileURL)
    }

    /// Not-done deadlines that haven't passed yet, sorted by due date
    /// ascending. Passed deadlines disappear from upcoming automatically
    /// (per user preference, overriding the plan's overdue-stays behavior);
    /// they remain in `deadlines` and the editor's All filter.
    var upcoming: [Deadline] {
        Self.upcoming(in: deadlines)
    }

    /// Deadlines whose due date has passed, most recent first.
    var past: [Deadline] {
        deadlines.filter { $0.due <= Date() }.sorted { $0.due > $1.due }
    }

    func add(_ deadline: Deadline) {
        mutateOrLog { $0.append(deadline) }
    }

    func update(_ deadline: Deadline) {
        mutateOrLog { deadlines in
            guard let index = deadlines.firstIndex(where: { $0.id == deadline.id }) else { return }
            deadlines[index] = deadline
        }
    }

    func remove(id: UUID) {
        mutateOrLog { $0.removeAll { $0.id == id } }
    }

    /// Applies a change to the list on disk, not to this instance's possibly
    /// stale copy: the app and the MCP server are separate processes writing
    /// the same file. Throws, leaving the file untouched, if the existing file
    /// can't be read or decoded, so a bad file is never replaced by an empty
    /// or partial list.
    func mutate(_ change: (inout [Deadline]) throws -> Void) throws {
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try withFileLock {
            var updated = try Self.read(from: fileURL)
            try change(&updated)
            try Self.encoder.encode(updated).write(to: fileURL, options: .atomic)
            deadlines = updated
        }
        if reloadsWidgets {
            WidgetCenter.shared.reloadAllTimelines()
            Self.onSave?()
        }
    }

    private func mutateOrLog(_ change: (inout [Deadline]) -> Void) {
        do {
            try mutate(change)
        } catch {
            NSLog("Failed to save deadlines: %@", String(describing: error))
        }
    }

    /// Holds an advisory lock shared by every process that writes the store.
    /// It is a separate file because atomic writes replace deadlines.json.
    private func withFileLock(_ body: () throws -> Void) throws {
        let descriptor = open(fileURL.path + ".lock", O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { close(descriptor) }   // closing releases the lock
        while flock(descriptor, LOCK_EX) != 0 {
            guard errno == EINTR else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        }
        try body()
    }

    func deadline(id: UUID) -> Deadline? {
        deadlines.first { $0.id == id }
    }

    /// Re-reads the file, picking up writes made by other store instances,
    /// in this process (e.g. an App Intent) or another (the MCP server).
    func reload() {
        deadlines = Self.load(from: fileURL)
    }

    /// The list currently on disk, or an error if it can't be read.
    func current() throws -> [Deadline] {
        try Self.read(from: fileURL)
    }

    /// Lenient load for display: an unreadable file shows as empty.
    static func load(from url: URL = AppGroup.storeURL) -> [Deadline] {
        do {
            return try read(from: url)
        } catch {
            NSLog("Failed to load deadlines: %@", String(describing: error))
            return []
        }
    }

    /// A missing file is an empty list; anything else unreadable throws.
    private static func read(from url: URL) throws -> [Deadline] {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile {
            return []
        }
        return try decoder.decode([Deadline].self, from: data)
    }

    /// Same filtering and sorting as `upcoming`, for use with a static load.
    static func upcoming(in deadlines: [Deadline], asOf now: Date = Date()) -> [Deadline] {
        deadlines.filter { !$0.isDone && $0.due > now }.sorted { $0.due < $1.due }
    }

    // ISO 8601 dates keep the JSON file human-readable. Note this truncates
    // sub-second precision, which is irrelevant for deadlines.
    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()

    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}
