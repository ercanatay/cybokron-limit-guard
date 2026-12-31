/// The button on a notification. The raw value is the action's identifier in macOS.
public enum NotificationAction: String, CaseIterable, Sendable {
    case cancelCountdown = "limitguard.countdown.cancel"
    /// On an unconfirmed continue (D24).
    case sendAgain = "limitguard.unconfirmed.sendAgain"
    /// On a ChatGPT desktop chat that waits for its owner, or for ChatGPT to be opened.
    case openChat = "limitguard.desktopReady.openChat"

    /// The notification category that shows this button.
    public var category: String {
        switch self {
        case .cancelCountdown: return "limitguard.countdown"
        case .sendAgain: return "limitguard.unconfirmed"
        case .openChat: return "limitguard.desktopReady"
        }
    }
}

/// What a notification's button acts on, as carried by the notification itself. It may be pressed much later.
public struct NotificationTarget: Equatable, Sendable {
    private static let threadIdKey = "threadId", turnIdKey = "turnId"

    public var threadId: String
    /// The stop a countdown was about; nil for the other notes.
    public var turnId: String?

    public init?(_ note: EngineNote) {
        guard let threadId = note.threadId else { return nil }
        self.threadId = threadId
        if case let .continueCountdown(_, turnId, _) = note { self.turnId = turnId }
    }

    public init?(userInfo: [AnyHashable: Any]) {
        guard let threadId = userInfo[Self.threadIdKey] as? String else { return nil }
        self.threadId = threadId
        turnId = userInfo[Self.turnIdKey] as? String
    }

    public var userInfo: [String: String] {
        var info = [Self.threadIdKey: threadId]
        info[Self.turnIdKey] = turnId
        return info
    }
}

extension EngineNote {
    /// The session's countdown is over with this note: sent, skipped, stopped or waiting for ChatGPT.
    var endsCountdown: Bool {
        switch self {
        case .continueSent, .continueSkipped, .unconfirmed, .loopStopped, .runawayStopped, .desktopClosed: return true
        default: return false
        }
    }

    /// The identifier of this note's notification; nil for one that never replaces another. A session has at
    /// most one countdown notification, and sessions never share one: its Cancel would be lost.
    public var notificationIdentifier: String? {
        guard case let .continueCountdown(threadId, _, _) = self else { return nil }
        return Self.countdownIdentifier(threadId)
    }

    /// The countdown notification that is to go when this note is shown.
    public var endedCountdownIdentifier: String? { endsCountdown ? threadId.map(Self.countdownIdentifier) : nil }

    /// Thread ids are unique over Terminal sessions and ChatGPT chats.
    private static func countdownIdentifier(_ threadId: String) -> String { "limitguard.countdown.\(threadId)" }

    /// The button this note's notification has; it acts on the note's `threadId`.
    public var action: NotificationAction? {
        switch self {
        case .continueCountdown: return .cancelCountdown
        case .unconfirmed: return .sendAgain
        case .desktopReady, .desktopClosed: return .openChat
        default: return nil
        }
    }
}
