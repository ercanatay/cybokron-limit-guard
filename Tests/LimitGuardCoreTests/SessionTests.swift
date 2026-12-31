import Foundation
import SQLite3
import Testing
@testable import LimitGuardCore

@Suite("Sessions")
struct SessionTests {
    private static let threadId = "0a000000-0000-7000-8000-000000000001"
    private static let limitTurn = "0d000000-0000-7000-8000-00000000000b"

    private func date(_ iso: String) -> Date {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: iso)!
    }

    private func thread(_ name: String, updatedAt: Date = Date(timeIntervalSince1970: 1_792_900_000)) -> ThreadRow {
        ThreadRow(
            id: Self.threadId, rolloutPath: fixtureURL(name), cwd: "/Users/tester/projects/sample",
            originator: "codex-tui", updatedAt: updatedAt, archived: false, title: "Sample", isSubagent: false
        )
    }

    private func state(_ name: String) throws -> SessionState {
        let row = thread(name)
        return SessionState.build(thread: row, events: try RolloutReader().tailEvents(of: row.rolloutPath))
    }

    // MARK: - Rollout reader + session state

    @Test func stateCarriesTheIndexTitle() throws {
        #expect(try state("rollout-usage-limit.jsonl").title == "Sample")
        var untitled = thread("rollout-usage-limit.jsonl")
        untitled.title = ""
        #expect(SessionState.build(thread: untitled, events: []).title == nil)
    }

    @Test func readsSessionMetaAndTurnEvents() throws {
        let events = try RolloutReader().tailEvents(of: fixtureURL("rollout-usage-limit.jsonl"))
        #expect(events.first == .sessionMeta(
            id: Self.threadId, cwd: "/Users/tester/projects/sample", originator: "codex-tui", cliVersion: "0.164.0"
        ))
        #expect(events.last == .taskComplete(
            turnId: Self.limitTurn, at: date("2026-10-26T11:01:24.250Z"), errorInfo: "usage_limit_exceeded"
        ))
        #expect(events.contains(.taskStarted(turnId: Self.limitTurn, at: date("2026-10-26T11:00:00.000Z"))))
        // The response_item text and the item_completed client id merge into one user message.
        let users = events.filter { if case .userMessage = $0 { return true } else { return false } }
        #expect(users.contains(.userMessage(
            text: "Now add a regression test.", at: date("2026-10-26T11:00:00.100Z"),
            clientMessageId: "1e000000-0000-4000-8000-000000000002"
        )))
        #expect(users.count == 3) // boilerplate + two real messages
    }

    @Test func finishedTurnIsNotAStop() throws {
        let s = try state("rollout-finished.jsonl")
        #expect(s.lastStop == .none)
        #expect(!s.userActivityAfterStop)
        #expect(s.threadId == Self.threadId && s.originator == "codex-tui")
        #expect(s.lastTurnDurations.count == 1 && abs(s.lastTurnDurations[0] - 120.4) < 0.001)
        #expect(s.seenClientMessageIds == ["1e000000-0000-4000-8000-000000000001"])
    }

    @Test func usageLimitStopDetected() throws {
        let s = try state("rollout-usage-limit.jsonl")
        #expect(s.lastStop == .usageLimit(at: date("2026-10-26T11:01:24.250Z"), turnId: Self.limitTurn))
        #expect(!s.userActivityAfterStop)
        #expect(s.lastActivityAt == date("2026-10-26T11:01:24.250Z"))
        #expect(s.lastTurnDurations.count == 2)
        #expect(abs(s.lastTurnDurations[1] - 84.25) < 0.001)
    }

    @Test func userMessageAfterStopMakesIneligible() throws {
        let s = try state("rollout-limit-then-user.jsonl")
        #expect(s.lastStop == .usageLimit(at: date("2026-10-26T11:01:24.250Z"), turnId: Self.limitTurn))
        #expect(s.userActivityAfterStop)
        #expect(s.lastActivityAt == date("2026-10-26T16:05:00.100Z"))
        #expect(s.seenClientMessageIds.contains("1e000000-0000-4000-8000-000000000003"))
    }

    @Test func newTurnOrAbortAfterStopCountsAsActivity() {
        let stop = RolloutEvent.taskComplete(turnId: "t1", at: Date(timeIntervalSince1970: 100), errorInfo: "usage_limit_exceeded")
        let row = thread("rollout-usage-limit.jsonl", updatedAt: Date(timeIntervalSince1970: 50))
        let started = SessionState.build(thread: row, events: [stop, .taskStarted(turnId: "t2", at: Date(timeIntervalSince1970: 200))])
        #expect(started.userActivityAfterStop)
        let aborted = SessionState.build(thread: row, events: [stop, .turnAborted(at: Date(timeIntervalSince1970: 300))])
        #expect(aborted.userActivityAfterStop && aborted.lastActivityAt == Date(timeIntervalSince1970: 300))
        let quiet = SessionState.build(thread: row, events: [stop, .other])
        #expect(!quiet.userActivityAfterStop && quiet.lastActivityAt == Date(timeIntervalSince1970: 100))
    }

    @Test func overloadedIsOtherError() throws {
        #expect(try state("rollout-overloaded.jsonl").lastStop == .otherError("server_overloaded"))
    }

    /// Decides whether another chat in the same folder may continue. The last case is a tail in the middle
    /// of a turn that has written more than the reader's window.
    @Test func turnIsRunningBetweenItsStartAndItsEnd() {
        let at = Date(timeIntervalSince1970: 100)
        let meta = RolloutEvent.sessionMeta(id: "a", cwd: "/x", originator: nil, cliVersion: nil)
        let start = RolloutEvent.taskStarted(turnId: "t", at: at)
        let cases: [([RolloutEvent], Bool)] = [
            ([], false), ([meta], false),
            ([meta, start], true), ([meta, start, .other], true),
            ([meta, start, .taskComplete(turnId: "t", at: at, errorInfo: nil)], false),
            ([meta, start, .taskComplete(turnId: "t", at: at, errorInfo: "usage_limit_exceeded")], false),
            ([meta, start, .turnAborted(at: at), .other], false),
            ([meta, .taskComplete(turnId: "t", at: at, errorInfo: nil), start], true),
            ([meta, .other, .other], true),
        ]
        for (events, expected) in cases {
            #expect(RolloutDigest(events: events).isTurnRunning == expected, "\(events)")
        }
    }

    /// Only a turn that was seen to end has an outcome. `.none` without one is not "finished".
    @Test func outcomeIsKnownOnceATurnWasSeenToEnd() {
        let at = Date(timeIntervalSince1970: 100)
        let meta = RolloutEvent.sessionMeta(id: "a", cwd: "/x", originator: nil, cliVersion: nil)
        let start = RolloutEvent.taskStarted(turnId: "t", at: at)
        func end(_ error: String?) -> RolloutEvent { .taskComplete(turnId: "t", at: at, errorInfo: error) }
        let cases: [([RolloutEvent], Bool)] = [
            ([], false), ([meta], false), ([meta, .other], false), ([meta, start, .other], false),
            ([meta, .userMessage(text: "go", at: at, clientMessageId: nil)], false), ([meta, .turnAborted(at: at)], false),
            ([meta, start, end(nil)], true), ([meta, end(nil), start, .other], true),
            ([meta, end("usage_limit_exceeded")], true), ([meta, end("server_overloaded"), .turnAborted(at: at)], true),
        ]
        for (events, expected) in cases {
            let digest = RolloutDigest(events: events)
            #expect(digest.isOutcomeKnown == expected, "\(events)")
            #expect(SessionState.build(thread: thread("rollout-finished.jsonl"), digest: digest).isOutcomeKnown == expected)
        }
    }

    @Test func errorShapesAreTolerated() throws {
        let dir = try TemporaryDirectory()
        defer { dir.remove() }
        let url = dir.url.appending(path: "rollout.jsonl")
        let lines = [
            #"{"timestamp":"2026-10-26T10:00:00Z","type":"session_meta","payload":{"id":"a","cwd":"/x"}}"#,
            #"{"timestamp":"2026-10-26T10:00:01Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"t1","error":{"message":"m"}}}"#,
            #"{"timestamp":"2026-10-26T10:00:02Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"t2","error":{"codex_error_info":{"http_connection_failed":{"status":502}}}}}"#,
            "not json at all",
            #"{"timestamp":"2026-10-26T10:00:03Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"t3","error":null}}"#,
        ]
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url)
        let events = try RolloutReader().tailEvents(of: url)
        #expect(events == [
            .sessionMeta(id: "a", cwd: "/x", originator: nil, cliVersion: nil),
            .taskComplete(turnId: "t1", at: date("2026-10-26T10:00:01.000Z"), errorInfo: "unknown"),
            .taskComplete(turnId: "t2", at: date("2026-10-26T10:00:02.000Z"), errorInfo: "http_connection_failed"),
            .taskComplete(turnId: "t3", at: date("2026-10-26T10:00:03.000Z"), errorInfo: nil),
        ])
    }

    @Test func onlyTheFirstLineIsTheThreadsSessionMeta() throws {
        // Forked (sub-agent) rollouts repeat the parent's session_meta on line 2.
        let dir = try TemporaryDirectory()
        defer { dir.remove() }
        let url = dir.url.appending(path: "rollout.jsonl")
        let lines = [
            #"{"timestamp":"2026-10-26T10:00:00.000Z","type":"session_meta","payload":{"id":"child","cwd":"/c","originator":"codex-tui","cli_version":"0.164.0"}}"#,
            #"{"timestamp":"2026-10-26T10:00:00.001Z","type":"session_meta","payload":{"id":"parent","cwd":"/p","originator":"codex-tui","cli_version":"0.163.0"}}"#,
        ]
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url)
        let events = try RolloutReader().tailEvents(of: url)
        #expect(events == [.sessionMeta(id: "child", cwd: "/c", originator: "codex-tui", cliVersion: "0.164.0"), .other])
    }

    @Test func tailReaderSkipsPartialFirstLine() throws {
        let dir = try TemporaryDirectory()
        defer { dir.remove() }
        let url = dir.url.appending(path: "rollout-big.jsonl")
        let meta = #"{"timestamp":"2026-10-26T10:00:00.000Z","type":"session_meta","payload":{"id":"big","cwd":"/b","originator":"codex-tui","cli_version":"0.164.0","base_instructions":""#
            + String(repeating: "i", count: 40_000) + #""}}"#
        var text = meta + "\n"
        let filler = #"{"timestamp":"2026-10-26T10:00:01.000Z","type":"response_item","payload":{"type":"reasoning","summary":[],"content":""#
            + String(repeating: "x", count: 900) + #""}}"#
        while text.utf8.count < 600_000 { text += filler + "\n" }
        text += #"{"timestamp":"2026-10-26T10:30:00.500Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"last","error":{"message":"m","codex_error_info":"usage_limit_exceeded"}}}"# + "\n"
        try Data(text.utf8).write(to: url)

        // A cut point that lands mid-line, never on a line start.
        let reader = RolloutReader()
        let events = try reader.tailEvents(of: url, maxBytes: 100_037)
        #expect(events.first == .sessionMeta(id: "big", cwd: "/b", originator: "codex-tui", cliVersion: "0.164.0"))
        #expect(events.last == .taskComplete(turnId: "last", at: date("2026-10-26T10:30:00.500Z"), errorInfo: "usage_limit_exceeded"))
        #expect(events.filter { $0 == .other }.count < 120)
        #expect(events.filter { if case .sessionMeta = $0 { return true } else { return false } }.count == 1)
        // Default window on the same file.
        #expect(try reader.tailEvents(of: url).last == events.last)

        // A window that starts exactly on a line start keeps that line.
        let lastLine = Data(text.utf8).split(separator: 0x0A).last!
        let exact = try reader.tailEvents(of: url, maxBytes: lastLine.count + 1)
        #expect(exact.count == 2 && exact.last == events.last)
    }

    @Test func tailReaderIgnoresAnUnfinishedLastLine() throws {
        let dir = try TemporaryDirectory()
        defer { dir.remove() }
        let url = dir.url.appending(path: "rollout.jsonl")
        let text = #"{"timestamp":"2026-10-26T10:00:00Z","type":"session_meta","payload":{"id":"a","cwd":"/x"}}"# + "\n"
            + #"{"timestamp":"2026-10-26T10:00:01Z","type":"event_msg","payload":{"type":"turn_aborted","turn_id":"t","reason":"interrupted"}}"# + "\n"
            + #"{"timestamp":"2026-10-26T10:00:02Z","type":"event_msg","payload":{"type":"task_comp"#
        try Data(text.utf8).write(to: url)
        #expect(try RolloutReader().tailEvents(of: url).last == .turnAborted(at: date("2026-10-26T10:00:01.000Z")))
    }

    @Test func missingRolloutThrows() {
        #expect(throws: (any Error).self) {
            try RolloutReader().tailEvents(of: URL(fileURLWithPath: "/nonexistent/rollout.jsonl"))
        }
    }

    private func userLine(_ text: String) -> String {
        let escaped = String(data: try! JSONSerialization.data(withJSONObject: [text]), encoding: .utf8)!.dropFirst().dropLast()
        return #"{"timestamp":"2026-10-26T10:00:00.000Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"#
            + escaped + "}]}}"
    }

    private func fillerLine(_ size: Int) -> String {
        #"{"timestamp":"2026-10-26T10:00:01.000Z","type":"response_item","payload":{"type":"reasoning","content":""#
            + String(repeating: "x", count: size) + #""}}"#
    }

    @Test func recentUserMessagesReadsBackwardsAcrossChunks() throws {
        let dir = try TemporaryDirectory()
        defer { dir.remove() }
        let url = dir.url.appending(path: "rollout.jsonl")
        let lines = [
            #"{"timestamp":"2026-10-26T10:00:00Z","type":"session_meta","payload":{"id":"a","cwd":"/x"}}"#,
            userLine("first"), fillerLine(2_500), userLine("second"), fillerLine(900),
            userLine("<environment_context>\n</environment_context>"), userLine("third"), fillerLine(3_000),
            #"{"timestamp":"2026-10-26T10:00:02Z","type":"response_item","payload":{"type":"message","role":"assistant","content":[]},"note":"\"role\":\"user\""}"#,
            userLine("fourth"), fillerLine(1_200),
        ]
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url)
        let reader = RolloutReader()
        #expect(try reader.recentUserMessages(of: url, count: 3, maxBytes: 1_000_000, chunkSize: 700) == ["second", "third", "fourth"])
        #expect(try reader.recentUserMessages(of: url, count: 10, maxBytes: 1_000_000, chunkSize: 700) == ["first", "second", "third", "fourth"])
        #expect(try reader.recentUserMessages(of: url, count: 3, maxBytes: 1_500, chunkSize: 700) == ["fourth"])
        #expect(try reader.recentUserMessages(of: url) == ["second", "third", "fourth"])
    }

    @Test func scannerReadsLanguageSampleBeyondTheTail() async throws {
        let dir = try TemporaryDirectory()
        defer { dir.remove() }
        let url = dir.url.appending(path: "rollout.jsonl")
        var text = #"{"timestamp":"2026-10-26T10:00:00.000Z","type":"session_meta","payload":{"id":"t","cwd":"/w","originator":"codex-tui"}}"#
            + "\n" + userLine("şu dosyayı düzelt") + "\n"
        while text.utf8.count < 700_000 { text += fillerLine(1_000) + "\n" }
        text += #"{"timestamp":"2026-10-26T11:00:00.000Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"t1","error":{"codex_error_info":"usage_limit_exceeded"}}}"# + "\n"
        try Data(text.utf8).write(to: url)

        let row = ThreadRow(id: "t", rolloutPath: url, cwd: "/w", originator: "codex-tui",
                            updatedAt: date("2026-10-26T11:00:00.000Z"), archived: false, title: "", isSubagent: false)
        #expect(SessionState.build(thread: row, events: try RolloutReader().tailEvents(of: url)).languageSample == "")

        let dbURL = dir.url.appending(path: "state_5.sqlite")
        let now = date("2026-10-26T12:00:00.000Z")
        let updated = Int64(now.timeIntervalSince1970) - 3_600
        try makeDatabase(at: dbURL, rows: [("t", url.path, "/w", "codex-tui", updated, updated * 1000, 0, "", "vscode")])
        let scanner = SessionScanner(index: ThreadIndex(databaseURL: dbURL), reader: RolloutReader())
        let first = await scanner.scan(now: now)
        #expect(first.map(\.languageSample) == ["şu dosyayı düzelt"])
        #expect(await scanner.scan(now: now) == first) // cached
    }

    // MARK: - Language sample

    @Test func boilerplateIsExcludedFromLanguageSample() throws {
        let s = try state("rollout-boilerplate-user.jsonl")
        #expect(s.languageSample.contains("şu dosyayı düzelt"))
        #expect(!s.languageSample.contains("environment_context"))
        #expect(!s.languageSample.contains("AGENTS.md"))
        #expect(!s.languageSample.contains("codex_internal_context"))
        #expect(!s.languageSample.contains("user_instructions"))
    }

    @Test func languageSampleRules() {
        let long = String(repeating: "a", count: 4001)
        let sample = LanguageSample.extract(from: [
            "one", "two", "  <environment_context>x</environment_context>", "three", long,
            "# AGENTS.md instructions for /x\nrules", "four",
        ])
        #expect(sample == "two\nthree\nfour")
        let trimmed = LanguageSample.extract(from: [String(repeating: "b", count: 900), String(repeating: "c", count: 900)])
        #expect(trimmed.count == 1000)
        #expect(LanguageSample.extract(from: []) == "")
    }

    // MARK: - Thread index

    private func makeDatabase(at url: URL, rows: [(String, String, String, String?, Int64, Int64?, Int, String, String)]) throws {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        #expect(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK)
        var sql = """
            CREATE TABLE threads (id TEXT PRIMARY KEY, rollout_path TEXT NOT NULL, created_at INTEGER NOT NULL,
              updated_at INTEGER NOT NULL, source TEXT NOT NULL, cwd TEXT NOT NULL, title TEXT NOT NULL,
              archived INTEGER NOT NULL DEFAULT 0, originator TEXT, updated_at_ms INTEGER);
            """
        for (id, path, cwd, originator, updatedAt, updatedAtMs, archived, title, source) in rows {
            let o = originator.map { "'\($0)'" } ?? "NULL"
            let ms = updatedAtMs.map(String.init) ?? "NULL"
            sql += "INSERT INTO threads VALUES ('\(id)','\(path)',0,\(updatedAt),'\(source)','\(cwd)','\(title)',\(archived),\(o),\(ms));"
        }
        #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
    }

    @Test func threadIndexReadsReadOnly() throws {
        let dir = try TemporaryDirectory()
        defer { dir.remove() }
        let dbURL = dir.url.appending(path: "state_5.sqlite")
        let subagentSource = #"{"subagent":{"thread_spawn":{"parent_thread_id":"p","depth":1}}}"#
        try makeDatabase(at: dbURL, rows: [
            ("new", "/r/new.jsonl", "/w", "codex-tui", 1_792_950_000, 1_792_950_000_250, 0, "New", "vscode"),
            ("legacy", "/r/legacy.jsonl", "/w2", nil, 1_792_940_000, nil, 1, "Legacy", "cli"),
            ("child", "/r/child.jsonl", "/w", "codex-tui", 1_792_945_000, 1_792_945_000_000, 0, "Child", subagentSource),
            ("old", "/r/old.jsonl", "/w", "codex-tui", 1_700_000_000, 1_700_000_000_000, 0, "Old", "vscode"),
        ])
        let before = try Data(contentsOf: dbURL)

        let rows = try ThreadIndex(databaseURL: dbURL).recentThreads(updatedSince: Date(timeIntervalSince1970: 1_792_000_000))
        #expect(rows == [
            ThreadRow(id: "new", rolloutPath: URL(fileURLWithPath: "/r/new.jsonl"), cwd: "/w", originator: "codex-tui",
                      updatedAt: Date(timeIntervalSince1970: 1_792_950_000.25), archived: false, title: "New", isSubagent: false),
            ThreadRow(id: "child", rolloutPath: URL(fileURLWithPath: "/r/child.jsonl"), cwd: "/w", originator: "codex-tui",
                      updatedAt: Date(timeIntervalSince1970: 1_792_945_000), archived: false, title: "Child", isSubagent: true),
            ThreadRow(id: "legacy", rolloutPath: URL(fileURLWithPath: "/r/legacy.jsonl"), cwd: "/w2", originator: nil,
                      updatedAt: Date(timeIntervalSince1970: 1_792_940_000), archived: true, title: "Legacy", isSubagent: false),
        ])
        #expect(try Data(contentsOf: dbURL) == before)

        let missing = dir.url.appending(path: "state_9.sqlite")
        #expect(throws: (any Error).self) {
            try ThreadIndex(databaseURL: missing).recentThreads(updatedSince: .distantPast)
        }
        #expect(!FileManager.default.fileExists(atPath: missing.path))
    }

    @Test func locatesHighestNumberedStateDatabase() throws {
        let dir = try TemporaryDirectory()
        defer { dir.remove() }
        for name in ["state_5.sqlite", "state_10.sqlite", "state_9.sqlite", "state_11.sqlite-wal", "state_x.sqlite", "other.sqlite"] {
            try Data().write(to: dir.url.appending(path: name))
        }
        #expect(ThreadIndex.locateDatabase(in: dir.url)?.lastPathComponent == "state_10.sqlite")
        let empty = try TemporaryDirectory()
        defer { empty.remove() }
        #expect(ThreadIndex.locateDatabase(in: empty.url) == nil)
    }

    // MARK: - Scanner

    @Test func scannerKeepsRecentUnarchivedTuiThreads() async throws {
        let dir = try TemporaryDirectory()
        defer { dir.remove() }
        let dbURL = dir.url.appending(path: "state_5.sqlite")
        let limit = fixtureURL("rollout-usage-limit.jsonl").path
        let finished = fixtureURL("rollout-finished.jsonl").path
        let subagentSource = #"{"subagent":{"thread_spawn":{"parent_thread_id":"p","depth":1}}}"#
        let now = Date(timeIntervalSince1970: 1_793_000_000)
        let recent = Int64(now.timeIntervalSince1970) - 3_600
        try makeDatabase(at: dbURL, rows: [
            ("tui-limit", limit, "/w", "codex-tui", recent, recent * 1000, 0, "A", "vscode"),
            ("tui-finished", finished, "/w", "codex-tui", recent - 60, (recent - 60) * 1000, 0, "B", "cli"),
            ("desktop", limit, "/w", "codex_work_desktop", recent, recent * 1000, 0, "C", "vscode"),
            ("archived", limit, "/w", "codex-tui", recent, recent * 1000, 1, "D", "vscode"),
            ("stale", limit, "/w", "codex-tui", recent - 9 * 86_400, (recent - 9 * 86_400) * 1000, 0, "E", "vscode"),
            ("subagent", limit, "/w", "codex-tui", recent, recent * 1000, 0, "F", subagentSource),
            ("missing-file", "/nonexistent/rollout.jsonl", "/w", "codex-tui", recent, recent * 1000, 0, "G", "vscode"),
            ("null-originator", limit, "/w", nil, recent, recent * 1000, 0, "H", "vscode"),
        ])
        let scanner = SessionScanner(index: ThreadIndex(databaseURL: dbURL), reader: RolloutReader())
        let states = await scanner.scan(now: now)
        // A NULL originator falls back to the rollout's session_meta (codex-tui in the fixture).
        #expect(states.map(\.threadId).sorted() == ["null-originator", "tui-finished", "tui-limit"])
        let limited = try #require(states.first { $0.threadId == "tui-limit" })
        #expect(limited.lastStop == .usageLimit(at: date("2026-10-26T11:01:24.250Z"), turnId: Self.limitTurn))
        #expect(states.first { $0.threadId == "tui-finished" }?.lastStop == StopKind.none)
    }

    @Test func languageSampleReadOnceWhileFileGrows() async throws {
        let dir = try TemporaryDirectory()
        defer { dir.remove() }
        let quiet = dir.url.appending(path: "quiet.jsonl")
        let busy = dir.url.appending(path: "busy.jsonl")
        let stopped = #"{"timestamp":"2026-10-26T10:00:00.000Z","type":"session_meta","payload":{"id":"x","cwd":"/w","originator":"codex-tui"}}"#
            + "\n" + userLine("şu dosyayı düzelt") + "\n"
            + #"{"timestamp":"2026-10-26T11:00:00.000Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"t1","error":{"codex_error_info":"usage_limit_exceeded"}}}"# + "\n"
        try Data(stopped.utf8).write(to: quiet)
        try Data(stopped.utf8).write(to: busy)

        let dbURL = dir.url.appending(path: "state_5.sqlite")
        let now = date("2026-10-26T12:00:00.000Z")
        let updated = Int64(now.timeIntervalSince1970) - 600
        try makeDatabase(at: dbURL, rows: [
            ("quiet", quiet.path, "/w", "codex-tui", updated, updated * 1000, 0, "", "vscode"),
            ("busy", busy.path, "/w", "codex-tui", updated, updated * 1000, 0, "", "vscode"),
        ])
        let reads = Counter()
        let reader = RolloutReader()
        let scanner = SessionScanner(index: ThreadIndex(databaseURL: dbURL), reader: reader, readUserMessages: { url in
            reads.add(url.lastPathComponent)
            return try reader.recentUserMessages(of: url)
        })
        let first = await scanner.scan(now: now)
        #expect(Set(first.map(\.languageSample)) == ["şu dosyayı düzelt"])
        #expect(reads.values.sorted() == ["busy.jsonl", "quiet.jsonl"])

        func append(_ url: URL, _ text: String) throws {
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(text.utf8))
        }
        // Growth with no activity (still waiting on the same stop), and a continued turn that keeps writing.
        try append(quiet, #"{"timestamp":"2026-10-26T11:10:00.000Z","type":"event_msg","payload":{"type":"token_count"}}"# + "\n")
        try append(busy, #"{"timestamp":"2026-10-26T11:10:00.000Z","type":"event_msg","payload":{"type":"task_started","turn_id":"t2"}}"#
            + "\n" + userLine("devam et") + "\n")
        for round in 0..<3 {
            try append(busy, fillerLine(500 + round) + "\n")
            try append(quiet, fillerLine(500 + round) + "\n")
            let states = await scanner.scan(now: now)
            #expect(states.first { $0.threadId == "quiet" }?.languageSample == "şu dosyayı düzelt")
            #expect(states.first { $0.threadId == "busy" }?.userActivityAfterStop == true)
        }
        #expect(reads.values.count == 2)

        // A thread already continued is never read backwards, even by a fresh scanner.
        let freshReads = Counter()
        let fresh = SessionScanner(index: ThreadIndex(databaseURL: dbURL), reader: reader, readUserMessages: { url in
            freshReads.add(url.lastPathComponent)
            return try reader.recentUserMessages(of: url)
        })
        _ = await fresh.scan(now: now)
        #expect(freshReads.values == ["quiet.jsonl"])
    }

    @Test func subagentThreadsAreSkipped() async throws {
        let dir = try TemporaryDirectory()
        defer { dir.remove() }
        let dbURL = dir.url.appending(path: "state_5.sqlite")
        let limit = fixtureURL("rollout-usage-limit.jsonl").path
        let now = Date(timeIntervalSince1970: 1_793_000_000)
        let recent = Int64(now.timeIntervalSince1970) - 600
        try makeDatabase(at: dbURL, rows: [
            ("parent", limit, "/w", "codex-tui", recent, recent * 1000, 0, "P", "vscode"),
            ("json-child", limit, "/w", "codex-tui", recent, recent * 1000, 0, "J",
             #"{"subagent":{"thread_spawn":{"parent_thread_id":"parent","depth":1}}}"#),
            ("text-child", limit, "/w", "codex-tui", recent, recent * 1000, 0, "T", "subagent"),
        ])
        let index = ThreadIndex(databaseURL: dbURL)
        let rows = try index.recentThreads(updatedSince: .distantPast)
        #expect(Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0.isSubagent) })
            == ["parent": false, "json-child": true, "text-child": true])
        let states = await SessionScanner(index: index, reader: RolloutReader()).scan(now: now)
        #expect(states.map(\.threadId) == ["parent"])
    }

    @Test func scannerWithMissingDatabaseReturnsNothing() async {
        let scanner = SessionScanner(
            index: ThreadIndex(databaseURL: URL(fileURLWithPath: "/nonexistent/state_5.sqlite")), reader: RolloutReader()
        )
        #expect(await scanner.scan(now: Date()).isEmpty)
    }
}

