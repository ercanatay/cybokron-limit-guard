import AppKit
import Combine
import LimitGuardCore

/// The menu-bar item with its popover, the windows, the Engine, and the single-copy handoff.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: StatusItemController?
    private var secondCopyHandoff: SecondCopyHandoff?
    private var handedOffURLs = false
    /// `cybokronlimitguard://` URLs that arrived before the status item existed.
    private var pendingURLs: [URL] = []
    private let updater = AutoUpdater()
    private lazy var updateWindow = UpdateWindowController(updater: updater)
    private lazy var aboutWindow = AboutWindowController()
    private lazy var diagnosticsWindow = DiagnosticsWindowController(
        desktopQueueSupport: { [weak self] in self?.engineHost.engine?.desktopQueueSupport }
    )
    private lazy var activityWindow = ActivityWindowController(
        load: { (try? ActivityLog(url: AppPaths.activityURL).entries()) ?? [] },
        clear: { try? ActivityLog(url: AppPaths.activityURL).clear() }
    )
    private lazy var chartWindow = UsageChartWindowController(load: {
        #if DEBUG
        if ScreenshotMode.isActive { return ScreenshotMode.chartContent() }
        #endif
        return await StoredChartFeed.load()
    })
    private var desktopChatsWindow: DesktopChatsWindowController?
    private let settingsStore = JSONStore<Settings>(url: AppPaths.settingsURL, schemaVersion: 1)
    private lazy var settingsWindow = SettingsWindowController(
        store: settingsStore,
        updater: updater,
        runDiagnostics: { [weak self] in self?.diagnosticsWindow.show() }
    )

    private lazy var engineHost = EngineHost(settingsStore: settingsStore)
    private var subscriptions = Set<AnyCancellable>()
    /// `applicationShouldTerminate` has answered "later" and still owes its reply.
    private var isTerminating = false

    func applicationWillFinishLaunching(_ notification: Notification) {
        #if DEBUG
        // Runs beside an installed copy without handing anything over to it.
        if ScreenshotMode.isActive { return }
        #endif
        // Decided before any URL arrives, so a second copy never handles one itself.
        secondCopyHandoff = SecondCopyHandoff.toOlderRunningCopy()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let handoff = secondCopyHandoff {
            if !handedOffURLs { handoff.handOff([]) }
            return
        }
        #if DEBUG
        let screenshot = ScreenshotMode.isActive
        #else
        let screenshot = false
        #endif
        updater.showWindow = { [weak self] in self?.updateWindow.show() }
        updater.closeWindow = { [weak self] in self?.updateWindow.close() }
        updater.isWindowShown = { [weak self] in self?.updateWindow.window?.isVisible ?? false }
        if !screenshot { updater.start() }

        let store = settingsStore
        let item = StatusItemController(
            actions: PopoverActions(
                showSettings: { [weak self] in self?.settingsWindow.show() },
                showActivity: { [weak self] in self?.activityWindow.show() },
                showChart: { [weak self] in self?.chartWindow.show() },
                showAbout: { [weak self] in self?.aboutWindow.show() },
                showDesktopChats: { [weak self] in self?.showDesktopChats() },
                resetSettings: { SettingsReset.run(store: store) },
                openDesktopChat: { [weak self] in self?.engineHost.openDesktopChat(threadId: $0) }
            ),
            notifier: engineHost.notifier,
            loadSettings: { (try? store.load()?.clamped()) ?? Settings() },
            settingsStatus: { SettingsRecovery.status(of: store) }
        )
        statusItem = item
        // The "Show percentage in menu bar" setting takes effect at once.
        NotificationCenter.default.publisher(for: .limitGuardSettingsChanged)
            .receive(on: DispatchQueue.main)
            .sink { [weak item] _ in item?.settingsChanged() }
            .store(in: &subscriptions)

        #if DEBUG
        if screenshot {
            startScreenshotScene()
            return
        }
        #endif
        // After launch has finished, so the modal notice doesn't hold it up.
        engineHost.onChange = { [weak self] in self?.updateEngineStatus() }
        DispatchQueue.main.async { [weak self, settingsStore] in
            guard LegalNoticeWindow.runAtLaunch(store: settingsStore) else { return }
            Task { await self?.engineHost.start() }
        }
        let early = pendingURLs
        pendingURLs = []
        early.forEach(handle)
    }

    /// Quitting first takes back a message that waits in a ChatGPT chat's queue, for at most 3 s. Whoever
    /// calls `NSApp.terminate` must not do it from the main queue (a `Task`, `DispatchQueue.main`), which
    /// stands still during "later"; use `RunLoop.main.perform`.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard secondCopyHandoff == nil, !isTerminating else { return .terminateNow }
        // Right here, not in the task: should that never run, the next launch still knows what to take back.
        engineHost.beginTermination()
        guard engineHost.hasQueuedMessages else { return .terminateNow }
        isTerminating = true
        Task { @MainActor in
            await engineHost.prepareForTermination(timeout: .milliseconds(2500))
            finishTermination()
        }
        // Runs whatever the main queue does, so quitting never hangs.
        let deadline = Timer(timeInterval: 3, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.finishTermination() }
        }
        RunLoop.main.add(deadline, forMode: .common)
        RunLoop.main.add(deadline, forMode: .modalPanel)
        return .terminateLater
    }

    private func finishTermination() {
        guard isTerminating else { return }
        isTerminating = false
        NSApp.reply(toApplicationShouldTerminate: true)
    }

    func applicationWillTerminate(_ notification: Notification) {
        // A second copy started nothing; the copy that runs owns the files.
        guard secondCopyHandoff == nil else { return }
        engineHost.stop()
    }

    /// Opening the app again (Finder, `open -a`, a second copy handing over) shows the popover.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        statusItem?.show()
        return false
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        if let secondCopyHandoff {
            handedOffURLs = true
            secondCopyHandoff.handOff(urls)
            return
        }
        guard statusItem != nil else {
            pendingURLs += urls
            return
        }
        urls.forEach(handle)
    }

    /// `cybokronlimitguard://settings` opens Settings; any other path of the scheme shows the popover.
    private func handle(_ url: URL) {
        guard url.scheme?.lowercased() == "cybokronlimitguard" else { return }
        if url.host?.lowercased() == "settings" {
            settingsWindow.show()
        } else {
            statusItem?.show()
        }
    }

    private func showDesktopChats() {
        guard let model = statusItem?.model else { return }
        let window = desktopChatsWindow ?? DesktopChatsWindowController(model: model)
        desktopChatsWindow = window
        window.show()
    }

    #if DEBUG
    /// `ScreenshotMode`: the Engine on made-up data, then the scene's window.
    private func startScreenshotScene() {
        guard let scene = ScreenshotMode.scene, let statusItem else { return }
        ScreenshotMode.applyAppearance()
        let engine = ScreenshotMode.makeEngine()
        engine.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak statusItem, weak engine] _ in statusItem?.update(engine: engine, codexFound: true) }
            .store(in: &subscriptions)
        statusItem.update(engine: engine, codexFound: true)
        engine.start()
        DispatchQueue.main.async { [self] in
            switch scene {
            case .popover:
                // Once the first tick has published the countdown and the tabs.
                Task { @MainActor in
                    var waited = 0
                    while engine.nextAction == nil || engine.tabs.isEmpty, waited < 100 {
                        try? await Task.sleep(for: .milliseconds(50))
                        waited += 1
                    }
                    ScreenshotMode.showBackdrop()
                    let window = statusItem.showForScreenshot(dark: ScreenshotMode.isDark)
                    ScreenshotMode.announce({ window })
                }
            case .settingsGeneral, .settingsContinue, .settingsResets:
                settingsWindow.show()
                ScreenshotMode.announce({ [weak self] in self?.settingsWindow.window })
            case .activity:
                // After the Engine's first tick has logged its notes.
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [self] in
                    activityWindow.show()
                    ScreenshotMode.announce({ [weak self] in self?.activityWindow.window })
                }
            case .chart:
                chartWindow.show()
                ScreenshotMode.announce({ [weak self] in self?.chartWindow.window })
            case .about:
                aboutWindow.show()
                ScreenshotMode.announce({ [weak self] in self?.aboutWindow.window })
            case .notice:
                ScreenshotMode.showBackdrop()
                ScreenshotMode.announce({ NSApp.modalWindow })
                LegalNoticeWindow.runAtLaunch(store: settingsStore)
            }
        }
    }
    #endif

    private func updateEngineStatus() {
        statusItem?.update(engine: engineHost.engine, codexFound: engineHost.codexFound)
    }
}
