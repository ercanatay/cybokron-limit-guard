import Foundation

/// How a thread's last turn ended.
public enum StopKind: Equatable, Sendable {
    /// Finished normally, or no turn was seen to end (see `SessionState.hasFinished`).
    case none
    /// `codex_error_info == "usage_limit_exceeded"`: the only stop auto-continue acts on.
    case usageLimit(at: Date, turnId: String)
    /// Any other error (`server_overloaded`, …); never continued.
    case otherError(String)
}

/// The app a thread runs in.
public enum SessionHost: String, Codable, Sendable {
    case terminal, desktop

    static let desktopOriginator = "codex_work_desktop"

    /// The one place that maps Codex's `originator`; nil for hosts the app does not watch (`codex_exec`, …).
    public init?(originator: String?) {
        switch originator {
        case "codex-tui": self = .terminal
        case Self.desktopOriginator, "Codex Desktop": self = .desktop // the latter in older versions
        default: return nil
        }
    }

    /// An unknown value must not make the whole state file unusable.
    public init(from decoder: Decoder) throws {
        self = SessionHost(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .terminal
    }
}

/// Whether a thread's rollout could be read.
public enum RolloutStatus: Equatable, Sendable {
    case read
    /// Only `<rollout>.zst` is left, which the app cannot decode.
    case compressed
    case unreadable
}

/// What the app knows about one Codex thread, built from its index row and rollout tail.
public struct SessionState: Equatable, Sendable {
    static let usageLimitErrorInfo = "usage_limit_exceeded"
    /// Durations kept for the runaway brake (spec §7.4 needs the last 3).
    static let keptTurnDurations = 5

    public var threadId: String
    public var cwd: String
    public var originator: String?
    public var lastStop: StopKind
    /// A user message, a new turn or an aborted turn appeared after the last turn ended.
    public var userActivityAfterStop: Bool
    /// The newest turn has started and not ended. Stays true when Codex was killed in the middle of one.
    public var isTurnRunning = false
    /// The end of a turn was seen, so `lastStop` says how it ended. False while a turn has written more than
    /// the part of the rollout that is read: `lastStop` is then `.none`, but nothing is known to have finished.
    public var isOutcomeKnown = true
    public var lastActivityAt: Date
    /// Seconds from `task_started` to `task_complete` of the last turns, oldest first.
    public var lastTurnDurations: [TimeInterval]
    public var languageSample: String
    public var seenClientMessageIds: Set<String>
    /// A Terminal thread's title from the index (shown in the popover); nil when unknown. Always nil for
    /// desktop threads, whose title is mostly the owner's first message: use `name`.
    public var title: String?
    /// A desktop thread's display name (see `SessionName`); nil for Terminal threads.
    public var name: String?
    /// Who started the thread ("user", "subagent", …); nil when unknown.
    public var threadSource: String?
    public var createdAt: Date?
    /// Unless `.read`, `lastStop` and everything else from the rollout is unknown, not "finished".
    public var rolloutStatus = RolloutStatus.read

    /// The last turn that ended did so without an error.
    var hasFinished: Bool { isOutcomeKnown && lastStop == .none }

    /// Unknown originators count as Terminal, as before desktop threads existed; the scanner never yields them.
    public var host: SessionHost { SessionHost(originator: originator) ?? .terminal }

    public init(
        threadId: String, cwd: String, originator: String?, lastStop: StopKind, userActivityAfterStop: Bool,
        lastActivityAt: Date, lastTurnDurations: [TimeInterval], languageSample: String,
        seenClientMessageIds: Set<String>
    ) {
        self.threadId = threadId
        self.cwd = cwd
        self.originator = originator
        self.lastStop = lastStop
        self.userActivityAfterStop = userActivityAfterStop
        self.lastActivityAt = lastActivityAt
        self.lastTurnDurations = lastTurnDurations
        self.languageSample = languageSample
        self.seenClientMessageIds = seenClientMessageIds
    }

    /// `events` in file order (see `RolloutReader`).
    public static func build(thread: ThreadRow, events: [RolloutEvent]) -> SessionState {
        build(thread: thread, digest: RolloutDigest(events: events))
    }

