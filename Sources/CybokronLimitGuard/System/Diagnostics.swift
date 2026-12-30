import AppKit
import Foundation
import LimitGuardCore
import UserNotifications

/// Gathers what the diagnostics checks need from the system and hands it to `DiagnosticsCore`.
/// It reads no credential (sign-in is judged from `account/rateLimits/read`), only reads
/// `~/.codex/config.toml`, and never makes macOS ask for a permission. Of ChatGPT it only looks at
/// whether it is there and open and at its versions; it sends it nothing.
enum Diagnostics {
    /// The newest Codex release Limit Guard was tested against.
    static let lastTestedCodexVersion = "0.165.0"

    /// - Parameter desktopQueueSupport: what the Engine has found out; nil until it knows.
    static func run(keepAwakeActive: Bool = false, desktopQueueSupport: Bool? = nil) async -> [DiagnosticItem] {
        let settings = try? JSONStore<Settings>(url: AppPaths.settingsURL, schemaVersion: 1).load()
        let locator = CodexLocator()
        let codex = locator.resolve(override: settings?.codexPathOverride)
        var version: String?
        var limits = LimitsProbe.notRun
        if let codex {
            version = await locator.version(of: codex)
            limits = await probeLimits(codex: codex)
        }
        return DiagnosticsCore.items(DiagnosticsCore.Inputs(
            codexVersion: version,
            codexFound: codex != nil,
            lastTestedCodexVersion: lastTestedCodexVersion,
            limits: limits,
            configText: readCodexConfig(),
            notifications: await notificationState(),
            keepAwakeActive: keepAwakeActive,
            desktop: await desktopState(
                locator: locator, queueSupport: desktopQueueSupport,
                mode: settings?.desktopMode ?? Settings.defaultDesktopMode)))
    }

    private static func desktopState(
        locator: CodexLocator, queueSupport: Bool?, mode: DesktopContinueMode
    ) async -> DiagnosticsCore.Desktop {
        let app = await AppEngineEnvironment.chatGPTStatus()
        var appVersion: String?
        var codexVersion: String?
        if app != .notInstalled {
            appVersion = await chatGPTVersion()
            if let bundled = DesktopQueueDelivery.bundledCodex() {
                codexVersion = await locator.version(of: bundled)
            }
        }
        return DiagnosticsCore.Desktop(
            app: app, appVersion: appVersion, codexVersion: codexVersion, queueSupport: queueSupport, mode: mode)
    }

    /// Read from the file, not through `Bundle`, which would keep the old version after an update.
    @MainActor
    private static func chatGPTVersion() -> String? {
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: ChatGPTApp.bundleIdentifier),
              let data = try? Data(contentsOf: app.appending(path: "Contents/Info.plist")),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return nil }
        return info["CFBundleShortVersionString"] as? String
    }

    private static func probeLimits(codex: URL) async -> LimitsProbe {
        let client = AppServerClient(
            transportFactory: { ProcessTransport(executable: codex, arguments: ["app-server"]) },
            clientName: "cybokron-limit-guard",
            clientVersion: AppInfo.version)
        let service = CodexAccountService(client: client, now: { Date() })
        defer { Task { await client.shutdown() } }
        do {
            let (_, health) = try await service.readLimits()
            return .read(health)
        } catch {
            return LimitsProbe(error: error)
        }
    }

    private static func readCodexConfig() -> String? {
        let home = ProcessInfo.processInfo.environment["CODEX_HOME"]
            ?? (NSHomeDirectory() as NSString).appendingPathComponent(".codex")
        return try? String(contentsOfFile: (home as NSString).appendingPathComponent("config.toml"), encoding: .utf8)
    }

    private static func notificationState() async -> PermissionState {
        guard Bundle.main.bundleIdentifier != nil else { return .unavailable }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral: return .granted
        case .denied: return .denied
        case .notDetermined: return .notDetermined
        @unknown default: return .unavailable
        }
    }
}
