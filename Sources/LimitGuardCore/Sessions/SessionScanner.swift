import Foundation

/// One successful read of the thread index.
public struct SessionScan: Equatable, Sendable {
    /// Newest activity first. A desktop thread whose rollout cannot be read is kept, with its
    /// `rolloutStatus` saying so; such a Terminal thread is left out.
    public var sessions: [SessionState]
    /// Threads that exist but whose host is unknown: no originator in the index and no readable rollout.
    /// Not gone, so nothing remembered about them should be dropped.
    public var unidentifiedThreadIds: Set<String>

    public init(sessions: [SessionState], unidentifiedThreadIds: Set<String> = []) {
        self.sessions = sessions
        self.unidentifiedThreadIds = unidentifiedThreadIds
    }
}

/// Builds the state of every recent Codex Terminal and ChatGPT desktop thread from the thread index and rollout tails.
public actor SessionScanner {
    static let maxAge: TimeInterval = 8 * 24 * 3_600
    /// How far back `scanAll` looks for the threads it is asked to keep.
    static let keptMaxAge: TimeInterval = 30 * 24 * 3_600

    private let index: ThreadIndex
    private let readTail: (URL) throws -> [RolloutEvent]
    /// Reads a rollout's last real user messages (`RolloutReader.recentUserMessages`); injectable for tests.
    private let readUserMessages: (URL) throws -> [String]
    /// Language samples of waiting threads by stop. The messages before a given stop never change,
    /// even while the file keeps growing.
    private var samples: [StopKey: String] = [:]
    /// Digests by rollout path, so that an unchanged rollout is not read again.
    private var digests: [URL: (fingerprint: RolloutFingerprint, digest: RolloutDigest)] = [:]

    private struct StopKey: Hashable {
        let threadId: String
        let turnId: String
    }

    public init(index: ThreadIndex, reader: RolloutReader) {
        self.init(index: index, reader: reader, readUserMessages: { try reader.recentUserMessages(of: $0, count: LanguageSample.scanCount) })
    }

    init(
        index: ThreadIndex, reader: RolloutReader, readTail: ((URL) throws -> [RolloutEvent])? = nil,
        readUserMessages: @escaping (URL) throws -> [String]
    ) {
        self.index = index
        self.readTail = readTail ?? { try reader.tailEvents(of: $0) }
        self.readUserMessages = readUserMessages
    }

    /// Terminal threads only (see `scanAll`). An unreadable index yields no sessions.
    public func scan(now: Date) async -> [SessionState] {
        (try? scan(hosts: [.terminal], keeping: [], now: now))?.sessions ?? []
    }

    /// Terminal and desktop threads, not archived, not sub-agents, updated within 8 days. The host comes
    /// from the row's originator or else the rollout's `session_meta`. Throws when the index cannot be
    /// read, which is not the same as having no threads.
    ///
    /// The desktop chats in `kept` are looked for up to 30 days back: one that is in neither part of the
    /// result is archived, deleted or was left alone for longer than that. They are known to be desktop
    /// chats, so one without an originator or a readable rollout is still reported as one.
    public func scanAll(now: Date, keeping kept: Set<String> = []) async throws -> SessionScan {
        try scan(hosts: [.terminal, .desktop], keeping: kept, now: now)
    }

    private func scan(hosts: Set<SessionHost>, keeping kept: Set<String>, now: Date) throws -> SessionScan {
        let cutoff = now.addingTimeInterval(-Self.maxAge)
        let rows = try index.recentThreads(updatedSince: kept.isEmpty ? cutoff : now.addingTimeInterval(-Self.keptMaxAge))
            .filter { $0.updatedAt >= cutoff || kept.contains($0.id) }
        var result = SessionScan(sessions: [])
        for row in rows where !row.archived && !row.isSubagent {
            let rowHost = SessionHost(originator: row.originator)
            if row.originator != nil, rowHost.map(hosts.contains) != true { continue }

            guard let digest = try? digest(of: row.rolloutPath) else {
                if rowHost == .desktop || kept.contains(row.id) {
                    var row = row
                    row.originator = row.originator ?? SessionHost.desktopOriginator
                    var state = SessionState.build(thread: row, events: [])
                    state.rolloutStatus = RolloutReader.isCompressed(row.rolloutPath) ? .compressed : .unreadable
                    result.sessions.append(state)
                } else if rowHost == nil {
                    result.unidentifiedThreadIds.insert(row.id)
                }
                continue
            }
            var state = SessionState.build(thread: row, digest: digest)
            guard let host = SessionHost(originator: state.originator), hosts.contains(host) else { continue }
            // Only a thread still waiting on the limit needs the sample; once the owner or a continue
            // has started a turn, the tail holds the newest messages anyway.
            if case let .usageLimit(_, turnId) = state.lastStop, !state.userActivityAfterStop,
               let sample = languageSample(of: StopKey(threadId: row.id, turnId: turnId), url: row.rolloutPath) {
                state.languageSample = sample
            }
            result.sessions.append(state)
        }
        let ids = Set(rows.map(\.id))
        samples = samples.filter { ids.contains($0.key.threadId) }
        let paths = Set(rows.map(\.rolloutPath))
        digests = digests.filter { paths.contains($0.key) }
        result.sessions.sort { $0.lastActivityAt > $1.lastActivityAt }
        return result
    }

    private func digest(of url: URL) throws -> RolloutDigest {
        // Taken before reading: a write during the read makes the next scan read again.
        let fingerprint = RolloutFingerprint(of: url)
        if let fingerprint, let cached = digests[url], cached.fingerprint == fingerprint { return cached.digest }
        digests[url] = nil
        let digest = RolloutDigest(events: try readTail(url))
        if let fingerprint { digests[url] = (fingerprint, digest) }
        return digest
    }

    /// The tail rarely holds the owner's messages of a long turn, so a stopped thread's sample is
    /// read further back, once per stop.
    private func languageSample(of key: StopKey, url: URL) -> String? {
        if let cached = samples[key] { return cached }
        guard let messages = try? readUserMessages(url) else { return nil }
        let sample = LanguageSample.extract(from: messages)
        samples[key] = sample
        return sample
    }
}
