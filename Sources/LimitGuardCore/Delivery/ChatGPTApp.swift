import Foundation

/// The ChatGPT desktop app, as far as Limit Guard deals with it: whether it is there, and the link to
/// one of its Codex chats. The system calls are passed in, so nothing here touches the real app.
public enum ChatGPTApp {
    public static let bundleIdentifier = "com.openai.codex"

    /// Only looks: the app is never started or quit to find out.
    public static func status(isRunning: (String) -> Bool, isInstalled: (String) -> Bool) -> DesktopAppStatus {
        // Asked first: a running copy counts also when Launch Services doesn't know where it is.
        if isRunning(bundleIdentifier) { return .running }
        return isInstalled(bundleIdentifier) ? .notRunning : .notInstalled
    }

    /// `codex://threads/<uuid>`; nil unless `threadId` is exactly a UUID. The link is built from the
    /// parsed UUID, never from the text itself.
    public static func chatURL(threadId: String) -> URL? {
        canonicalId(threadId).flatMap { URL(string: "codex://threads/\($0)") }
    }

    /// `codex://threads/wake/<uuid>`, under the same rule: ChatGPT loads the chat in the background when its
    /// queue holds a message (spike S8).
    public static func wakeURL(threadId: String) -> URL? {
        canonicalId(threadId).flatMap { URL(string: "codex://threads/wake/\($0)") }
    }

    /// Of several running copies, the one that holds the Codex `DesktopQueueDelivery` runs; else the first.
    public static func copyWithQueue(among bundles: [URL]) -> URL? {
        bundles.first { CodexLocator.chatGPTPath.hasPrefix($0.standardizedFileURL.path + "/") } ?? bundles.first
    }

    private static func canonicalId(_ threadId: String) -> String? {
        guard let uuid = UUID(uuidString: threadId) else { return nil }
        let id = uuid.uuidString.lowercased()
        return id == threadId.lowercased() ? id : nil
    }

    /// Opens the chat with `open`; false, and `open` isn't called, when `threadId` is no UUID.
    @discardableResult
    public static func openChat(threadId: String, using open: (URL) -> Bool) -> Bool {
        guard let url = chatURL(threadId: threadId) else { return false }
        return open(url)
    }
}