    static func build(thread: ThreadRow, digest: RolloutDigest) -> SessionState {
        var state = SessionState(
            threadId: thread.id,
            cwd: thread.cwd.isEmpty ? digest.cwd ?? "" : thread.cwd,
            originator: thread.originator ?? digest.originator,
            lastStop: digest.lastStop,
            userActivityAfterStop: digest.userActivityAfterStop,
            lastActivityAt: max(thread.updatedAt, digest.lastEventAt ?? .distantPast),
            lastTurnDurations: digest.lastTurnDurations,
            languageSample: digest.languageSample,
            seenClientMessageIds: digest.clientMessageIds
        )
        state.isTurnRunning = digest.isTurnRunning
        state.isOutcomeKnown = digest.isOutcomeKnown
        switch state.host {
        case .terminal: state.title = thread.title.isEmpty ? nil : thread.title
        case .desktop: state.name = SessionName.make(name: thread.name, cwd: state.cwd)
        }
        state.threadSource = thread.threadSource
        state.createdAt = thread.createdAt
        return state
    }
}

/// What a rollout tail says about its thread, independent of the index row. Small enough to keep for
/// every recent thread.
struct RolloutDigest: Equatable {
    var cwd: String?
    var originator: String?
    var lastStop = StopKind.none
    var userActivityAfterStop = false
    var isTurnRunning = false
    var isOutcomeKnown = false
    var lastEventAt: Date?
    var lastTurnDurations: [TimeInterval] = []
    var languageSample = ""
    var clientMessageIds: Set<String> = []

    /// `events` in file order. Activity after the stop is judged by order, not time: `task_started` is
    /// written before the user message that triggers it.
    init(events: [RolloutEvent]) {
        var startedAt: [String: Date] = [:]
        var durations: [TimeInterval] = []
        var userTexts: [String] = []
        // A tail in the middle of a long turn has neither its start nor its end.
        isTurnRunning = events.contains { if case .sessionMeta = $0 { return false } else { return true } }
            && !events.contains {
                switch $0 {
                case .taskStarted, .taskComplete, .turnAborted: return true
                default: return false
                }
            }
        // It started after whatever ended before it.
        userActivityAfterStop = isTurnRunning

        for event in events {
            if let date = event.date { lastEventAt = max(date, lastEventAt ?? date) }
            switch event {
            case let .sessionMeta(_, cwd, originator, _):
                self.cwd = cwd
                self.originator = originator
            case let .taskStarted(turnId, at):
                startedAt[turnId] = at
                userActivityAfterStop = true
                isTurnRunning = true
            case let .taskComplete(turnId, at, errorInfo):
                if let started = startedAt.removeValue(forKey: turnId) {
                    durations.append(at.timeIntervalSince(started))
                }
                switch errorInfo {
                case nil: lastStop = .none
                case SessionState.usageLimitErrorInfo?: lastStop = .usageLimit(at: at, turnId: turnId)
                case let info?: lastStop = .otherError(info)
                }
                userActivityAfterStop = false
                isTurnRunning = false
                isOutcomeKnown = true
            case let .userMessage(text, _, clientMessageId):
                userTexts.append(text)
                if let clientMessageId { clientMessageIds.insert(clientMessageId) }
                userActivityAfterStop = true
            case .turnAborted:
                userActivityAfterStop = true
                isTurnRunning = false
            case .other:
                break
            }
        }
        lastTurnDurations = Array(durations.suffix(SessionState.keptTurnDurations))
        languageSample = LanguageSample.extract(from: userTexts)
    }
}

/// The name shown for a desktop thread: its own name, else its project folder, else a neutral label.
/// Never the index's `title`, which is mostly the owner's first message.
enum SessionName {
    static let maxLength = 60
    /// A product name, the same in every language.
    static let fallback = "Codex"

    static func make(name: String?, cwd: String) -> String {
        if let name = singleLine(name ?? "") { return name }
        let folder = (cwd as NSString).lastPathComponent
        return folder == "/" ? fallback : singleLine(folder) ?? fallback
    }

    /// One line of at most `maxLength` characters; nil when nothing visible is left.
    private static func singleLine(_ text: String) -> String? {
        let line = text.components(separatedBy: .whitespacesAndNewlines)
            .map { word in String(String.UnicodeScalarView(word.unicodeScalars.filter { $0.properties.generalCategory != .control })) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !line.isEmpty else { return nil }
        return line.count <= maxLength ? line : line.prefix(maxLength - 1) + "…"
    }
}
