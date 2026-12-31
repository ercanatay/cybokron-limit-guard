import Foundation

/// One ChatGPT desktop chat as a row of the popover's "ChatGPT desktop" list and of the All Chats window.
public struct DesktopChatRow: Equatable, Sendable, Identifiable {
    public enum State: Equatable, Sendable {
        /// Nothing waits on the limit.
        case idle
        /// Waits on the limit and is ticked.
        case waitingGuarded
        /// The continue waits in the chat's queue, from where it can still be taken back.
        case queued
        /// "Continue now" waits until another session in the chat's folder is done.
        case waitingForFolder
        /// The continue left the queue; its turn has not shown up yet.
        case confirming
        /// The continue was not confirmed in time and is never resent on its own: "Send again".
        case unconfirmed
        /// Ticked, but this stop is not continued on its own any more.
        case settled
        /// Waits on the limit, but is not ticked.
        case waitingNotGuarded
        /// How the chat ended isn't known, so only the owner can continue it.
        case manualOnly
    }

    public var id: String { threadId }
    public var threadId: String
    /// One line of at most 60 characters.
    public var name: String
    /// The project folder with `~` for the home folder; nil for a chat without a project.
    public var folder: String?
    public var lastActivityAt: Date
    public var isGuarded: Bool
    public var state: State
}

public enum DesktopChatsPresentation {
    /// The popover lists at least this many of the latest chats.
    static let recentCount = 5

    /// The section is left out while desktop chats are turned off or not watched. `mode` comes from the
    /// settings, so turning them off hides it before the Engine's next tick.
    public static func isVisible(mode: DesktopContinueMode, watchesDesktop: Bool) -> Bool {
        mode != .off && watchesDesktop
    }

    /// `threads` as the Engine publishes them, in the same order (newest activity first).
    public static func rows(threads: [EngineDesktopThread]) -> [DesktopChatRow] {
        threads.map { thread in
            let state: DesktopChatRow.State
            switch thread.status {
            case .idle: state = .idle
            case .waiting:
                switch thread.continueStatus {
                case .queued: state = .queued
                case .waitingForFolder: state = .waitingForFolder
                case .confirming: state = .confirming
                case .unconfirmed: state = .unconfirmed
                case .settled: state = thread.isGuarded ? .settled : .waitingNotGuarded
                case nil: state = thread.isGuarded ? .waitingGuarded : .waitingNotGuarded
                }
            case .unknown: state = .manualOnly
            }
            let cwd = thread.cwd ?? ""
            return DesktopChatRow(
                threadId: thread.threadId, name: SessionName.make(name: thread.name, cwd: cwd),
                folder: TabMatcher.isProjectless(cwd) ? nil : (cwd as NSString).abbreviatingWithTildeInPath,
                lastActivityAt: thread.lastActivityAt, isGuarded: thread.isGuarded, state: state)
        }
    }

    /// The popover's rows: guarded chats, chats waiting on the limit and the latest ones. The order is
    /// kept, so a row doesn't jump when it is ticked.
    public static func popoverRows(threads: [EngineDesktopThread]) -> [DesktopChatRow] {
        rows(threads: threads).enumerated()
            .filter { index, row in
                index < recentCount || row.isGuarded || (row.state != .idle && row.state != .manualOnly)
            }
            .map(\.element)
    }

    /// The rows whose name or folder has every word of `query`, whatever the case and accents.
    public static func search(_ rows: [DesktopChatRow], query: String) -> [DesktopChatRow] {
        let words = folded(query).split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return rows }
        return rows.filter { row in
            let text = folded("\(row.name) \(row.folder ?? "")")
            return words.allSatisfy { text.contains($0) }
        }
    }

    /// Dotless ı is a letter of its own, not an accented i, so folding alone would keep "ışık" from
    /// matching "ISIK".
    private static func folded(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .replacingOccurrences(of: "ı", with: "i")
    }

    /// The one line of text under a row.
    public enum Note: Equatable, Sendable {
        case none
        case continuesAutomatically
        case pausedResumeContinues
        case autoContinueOff
        /// It continues once ChatGPT is open.
        case appClosed
        /// The owner is told when the limit is back; nothing is sent.
        case notifyOnly
        /// The owner has to continue it.
        case manualOnly
        case waitingNotGuarded
        case queued
        case waitingForFolder
        case confirming
        case unconfirmed
        case settled
    }

    /// What a row says about itself. `isSupported`: whether this ChatGPT takes continues, nil until known.
    /// `limitIsBack`: the last limits read allows ordinary usage.
    public static func note(
        state: DesktopChatRow.State, mode: DesktopContinueMode, isSupported: Bool?, limitIsBack: Bool,
        appIsRunning: Bool, paused: Bool, autoContinue: Bool
    ) -> Note {
        switch state {
        case .idle: return .none
        case .manualOnly: return .manualOnly
        case .waitingNotGuarded: return .waitingNotGuarded
        case .queued: return .queued
        case .waitingForFolder: return .waitingForFolder
        case .confirming: return .confirming
        case .unconfirmed: return .unconfirmed
        case .settled: return .settled
        case .waitingGuarded:
            guard sends(mode: mode, isSupported: isSupported) else { return limitIsBack ? .manualOnly : .notifyOnly }
            if !autoContinue { return .autoContinueOff }
            if paused { return .pausedResumeContinues }
            return appIsRunning ? .continuesAutomatically : .appClosed
        }
    }

    /// Whether anything is ever sent to a chat; without it the app only notifies (D42).
    public static func sends(mode: DesktopContinueMode, isSupported: Bool?) -> Bool {
        mode == .automatic && isSupported != false
    }

    /// The button of a row.
    public enum Action: Equatable, Sendable {
        /// Continues by hand, once the limit is back.
        case continueNow
        /// The same message again.
        case sendAgain
        /// Takes the message back out of the queue, or the request for it back.
        case cancel
    }

    /// Nil where nothing can be sent. A ticked chat gets "Continue now" once the limit is back, to skip the
    /// countdown, a pause or a turned-off auto-continue.
    public static func action(
        state: DesktopChatRow.State, mode: DesktopContinueMode, isSupported: Bool?, limitIsBack: Bool
    ) -> Action? {
        if state == .queued || state == .waitingForFolder { return .cancel }
        guard sends(mode: mode, isSupported: isSupported) else { return nil }
        switch state {
        case .waitingNotGuarded, .settled: return .continueNow
        case .waitingGuarded: return limitIsBack ? .continueNow : nil
        case .unconfirmed: return .sendAgain
        case .idle, .queued, .waitingForFolder, .confirming, .manualOnly: return nil
        }
    }

    /// What VoiceOver reads for a row's checkbox: the chat's name first, then the texts shown with it.
    public static func accessibilityLabel(name: String, details: [String]) -> String {
        ([name] + details).filter { !$0.isEmpty }.joined(separator: ", ")
    }
}
