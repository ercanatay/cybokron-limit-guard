import AppKit
import LimitGuardCore
import OSLog

/// The Engine's view of the system: Codex tabs from `ps`/`lsof`, the ChatGPT app, notifications, keep-awake.
struct AppEngineEnvironment: EngineEnvironment {
    private static let logger = Logger(subsystem: "com.cybokron.limitguard", category: "environment")

    let lister = CodexProcessLister()
    let notifier: Notifier
    let keepAwake: KeepAwake

    func terminalTabs() async -> [TerminalTab]? {
        await lister.listTabs()
    }

    func notify(_ note: EngineNote) async {
        await notifier.post(note)
    }

    func setKeepAwake(_ on: Bool) async {
        await keepAwake.set(on)
    }

    func desktopApp() async -> DesktopAppStatus {
        await Self.chatGPTStatus()
    }

    /// Also used by the diagnostics.
    @MainActor
    static func chatGPTStatus() -> DesktopAppStatus {
        ChatGPTApp.status(
            isRunning: { id in
                NSRunningApplication.runningApplications(withBundleIdentifier: id).contains { !$0.isTerminated }
            },
            isInstalled: { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil })
    }

    @MainActor
    func wakeDesktopThread(_ threadId: String) async {
        // Opening the link would start a closed ChatGPT (D39).
        let copies = NSRunningApplication.runningApplications(withBundleIdentifier: ChatGPTApp.bundleIdentifier)
            .filter { !$0.isTerminated }.compactMap(\.bundleURL)
        // The copy whose Codex the message was queued with, not whichever is the default for the link.
        guard let url = ChatGPTApp.wakeURL(threadId: threadId), let app = ChatGPTApp.copyWithQueue(among: copies) else { return }
        // Without this ChatGPT would come to the front (S8).
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        do {
            _ = try await NSWorkspace.shared.open([url], withApplicationAt: app, configuration: configuration)
        } catch {
            Self.logger.error("ChatGPT chat not woken: \(String(describing: error), privacy: .public)")
        }
    }
}