/// ChatGPT desktop threads, scanned from made-up index databases and rollouts.
@Suite("Desktop sessions")
struct DesktopSessionTests {
    private static let now = Date(timeIntervalSince1970: 1_793_000_000)

    private struct Row {
        var id: String
        var path: String
        var originator: String? = "codex_work_desktop"
        var cwd = "/Users/tester/projects/shop"
        var title = "Please fix the payment page, it is broken since Monday"
        var name: String?
        var source = "vscode"
        var threadSource: String? = "user"
        var archived = false
        var createdAt: Int64 = 1_792_990_000
    }

    /// The `threads` columns this app reads, plus `name`, `thread_source` and `created_at` unless left out.
    private func makeIndex(in dir: TemporaryDirectory, without missing: Set<String> = [], _ rows: [Row]) throws -> ThreadIndex {
        let url = dir.url.appending(path: "state_5.sqlite")
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        #expect(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK)
        func quoted(_ value: String?) -> String {
            value.map { "'" + $0.replacingOccurrences(of: "'", with: "''") + "'" } ?? "NULL"
        }
        let updated = Int64(Self.now.timeIntervalSince1970) - 3_600
        let columns: [(name: String, type: String, value: (Row) -> String)] = [
            ("id", "TEXT PRIMARY KEY", { quoted($0.id) }),
            ("rollout_path", "TEXT NOT NULL", { quoted($0.path) }),
            ("created_at", "INTEGER NOT NULL", { String($0.createdAt) }),
            ("updated_at", "INTEGER NOT NULL", { _ in String(updated) }),
            ("source", "TEXT NOT NULL", { quoted($0.source) }),
            ("cwd", "TEXT NOT NULL", { quoted($0.cwd) }),
            ("title", "TEXT NOT NULL", { quoted($0.title) }),
            ("archived", "INTEGER NOT NULL DEFAULT 0", { $0.archived ? "1" : "0" }),
            ("originator", "TEXT", { quoted($0.originator) }),
            ("updated_at_ms", "INTEGER", { _ in String(updated * 1000) }),
            ("thread_source", "TEXT", { quoted($0.threadSource) }),
            ("name", "TEXT", { quoted($0.name) }),
        ].filter { !missing.contains($0.0) }
        var sql = "CREATE TABLE threads (" + columns.map { "\($0.name) \($0.type)" }.joined(separator: ", ") + ");"
        for row in rows {
            sql += "INSERT INTO threads VALUES (" + columns.map { $0.value(row) }.joined(separator: ", ") + ");"
        }
        #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        return ThreadIndex(databaseURL: url)
    }

