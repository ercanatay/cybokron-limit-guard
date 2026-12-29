import Foundation
import SQLite3

/// One row of Codex's `threads` table.
public struct ThreadRow: Equatable {
    public var id: String
    public var rolloutPath: URL
    public var cwd: String
    public var originator: String?
    public var updatedAt: Date
    public var archived: Bool
    public var title: String
    /// A thread spawned by another thread's agent (`source` mentions "subagent", as JSON
    /// `{"subagent": …}` or plain text, or `thread_source` does); it shares its parent's Terminal tab and is never typed into.
    /// The parent's own turn ends with the same error, so continuing the parent is enough.
    public var isSubagent: Bool
    /// The chat's short name; nil when unset or when this Codex version has no such column.
    public var name: String?
    /// Who started the thread ("user", "subagent", …); nil when unknown.
    public var threadSource: String?
    public var createdAt: Date?

    public init(
        id: String, rolloutPath: URL, cwd: String, originator: String?, updatedAt: Date, archived: Bool,
        title: String, isSubagent: Bool, name: String? = nil, threadSource: String? = nil, createdAt: Date? = nil
    ) {
        self.id = id
        self.rolloutPath = rolloutPath
        self.cwd = cwd
        self.originator = originator
        self.updatedAt = updatedAt
        self.archived = archived
        self.title = title
        self.isSubagent = isSubagent
        self.name = name
        self.threadSource = threadSource
        self.createdAt = createdAt
    }
}

public enum ThreadIndexError: Error, Equatable {
    case cannotOpen(String)
    case query(String)
}

/// Codex's thread index (`~/.codex/state_<n>.sqlite`), opened read-only for every query. The database
/// is live (WAL mode) while Codex runs, so it is never opened `immutable`.
public struct ThreadIndex {
    public let databaseURL: URL

    public init(databaseURL: URL) {
        self.databaseURL = databaseURL
    }

    /// The `state_<n>.sqlite` with the highest `n` in `directory` (the number is a schema version
    /// that may change), or nil.
    public static func locateDatabase(
        in directory: URL = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".codex", directoryHint: .isDirectory)
    ) -> URL? {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        let numbered = names.compactMap { name -> (Int, String)? in
            guard name.hasPrefix("state_"), name.hasSuffix(".sqlite") else { return nil }
            guard let number = Int(name.dropFirst("state_".count).dropLast(".sqlite".count)) else { return nil }
            return (number, name)
        }
        return numbered.max { $0.0 < $1.0 }.map { directory.appending(path: $0.1) }
    }

    /// Threads updated at or after `updatedSince`, newest first. Columns that only some Codex versions
    /// have (`name`, `thread_source`, `created_at`) are read when present and are nil otherwise.
    public func recentThreads(updatedSince: Date) throws -> [ThreadRow] {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        // Read-only and without SQLITE_OPEN_CREATE: a missing file fails instead of being created.
        guard sqlite3_open_v2(databaseURL.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            throw ThreadIndexError.cannotOpen(db.map { String(cString: sqlite3_errmsg($0)) } ?? "out of memory")
        }
        sqlite3_busy_timeout(db, 2_000)

        let columns = try threadColumns(db)
        func optional(_ column: String) -> String { columns.contains(column) ? column : "NULL" }
        let sql = """
            SELECT id, rollout_path, cwd, originator, COALESCE(updated_at_ms, updated_at * 1000) AS updated_ms,
                   archived, title, source,
                   \(optional("name")), \(optional("thread_source")), \(optional("created_at"))
            FROM threads WHERE COALESCE(updated_at_ms, updated_at * 1000) >= ?1
            ORDER BY updated_ms DESC, id DESC
            """
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw ThreadIndexError.query(String(cString: sqlite3_errmsg(db)))
        }
        sqlite3_bind_int64(statement, 1, Int64((updatedSince.timeIntervalSince1970 * 1000).rounded(.down)))

        var rows: [ThreadRow] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { throw ThreadIndexError.query(String(cString: sqlite3_errmsg(db))) }
            let threadSource = nonEmptyText(statement, 9)
            let createdAt = sqlite3_column_int64(statement, 10) // seconds; NULL reads as 0
            rows.append(ThreadRow(
                id: text(statement, 0) ?? "",
                rolloutPath: URL(fileURLWithPath: text(statement, 1) ?? ""),
                cwd: text(statement, 2) ?? "",
                originator: nonEmptyText(statement, 3),
                updatedAt: Date(timeIntervalSince1970: Double(sqlite3_column_int64(statement, 4)) / 1000),
                archived: sqlite3_column_int64(statement, 5) != 0,
                title: text(statement, 6) ?? "",
                isSubagent: [text(statement, 7), threadSource].contains {
                    $0?.localizedCaseInsensitiveContains("subagent") == true
                },
                name: nonEmptyText(statement, 8),
                threadSource: threadSource,
                createdAt: createdAt > 0 ? Date(timeIntervalSince1970: Double(createdAt)) : nil
            ))
        }
        return rows
    }

    /// The columns of `threads`; empty when there is no such table (the query itself then fails).
    private func threadColumns(_ db: OpaquePointer?) throws -> Set<String> {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, "PRAGMA table_info(threads)", -1, &statement, nil) == SQLITE_OK else {
            throw ThreadIndexError.query(String(cString: sqlite3_errmsg(db)))
        }
        var columns: Set<String> = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { return columns }
            guard step == SQLITE_ROW else { throw ThreadIndexError.query(String(cString: sqlite3_errmsg(db))) }
            if let name = text(statement, 1) { columns.insert(name) }
        }
    }

    private func nonEmptyText(_ statement: OpaquePointer?, _ column: Int32) -> String? {
        text(statement, column).flatMap { $0.isEmpty ? nil : $0 }
    }

    private func text(_ statement: OpaquePointer?, _ column: Int32) -> String? {
        sqlite3_column_text(statement, column).map { String(cString: $0) }
    }
}
