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

extension EngineNote {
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