    /// A rollout whose last turn hit the usage limit; returns its path.
    private func makeRollout(in dir: TemporaryDirectory, _ name: String, originator: String) throws -> String {
        let url = dir.url.appending(path: name)
        let lines = [
            #"{"timestamp":"2026-10-26T10:00:00.000Z","type":"session_meta","payload":{"id":"x","cwd":"/w","originator":"\#(originator)","cli_version":"0.179.0"}}"#,
            #"{"timestamp":"2026-10-26T10:00:01.000Z","type":"event_msg","payload":{"type":"task_started","turn_id":"t1"}}"#,
            #"{"timestamp":"2026-10-26T10:00:01.100Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"fix the payment page"}]}}"#,
            #"{"timestamp":"2026-10-26T11:00:00.000Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"t1","error":{"codex_error_info":"usage_limit_exceeded"}}}"#,
        ]
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url)
        return url.path
    }

    private func isLimitStop(_ state: SessionState?) -> Bool {
        if case .usageLimit(_, "t1")? = state?.lastStop { return true } else { return false }
    }

    @Test func hostComesFromTheOriginator() {
        #expect(SessionHost(originator: "codex-tui") == .terminal)
        #expect(SessionHost(originator: "codex_work_desktop") == .desktop)
        #expect(SessionHost(originator: "Codex Desktop") == .desktop)
        #expect(SessionHost(originator: "codex_exec") == nil)
        #expect(SessionHost(originator: nil) == nil)
    }

    @Test func desktopOriginatorsAreScannedAsDesktop() async throws {
        let dir = try TemporaryDirectory()
        defer { dir.remove() }
        let desktop = try makeRollout(in: dir, "desktop.jsonl", originator: "codex_work_desktop")
        let tui = try makeRollout(in: dir, "tui.jsonl", originator: "codex-tui")
        let index = try makeIndex(in: dir, [
            Row(id: "new", path: desktop, name: "Payment page"),
            Row(id: "old", path: desktop, originator: "Codex Desktop"),
            Row(id: "tui", path: tui, originator: "codex-tui", title: "Terminal title", name: "Terminal name"),
            Row(id: "exec", path: desktop, originator: "codex_exec"),
        ])
        let scanner = SessionScanner(index: index, reader: RolloutReader())
        let scan = try await scanner.scanAll(now: Self.now)
        #expect(Dictionary(uniqueKeysWithValues: scan.sessions.map { ($0.threadId, $0.host) })
            == ["new": .desktop, "old": .desktop, "tui": .terminal])
        #expect(scan.unidentifiedThreadIds.isEmpty)
        let new = try #require(scan.sessions.first { $0.threadId == "new" })
        #expect(isLimitStop(new) && new.rolloutStatus == .read)
        #expect(new.name == "Payment page")
        #expect(new.languageSample == "fix the payment page")
        #expect(new.threadSource == "user")
        #expect(new.createdAt == Date(timeIntervalSince1970: 1_792_990_000))

        // The Terminal-only scan the engine uses is unaffected, and agrees with the full one.
        let terminal = await scanner.scan(now: Self.now)
        #expect(terminal == scan.sessions.filter { $0.host == .terminal })
        #expect(terminal.map(\.title) == ["Terminal title"] && terminal[0].name == nil)
    }

    @Test func nullOriginatorFallsBackToSessionMeta() async throws {
        let dir = try TemporaryDirectory()
        defer { dir.remove() }
        let index = try makeIndex(in: dir, [
            Row(id: "desktop", path: try makeRollout(in: dir, "a.jsonl", originator: "Codex Desktop"), originator: nil),
            Row(id: "tui", path: try makeRollout(in: dir, "b.jsonl", originator: "codex-tui"), originator: nil),
            Row(id: "exec", path: try makeRollout(in: dir, "c.jsonl", originator: "codex_exec"), originator: nil),
        ])
        let scan = try await SessionScanner(index: index, reader: RolloutReader()).scanAll(now: Self.now)
        #expect(Dictionary(uniqueKeysWithValues: scan.sessions.map { ($0.threadId, $0.host) })
            == ["desktop": .desktop, "tui": .terminal])
        #expect(scan.sessions.first { $0.threadId == "desktop" }?.title == nil)
    }

    @Test(arguments: [["name"], ["thread_source"], ["created_at"], ["name", "thread_source", "created_at"]])
    func missingNameColumnStillScansTerminal(missing: [String]) async throws {
        let dir = try TemporaryDirectory()
        defer { dir.remove() }
        let index = try makeIndex(in: dir, without: Set(missing), [
            Row(id: "tui", path: try makeRollout(in: dir, "a.jsonl", originator: "codex-tui"), originator: "codex-tui"),
            Row(id: "desktop", path: try makeRollout(in: dir, "b.jsonl", originator: "codex_work_desktop"), name: "Payment page"),
        ])
        let scanner = SessionScanner(index: index, reader: RolloutReader())
        let terminal = await scanner.scan(now: Self.now)
        #expect(terminal.map(\.threadId) == ["tui"] && isLimitStop(terminal.first))
        let desktop = try #require(try await scanner.scanAll(now: Self.now).sessions.first { $0.host == .desktop })
        #expect(desktop.name == (missing.contains("name") ? "shop" : "Payment page"))
        #expect((desktop.threadSource == nil) == missing.contains("thread_source"))
        #expect((desktop.createdAt == nil) == missing.contains("created_at"))
    }

    @Test func desktopSubagentAndArchivedAreExcluded() async throws {
        let dir = try TemporaryDirectory()
        defer { dir.remove() }
        let path = try makeRollout(in: dir, "a.jsonl", originator: "codex_work_desktop")
        let index = try makeIndex(in: dir, [
            Row(id: "kept", path: path),
            Row(id: "archived", path: path, archived: true),
            Row(id: "by-source", path: path, source: #"{"subagent":{"thread_spawn":{"parent_thread_id":"kept"}}}"#, threadSource: nil),
            Row(id: "by-thread-source", path: path, threadSource: "subagent"),
            Row(id: "unreadable-child", path: "/nonexistent/a.jsonl", threadSource: "subagent"),
        ])
        let scan = try await SessionScanner(index: index, reader: RolloutReader()).scanAll(now: Self.now)
        #expect(scan == SessionScan(sessions: scan.sessions.filter { $0.threadId == "kept" }))
        #expect(scan.sessions.count == 1)
    }

    @Test func firstMessageTitleIsNeverUsedAsName() async throws {
        let dir = try TemporaryDirectory()
        defer { dir.remove() }
        let path = try makeRollout(in: dir, "a.jsonl", originator: "codex_work_desktop")
        let index = try makeIndex(in: dir, [
            Row(id: "null", path: path),
            Row(id: "blank", path: path, name: " \n\t"),
            Row(id: "root", path: path, cwd: "/"),
            Row(id: "multiline", path: path, name: "  Payment\npage \u{7}\r\n work "),
            Row(id: "long", path: path, name: String(repeating: "ş", count: 61)),
            Row(id: "exact", path: path, name: String(repeating: "a", count: 60)),
        ])
        let sessions = try await SessionScanner(index: index, reader: RolloutReader()).scanAll(now: Self.now).sessions
        #expect(sessions.allSatisfy { $0.title == nil })
        #expect(Dictionary(uniqueKeysWithValues: sessions.map { ($0.threadId, $0.name) }) == [
            "null": "shop", "blank": "shop", "root": "Codex", "multiline": "Payment page work",
            "long": String(repeating: "ş", count: 59) + "…", "exact": String(repeating: "a", count: 60),
        ])
        #expect(SessionName.make(name: nil, cwd: "") == "Codex")
    }

    @Test func compressedRolloutIsReportedNotDropped() async throws {
        let dir = try TemporaryDirectory()
        defer { dir.remove() }
        let compressed = dir.url.appending(path: "old.jsonl").path
        try Data([0x28, 0xB5, 0x2F, 0xFD, 0x00]).write(to: URL(fileURLWithPath: compressed + ".zst"))
        let index = try makeIndex(in: dir, [
            Row(id: "compressed", path: compressed, name: "Old chat"),
            Row(id: "missing", path: dir.url.appending(path: "gone.jsonl").path),
            Row(id: "no-originator", path: compressed, originator: nil),
            Row(id: "tui", path: compressed, originator: "codex-tui"),
        ])
        let scanner = SessionScanner(index: index, reader: RolloutReader())
        let scan = try await scanner.scanAll(now: Self.now)
        #expect(Dictionary(uniqueKeysWithValues: scan.sessions.map { ($0.threadId, $0.rolloutStatus) })
            == ["compressed": .compressed, "missing": .unreadable])
        let old = try #require(scan.sessions.first { $0.threadId == "compressed" })
        #expect(old.host == .desktop && old.name == "Old chat" && old.lastStop == .none)
        #expect(scan.unidentifiedThreadIds == ["no-originator"])
        // Terminal threads without a readable rollout are left out, as before.
        #expect(await scanner.scan(now: Self.now).isEmpty)
    }

    @Test func unchangedRolloutIsNotReadAgain() async throws {
        let dir = try TemporaryDirectory()
        defer { dir.remove() }
        let changing = try makeRollout(in: dir, "changing.jsonl", originator: "codex_work_desktop")
        let index = try makeIndex(in: dir, [
            Row(id: "changing", path: changing),
            Row(id: "tui", path: try makeRollout(in: dir, "tui.jsonl", originator: "codex-tui"), originator: "codex-tui"),
        ])
        let reads = Counter()
        let reader = RolloutReader()
        let scanner = SessionScanner(index: index, reader: reader, readTail: { url in
            reads.add(url.lastPathComponent)
            return try reader.tailEvents(of: url)
        }, readUserMessages: { try reader.recentUserMessages(of: $0) })

        let first = try await scanner.scanAll(now: Self.now)
        #expect(reads.values.sorted() == ["changing.jsonl", "tui.jsonl"])
        #expect(try await scanner.scanAll(now: Self.now) == first)
        _ = await scanner.scan(now: Self.now) // the Terminal-only scan shares the cache
        #expect(try await scanner.scanAll(now: Self.now) == first)
        #expect(reads.values.count == 2)

        // Growth is seen at once, and only the grown file is read.
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: changing))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((#"{"timestamp":"2026-10-26T12:00:00.000Z","type":"event_msg","payload":{"type":"task_started","turn_id":"t2"}}"# + "\n").utf8))
        try handle.close()
        let grown = try await scanner.scanAll(now: Self.now)
        #expect(grown.sessions.first { $0.threadId == "changing" }?.userActivityAfterStop == true)
        #expect(reads.values.count == 3 && reads.values.last == "changing.jsonl")

        // The same size with another modification time is a change too.
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000)], ofItemAtPath: changing)
        #expect(try await scanner.scanAll(now: Self.now) == grown)
        #expect(reads.values.count == 4)

        // A rollout compressed since the last scan is reported, not served from the cache.
        try FileManager.default.moveItem(atPath: changing, toPath: changing + ".zst")
        let after = try await scanner.scanAll(now: Self.now)
        #expect(after.sessions.first { $0.threadId == "changing" }?.rolloutStatus == .compressed)
    }

    /// A turn whose output is larger than the part that is read: its stop is at the end, so it is still found.
    @Test(arguments: ["codex-tui", "codex_work_desktop"])
    func longTurnWithHugeOutputStillFindsTheStop(originator: String) async throws {
        let dir = try TemporaryDirectory()
        defer { dir.remove() }
        let path = try makeRollout(in: dir, "long.jsonl", originator: originator)
        let scanner = SessionScanner(index: try makeIndex(in: dir, [Row(id: "long", path: path, originator: originator)]), reader: RolloutReader())
        try append(path, #"{"timestamp":"2026-10-26T12:00:00.000Z","type":"event_msg","payload":{"type":"task_started","turn_id":"t2"}}"#)
        try appendOutput(path)
        let running = try #require(try await scanner.scanAll(now: Self.now).sessions.first)
        #expect(running.isTurnRunning && running.lastStop == .none && !running.isOutcomeKnown)

        try append(path, #"{"timestamp":"2026-10-26T12:30:00.000Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"t2","error":{"message":"m","codex_error_info":"usage_limit_exceeded"}}}"#)
        let stopped = try #require(try await scanner.scanAll(now: Self.now).sessions.first)
        guard case .usageLimit(_, turnId: "t2") = stopped.lastStop else {
            Issue.record("unexpected \(stopped.lastStop)")
            return
        }
        #expect(!stopped.isTurnRunning && !stopped.userActivityAfterStop && stopped.isOutcomeKnown)
    }

    @Test func unchangedLargeRolloutIsNotReadAgain() async throws {
        let dir = try TemporaryDirectory()
        defer { dir.remove() }
        let path = try makeRollout(in: dir, "large.jsonl", originator: "codex-tui")
        try append(path, #"{"timestamp":"2026-10-26T12:00:00.000Z","type":"event_msg","payload":{"type":"task_started","turn_id":"t2"}}"#)
        try appendOutput(path)
        let reads = Counter()
        let reader = RolloutReader()
        let scanner = SessionScanner(
            index: try makeIndex(in: dir, [Row(id: "large", path: path, originator: "codex-tui")]), reader: reader,
            readTail: { url in
                reads.add(url.lastPathComponent)
                return try reader.tailEvents(of: url)
            }, readUserMessages: { url in
                reads.add("messages")
                return try reader.recentUserMessages(of: url)
            })
        let first = try await scanner.scanAll(now: Self.now)
        for _ in 0..<5 { #expect(try await scanner.scanAll(now: Self.now) == first) }
        #expect(reads.values == ["large.jsonl"])
        // Growing costs one read of the end each time; the rest of the file is never looked for.
        try appendOutput(path)
        _ = try await scanner.scanAll(now: Self.now)
        #expect(reads.values == ["large.jsonl", "large.jsonl"])
    }

    private func append(_ path: String, _ line: String) throws {
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((line + "\n").utf8))
    }

    private func appendOutput(_ path: String) throws {
        let line = #"{"timestamp":"2026-10-26T12:10:00.000Z","type":"response_item","payload":{"type":"function_call_output","output":""#
            + String(repeating: "x", count: 2_000) + #""}}"#
        try append(path, Array(repeating: line, count: 350).joined(separator: "\n"))
    }

    @Test func failedIndexReadIsNotAnEmptyScan() async throws {
        let dir = try TemporaryDirectory()
        defer { dir.remove() }
        let empty = SessionScanner(index: try makeIndex(in: dir, []), reader: RolloutReader())
        #expect(try await empty.scanAll(now: Self.now) == SessionScan(sessions: []))

        let missing = dir.url.appending(path: "state_9.sqlite")
        let garbage = dir.url.appending(path: "state_8.sqlite")
        try Data(String(repeating: "not a database ", count: 100).utf8).write(to: garbage)
        let noTable = dir.url.appending(path: "state_7.sqlite")
        try Data().write(to: noTable) // SQLite reads an empty file as a database without tables
        for url in [missing, garbage, noTable] {
            let scanner = SessionScanner(index: ThreadIndex(databaseURL: url), reader: RolloutReader())
            await #expect(throws: ThreadIndexError.self, "\(url.lastPathComponent)") { try await scanner.scanAll(now: Self.now) }
            #expect(await scanner.scan(now: Self.now).isEmpty)
        }
        #expect(!FileManager.default.fileExists(atPath: missing.path))
    }
}

/// Records calls from the scanner's injected reader.
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []

    var values: [String] { lock.withLock { recorded } }

    func add(_ value: String) {
        lock.withLock { recorded.append(value) }
    }
}
