import Foundation
import OSLog

/// Orchestrates limit polling, session scanning, auto-continue and reset spending (spec §5, §7, §8).
///
/// Everything happens in `tick()`; `start()` only runs it on a timer. Public operations are serialised,
/// so a tick, a manual continue and a manual spend never interleave across their `await`s. The Engine
/// is the only writer of `state.json`, `activity.json`, `usage-history.json` and the reset ledger; it
/// only reads the settings.
@MainActor
public final class Engine: ObservableObject {
    public struct Dependencies {
        public var clock: EngineClock
        public var environment: EngineEnvironment
        /// Reads and consume over the private stdio `codex app-server`.
        public var account: CodexAccountService
        public var sessions: SessionSource
        /// Delivery over the shared daemon (`AppServerDelivery`).
        public var delivery: EngineDelivery
        /// Delivery to ChatGPT desktop chats (`DesktopQueueDelivery`); without one they only notify.
        public var desktopDelivery: DesktopDelivery?
        public var dataDirectory: URL
        /// Read before every tick; an unreadable file must give defaults (notice not accepted: no actions).
        public var settings: @MainActor () -> Settings
        /// `codex --version`, recorded in every activity entry.
        public var codexVersion: String?
        /// The reset executor's wait between consume retries.
        public var resetSleeper: @Sendable (Duration) async -> Void

        public init(
            clock: EngineClock, environment: EngineEnvironment, account: CodexAccountService,
            sessions: SessionSource, delivery: EngineDelivery, desktopDelivery: DesktopDelivery? = nil, dataDirectory: URL,
            settings: @escaping @MainActor () -> Settings, codexVersion: String? = nil,
            resetSleeper: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
        ) {
            self.clock = clock
            self.environment = environment
            self.account = account
            self.sessions = sessions
            self.delivery = delivery
            self.desktopDelivery = desktopDelivery
            self.dataDirectory = dataDirectory
            self.settings = settings
            self.codexVersion = codexVersion
            self.resetSleeper = resetSleeper
        }
    }

    public static let stateFileName = "state.json"
    public static let activityFileName = "activity.json"
    public static let usageHistoryFileName = "usage-history.json"
    public static let ledgerFileName = "reset-ledger.json"

    static let scanInterval: TimeInterval = 30
    /// A continue must show up in the rollout within this time (D24).
    nonisolated static let confirmWindow: TimeInterval = 120
    static let keepAwakeMaxWait: TimeInterval = 6 * 3600
    static let shortTurn: TimeInterval = 60
    static let stillReachedAfter: TimeInterval = 3600
    static let ledgerMaxAge: TimeInterval = 24 * 3600
    static let pendingMaxAge: TimeInterval = 24 * 3600
    static let usageRefresh: TimeInterval = 3600
    static let freshRead: TimeInterval = 30
    /// How often ChatGPT is asked again whether it has a thread queue.
    static let queueProbeInterval: TimeInterval = 3600

    private nonisolated static let logger = Logger(subsystem: "com.cybokron.limitguard", category: "Engine")

    @Published public private(set) var snapshot: AccountSnapshot?
    @Published public private(set) var health: ProtocolHealth = .full
    @Published public private(set) var sessions: [SessionState] = []
    @Published public private(set) var tabs: [EngineTab] = []
    /// Recent and guarded ChatGPT desktop chats, newest activity first.
    @Published public private(set) var desktopThreads: [EngineDesktopThread] = []
    /// False while desktop chats are turned off or ChatGPT isn't installed: there is no list to show.
    @Published public private(set) var watchesDesktop = false
    /// Whether ChatGPT was open at the last look; false while desktop chats are not watched.
    @Published public private(set) var desktopAppIsRunning = false
    /// Whether this ChatGPT can be sent continues; nil until it is known. False means notify only (D42).
    @Published public private(set) var desktopQueueSupport: Bool?
    @Published public private(set) var nextAction: NextAction?
    @Published public private(set) var forecast = EngineForecast()
    @Published public private(set) var usage: UsageReport?
    @Published public private(set) var isPaused = false
    /// Why the last limits read failed; the snapshot shown is then older and closes the gate.
    @Published public private(set) var readError: String?
    /// The same failure by kind (not signed in, unreachable, other); nil after a successful read.
    @Published public private(set) var readFailure: LimitsReadFailure?

    private struct Countdown {
        var threadId: String
        var turnId: String
        var text: String
        var until: Date
        var target: GuardTarget
        /// The Codex TUI's pid in a Terminal tab.
        var pid: Int32?
    }

    private struct ContinueTarget {
        var threadId: String
        var turnId: String
        var text: String
    }

    private struct FailedAdd {
        var turnId: String
        var count: Int
        var retryAt: Date
    }

    private final class ManualContinue {
        let threadId: String
        var isCancelled = false

        init(threadId: String) { self.threadId = threadId }
    }

    private struct ToldCountdown {
        var turnId: String
        var toldAt: Date
        /// When the latest one ended, told or not.
        var until: Date
    }

    private enum FolderUse {
        case free
        /// Another session works in the folder, or is about to.
        case busy
        /// Only a message is in the way that couldn't be taken back out of a queue.
        case stuck
    }

    private let dependencies: Dependencies
    private let stateStore: JSONStore<AppState>
    private let activity: ActivityLog
    private let history: UsageHistory
    /// The only ledger and executor of the process (spec §8.3).
    private let ledger: ResetLedger
    private let executor: ResetExecutor

    private var state = AppState()
    /// `state.json` could not be read (newer version or broken): it is never overwritten, nothing acts.
    private var stateUnusable = false
    private var settings = Settings()
    private var bootstrapped = false
    /// Guards without a pid were dropped from the loaded state; the file still has them.
    private var legacyTabsDropped = false
    /// A spend ended with an unknown result: no automatic spend until relaunch.
    private var autoSpendBlocked = false
    private var lastGate: Bool?
    /// The limit came back and the owner was not told yet.
    private var limitIsBackUntold = false
    private var readOnlyReason: String?
    private var lastReadAttemptAt: Date?
    private var nextLimitsReadAt = Date.distantPast
    private var lastUsageAttemptAt: Date?
    private var lastScanAt: Date?
    private var historySamples: [UsageSample]?
    private var currentTabs: [TerminalTab] = []
    /// threadId → cwd of the daemon's loaded threads; nil when the daemon could not be reached.
    private var loadedCwds: [String: String]?
    private var mapping: [TabRef: String] = [:]
    /// The desktop chats of the last scan that could read the index.
    private var desktopSessions: [SessionState] = []
    /// The same by thread id, but nil when the last scan failed or left them out: then nothing is known.
    private var scannedDesktop: [String: SessionState]?
    private var lastDesktopApp: DesktopAppStatus?
    private var lastQueueProbeAt: Date?
    /// Client message id → when its queue was last asked.
    private var queueLooks: [UUID: Date] = [:]
    /// Adds to a chat's queue that failed and changed nothing, by thread id. Forgotten on relaunch.
    private var failedAdds: [String: FailedAdd] = [:]
    /// The countdowns of desktop chats the owner was told about, by thread id. One that starts over right
    /// away, as after a failed limits read, isn't told again. Dropped by whatever ends a countdown for longer.
    private var countdownTold: [String: ToldCountdown] = [:]
    /// "Continue now" for a desktop chat whose folder another session is using: thread id → turn id.
    /// Forgotten on relaunch.
    private var folderWaits: [String: String] = [:]
    /// Every "Continue now" from its click until its message is written down, or waits in `folderWaits`.
    private var manualContinues: [ManualContinue] = []
    /// Since when ChatGPT is neither installed nor found by the delivery.
    private var desktopAppMissingSince: Date?
    /// The app is quitting: nothing is sent any more.
    private var isTerminating = false
    /// A continue went out since the last limits read.
    private var sentSinceRead = false
    private var countdown: Countdown?
    /// The thread whose continue is being delivered right now.
    private var sendingThread: String?
    private var nextContinue: ContinueTarget?
    private var waitsForContinue = false
    private var wantAwake = false
    private var keepAwakeOn = false
    private var notedKeys: Set<String> = []
    /// Stops (thread|turn) that already had their extra read.
    private var forcedReadStops: Set<String> = []
    private var unconfirmedNoted: Set<UUID> = []
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var loop: Task<Void, Never>?
    private var sleeper: Task<Void, Error>?

    public init(_ dependencies: Dependencies) {
        self.dependencies = dependencies
        let dir = dependencies.dataDirectory
        stateStore = JSONStore(url: dir.appending(path: Self.stateFileName), schemaVersion: 1)
        activity = ActivityLog(url: dir.appending(path: Self.activityFileName))
        history = UsageHistory(url: dir.appending(path: Self.usageHistoryFileName))
        ledger = ResetLedger(store: JSONStore(url: dir.appending(path: Self.ledgerFileName), schemaVersion: 1))
        let clock = dependencies.clock
        executor = ResetExecutor(
            service: dependencies.account, ledger: ledger, now: { clock.now },
            sleeper: dependencies.resetSleeper, log: { Self.logger.notice("\($0, privacy: .public)") })
        do {
            let loaded = try stateStore.load() ?? AppState()
            state = loaded
            // Guards from before they were bound to the Codex process can't be told apart from a new
            // tab on the same tty: they are dropped (saved at bootstrap).
            state.guardedTabs.removeAll { $0.ref.pid == nil }
            state.untickedTabs.removeAll { $0.pid == nil }
            legacyTabsDropped = state != loaded
            isPaused = state.paused
        } catch {
            Self.logger.error("state.json unusable: \(String(describing: error), privacy: .public)")
            stateUnusable = true
        }
    }

    private var now: Date { dependencies.clock.now }

    // MARK: - Public operations

    /// Runs `tick()` on the polling cadence until `stop()`.
    public func start() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            await self?.bootstrap()
            while !Task.isCancelled {
                guard let engine = self else { return }
                await engine.tick()
                let wake = engine.nextWake()
                let clock = engine.dependencies.clock
                let sleeper = Task { try await clock.sleep(until: wake) }
                engine.sleeper = sleeper
                _ = await sleeper.result
            }
        }
    }

    public func stop() {
        loop?.cancel()
        sleeper?.cancel()
        loop = nil
    }

    /// A message of ours may still wait in a desktop chat's queue, so quitting needs `prepareForTermination`.
    public var hasQueuedMessages: Bool {
        state.pendingDeliveries.contains { $0.mayBeQueued && $0.withdrawnAt == nil }
    }

    /// Nothing is sent or spent from here on, by a tick that is still running neither, and the wish to take
    /// back what waits in the desktop chats' queues is saved: whatever happens next, the next launch knows.
    /// There is no way back.
    public func beginTermination() {
        isTerminating = true
        stop()
        for pending in state.pendingDeliveries where pending.canBeWithdrawn {
            requestWithdrawal(pending.clientMessageId, .quit)
        }
    }

    /// Stops for good and takes back what waits in the desktop chats' queues: with the app gone nobody would
    /// withdraw it, and ChatGPT could send it days later without a look at the limits. Returns within
    /// `timeout`; false when something may still be queued, which the next launch then takes back. A stop whose
    /// message is taken back for this isn't continued again.
    @discardableResult
    public func prepareForTermination(timeout: Duration) async -> Bool {
        beginTermination()
        guard hasQueuedMessages else { return true }
        return await withCheckedContinuation { continuation in
            let answer = FirstAnswer(continuation)
            // Not in line behind a tick, which may be waiting on a slow server.
            let work = Task {
                await self.withdrawBeforeQuitting()
                answer.give(!self.hasQueuedMessages)
            }
            Task {
                try? await Task.sleep(for: timeout)
                work.cancel()
                answer.give(false)
            }
        }
    }

    private func withdrawBeforeQuitting() async {
        // An add on its way has to come back first.
        while let sending = sendingThread, !Task.isCancelled,
              state.pendingDeliveries.contains(where: { $0.isDesktop && $0.threadId == sending }) {
            try? await Task.sleep(for: .milliseconds(20))
        }
        // Side by side: one that hangs doesn't hold up the others.
        await withTaskGroup(of: Void.self) { group in
            for pending in state.pendingDeliveries where pending.mayBeQueued && pending.withdrawnAt == nil {
                group.addTask { await self.watchQueued(pending.clientMessageId, now: true) }
            }
        }
    }

    /// Ticks now instead of at the next scheduled time (after wake from sleep, a settings change, …).
    public func wake() {
        sleeper?.cancel()
    }

    /// The launch work: expire stale ledger entries, then resume a pending consume. Runs once; the
    /// first tick runs it when `start()` did not.
    public func bootstrap() async {
        await exclusive { await self.runBootstrap() }
    }

    public func tick() async {
        await exclusive { await self.runTick() }
    }

    /// Cancels the countdown or the scheduled continue; that stop is not continued automatically again.
    /// Acts only on the continue the next action shows. Once its send has started, the cancel changes
    /// nothing and the activity log says the message was already sent, except for a ChatGPT desktop chat:
    /// its message is taken back out of the queue unless ChatGPT was faster.
    public func cancelNextAction() {
        guard let target = nextContinue else {
            let queued = state.pendingDeliveries.filter { $0.canBeCancelled && (sendingThread ?? $0.threadId) == $0.threadId }
            if let thread = queued.max(by: { $0.sentAt < $1.sentAt })?.threadId ?? sendingThread
                ?? manualContinues.last(where: { !$0.isCancelled })?.threadId {
                cancelContinue(threadId: thread)
            }
            return
        }
        cancelContinue(threadId: target.threadId)
    }

    /// Cancels the continue of one session, wherever it stands: scheduled, counting down, waiting for
    /// something or still in a ChatGPT desktop chat's queue. The owner may press Cancel on a notification
    /// whose countdown is over, so it counts whenever the session is still on a stop. That notification names
    /// its stop with `turnId`, and does nothing about a later one. Never touches another session's.
    public func cancelContinue(threadId: String, turnId: String? = nil) {
        if let turnId, turnId != continuedTurn(of: threadId) { return }
        let requests = manualContinues.filter { $0.threadId == threadId && !$0.isCancelled }
        for request in requests { request.isCancelled = true }
        // One entry in the activity log, whatever else it ends.
        let isLogged = endFolderWait(threadId)
        let pending = state.pendingDeliveries.first { $0.threadId == threadId }
        if let target = scheduledTarget(of: threadId) {
            endStop(target, isLogged: isLogged)
        } else if let pending, pending.canBeCancelled {
            requestWithdrawal(pending.clientMessageId, .cancelled)
        } else if let pending, sendingThread == threadId || (requests.isEmpty && !isLogged) {
            if !pending.mayBeQueued {
                noteTooLateToCancel(pending)
            } else if pending.withdrawal != .cancelled {
                // Its removal is under way for another reason, and is answered as a cancel now.
                requestWithdrawal(pending.clientMessageId, .cancelled)
            }
        } else if let stop = knownStop(of: threadId), state.settledStops[threadId] != stop.turnId {
            endStop(stop, isLogged: isLogged)
        } else if !requests.isEmpty, !isLogged {
            logCancelled(threadId, text: nil)
        }
    }

    /// The stop that a cancel for the session would be about now.
    private func continuedTurn(of threadId: String) -> String? {
        if let target = scheduledTarget(of: threadId) { return target.turnId }
        // A message keeps the stop it was sent for settled.
        if state.pendingDeliveries.contains(where: { $0.threadId == threadId }), let turn = state.settledStops[threadId] { return turn }
        return knownStop(of: threadId)?.turnId
    }

    /// The session's countdown or scheduled continue. A countdown that has just started is told before
    /// `nextContinue` knows about it, which may still name the stop before.
    private func scheduledTarget(of threadId: String) -> ContinueTarget? {
        if let countdown, countdown.threadId == threadId {
            return ContinueTarget(threadId: threadId, turnId: countdown.turnId, text: countdown.text)
        }
        return nextContinue?.threadId == threadId ? nextContinue : nil
    }

    /// The stop the session rests on. When the last scan failed, the one known before counts.
    private func knownStop(of threadId: String) -> ContinueTarget? {
        let turn: String
        var text = ""
        if let session = (sessions + desktopSessions).first(where: { $0.threadId == threadId }), session.rolloutStatus == .read {
            guard case let .usageLimit(_, current) = session.lastStop, !session.userActivityAfterStop else { return nil }
            turn = current
            text = continueText(for: session)
        } else {
            guard let known = state.stops[threadId]?.turnId else { return nil }
            turn = known
        }
        return ContinueTarget(threadId: threadId, turnId: turn, text: text)
    }

    /// The owner cancelled: this stop is never continued on its own again.
    private func endStop(_ target: ContinueTarget, isLogged: Bool = false) {
        if countdown?.threadId == target.threadId { countdown = nil }
        if nextContinue?.threadId == target.threadId {
            nextContinue = nil
            nextAction = nil
        }
        folderWaits[target.threadId] = nil
        state.settledStops[target.threadId] = target.turnId
        saveState()
        publishTabs()
        publishDesktopThreads()
        if !isLogged { logCancelled(target.threadId, text: target.text.isEmpty ? nil : target.text) }
    }

    private func logCancelled(_ threadId: String, text: String?) {
        appendActivity(ActivityEntry(
            date: now, kind: .continueCancelled, threadId: threadId, text: text, codexVersion: dependencies.codexVersion))
    }

    /// The owner takes a waiting "Continue now" back. That is about the stop, so it isn't continued on its own
    /// either. True when that is in the activity log now.
    @discardableResult
    private func endFolderWait(_ threadId: String) -> Bool {
        guard let turn = folderWaits.removeValue(forKey: threadId) else { return false }
        state.settledStops[threadId] = turn
        saveState()
        // Otherwise the cancel of what else is under way for the stop gets logged.
        let isLogged = scheduledTarget(of: threadId) == nil
            && !state.pendingDeliveries.contains { $0.threadId == threadId && $0.canBeCancelled }
        if isLogged { logDesktop(.continueCancelled, threadId) }
        publishDesktopThreads()
        return isLogged
    }

    /// The manual "Use Reset" button (spec §8.2): no marker, same ledger and executor, limits re-read after.
    public func useReset(creditId: String) async -> SpendResult {
        await exclusive { await self.runUseReset(creditId) }
    }

    /// "Continue now" for a waiting session (unguarded tab or chat, or "Send again" after an unconfirmed
    /// continue): skips the countdown and the guarded check, never the gate or the confirmation.
    /// As an explicit owner action it also skips the loop guard and the minimum gap, and Pause does
    /// not block it (Pause stops automatic actions only). The notice, read-only and age rules still apply.
    /// A ChatGPT desktop chat also needs the automatic mode, an open ChatGPT and its project folder. While
    /// another session works in that folder the request waits for it (`ContinueStatus.waitingForFolder`).
    public func continueNow(threadId: String) async {
        // From the click on, not from its turn: a tick may be busy for a while.
        let request = beginManualContinue(threadId)
        await exclusive { await self.runContinueNow(request) }
        endManualContinue(request)
        // The loop's next tick was planned before this message was queued.
        if state.pendingDeliveries.contains(where: { $0.threadId == threadId && $0.mayBeQueued }) { wake() }
    }

    private func beginManualContinue(_ threadId: String) -> ManualContinue {
        let request = ManualContinue(threadId: threadId)
        manualContinues.append(request)
        return request
    }

    private func endManualContinue(_ request: ManualContinue) {
        manualContinues.removeAll { $0 === request }
    }

    /// Whether a continue for `threadId`, in a Terminal tab or a ChatGPT desktop chat, is still
    /// unconfirmed, so that "Send again" applies.
    public func canSendAgain(threadId: String) -> Bool {
        tabs.contains { $0.threadId == threadId && $0.continueStatus == .unconfirmed }
            || (settings.desktopMode == .automatic && dependencies.desktopDelivery != nil
                && desktopThreads.contains { $0.threadId == threadId && $0.continueStatus == .unconfirmed })
    }

    public func setGuarded(_ tab: TabRef, _ on: Bool) {
        state.guardedTabs.removeAll { $0.ref == tab }
        state.untickedTabs.removeAll { $0 == tab }
        // An untick sticks while the tab lives, also against "guard new tabs automatically".
        if on { state.guardedTabs.append(GuardedTab(ref: tab, addedAt: now)) } else { state.untickedTabs.append(tab) }
        saveState()
        publishTabs()
    }

    /// Ticks a ChatGPT desktop chat. The guard belongs to the chat, so it survives a relaunch; an untick
    /// sticks, also against "guard new chats automatically".
    public func setDesktopGuarded(_ threadId: String, _ on: Bool) {
        state.guardedDesktopThreads.removeAll { $0.threadId == threadId }
        if on {
            state.untickedDesktopThreads.remove(threadId)
            state.guardedDesktopThreads.append(GuardedDesktopThread(threadId: threadId, addedAt: now))
        } else {
            state.untickedDesktopThreads.insert(threadId)
            // Unticking also takes back what is on its way.
            endFolderWait(threadId)
            countdownTold[threadId] = nil
            if nextContinue?.threadId == threadId || countdown?.threadId == threadId {
                countdown = nil
                nextContinue = nil
                nextAction = nil
            }
            for pending in state.pendingDeliveries where pending.threadId == threadId && pending.canBeCancelled {
                requestWithdrawal(pending.clientMessageId, .cancelled)
            }
        }
        saveState()
        publishDesktopThreads()
    }

    /// Pauses all automatic continuing and spending; reading goes on. Kept in `state.json`, so a
    /// relaunch (reboot, update) stays paused. Messages still in a desktop chat's queue are taken back.
    public func pause(_ on: Bool) {
        isPaused = on
        state.paused = on
        saveState()
        if on {
            countdown = nil
            nextContinue = nil
            nextAction = nil
            folderWaits = [:]
            countdownTold = [:]
            for pending in state.pendingDeliveries where pending.canBeWithdrawn {
                requestWithdrawal(pending.clientMessageId, .paused)
            }
        }
        wake()
    }

    // MARK: - Serialisation

    private func exclusive<T>(_ body: () async -> T) async -> T {
        while busy {
            await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in waiters.append(waiter) }
        }
        busy = true
        defer {
            busy = false
            if !waiters.isEmpty { waiters.removeFirst().resume() }
        }
        return await body()
    }

    func nextWake() -> Date {
        var wake = min(nextLimitsReadAt, (lastScanAt ?? now).addingTimeInterval(Self.scanInterval))
        if let countdown { wake = min(wake, countdown.until) }
        for pending in state.pendingDeliveries {
            if !unconfirmedNoted.contains(pending.clientMessageId), let after = pending.unconfirmedAfter {
                wake = min(wake, after.addingTimeInterval(1))
            }
            if let look = DesktopQueuePolicy.nextTick(for: pending, now: now) { wake = min(wake, look) }
        }
        return wake
    }

    // MARK: - Launch

    private func runBootstrap() async {
        guard !bootstrapped else { return }
        bootstrapped = true
        settings = dependencies.settings()
        if stateUnusable {
            await note(.readOnly(Localization.string(
                "engine.readOnly.state",
                "The app's state file can't be used (it may be from a newer version), so automatic actions are paused.")))
        }
        do {
            for entry in try await ledger.expireOlderThan(Self.ledgerMaxAge, now: now) {
                await note(.resetResultUnknown(creditId: entry.creditId))
            }
        } catch {
            Self.logger.error("reset ledger not expired: \(String(describing: error), privacy: .public)")
        }
        // Guards whose Codex process is gone (quit, reboot, update) never carry over to a new tab.
        let listed = await dependencies.environment.terminalTabs()
        let next = listed.map { pruned(state, present: $0) } ?? state
        if next != state || legacyTabsDropped, !save(next) { state = next }
        // Before anything new is sent: a message left in a desktop chat's queue must not go out days later.
        await watchDesktopQueue()
        let pending = try? await ledger.pending()
        if let result = await executor.resumePending() {
            await handleSpend(result, creditId: pending?.creditId ?? "?", reason: pending?.reason ?? .auto)
        }
    }

    // MARK: - Tick

    private func runTick() async {
        guard !isTerminating else { return }
        if !bootstrapped { await runBootstrap() }
        settings = dependencies.settings()
        dropDesktopRequestsWhileOff()
        await scanSessions()
        let countdownDue = countdown.map { now >= $0.until } ?? false
        // A countdown about to fire always gets a fresh read (spec §7.2 step 4); a stop seen for the
        // first time too, so it is classified while the windows still show which one stopped it.
        if countdownDue || now >= nextLimitsReadAt || hasUnrecordedStop() || needsReadToWake() { await readLimits() }
        await refreshUsageIfDue()
        await trackSessions()
        await watchDesktopQueue()
        await remindExpiringCredits()
        await considerAutoSpend()
        await refreshTabs()
        await runContinues()
        publishDesktopThreads()
        await updateKeepAwake()
        scheduleNextRead()
    }

    /// Nothing that was asked for before survives turning desktop chats off, and a countdown after turning
    /// them, or auto-continue, on again is a new one.
    private func dropDesktopRequestsWhileOff() {
        if !continuesDesktop { countdownTold = [:] }
        guard settings.desktopMode != .automatic, !folderWaits.isEmpty else { return }
        for id in folderWaits.keys {
            logDesktop(.continueSkipped, id, detail: Self.reason(for: .notEligible(.autoContinueOff)))
        }
        folderWaits = [:]
    }

    /// While desktop chats are off they are not even read, unless a message of ours to one is still to be
    /// confirmed or withdrawn; their guards stay for when they are on again.
    private func scanSessions() async {
        if settings.desktopMode != .off {
            let app = await dependencies.environment.desktopApp()
            // A ChatGPT that was just opened may be another version.
            if app == .running, lastDesktopApp != .running { lastQueueProbeAt = nil }
            lastDesktopApp = app
            watchesDesktop = app != .notInstalled
            desktopAppIsRunning = app == .running
        } else {
            watchesDesktop = false
            desktopAppIsRunning = false
        }
        let followed = Set(state.pendingDeliveries
            .filter { $0.isDesktop && ($0.mayBeQueued || !$0.isUnconfirmed(now: now)) }.map(\.threadId))
        if watchesDesktop || !followed.isEmpty {
            let guarded = Set(state.guardedDesktopThreads.map(\.threadId))
            do {
                let scan = try await dependencies.sessions.scanAll(now: now, keeping: guarded.union(followed))
                let desktop = scan.sessions.filter { $0.host == .desktop }
                scannedDesktop = Dictionary(desktop.map { ($0.threadId, $0) }, uniquingKeysWith: { first, _ in first })
                sessions = watchesDesktop ? scan.sessions : scan.sessions.filter { $0.host == .terminal }
                desktopSessions = watchesDesktop ? desktop : []
                if watchesDesktop { updateDesktopGuards(scan, looked: guarded) }
            } catch {
                // Not "no chats": the guards and the chats shown stay as they are.
                Self.logger.error("thread index not read: \(String(describing: error), privacy: .public)")
                sessions = []
                scannedDesktop = nil
                if !watchesDesktop { desktopSessions = [] }
            }
        } else {
            sessions = await dependencies.sessions.scan(now: now)
            desktopSessions = []
            scannedDesktop = nil
        }
        lastScanAt = now
    }

    private func readLimits() async {
        lastReadAttemptAt = now
        do {
            var (read, readHealth) = try await dependencies.account.readLimits()
            read.readAt = now
            sentSinceRead = false
            snapshot = read
            health = readHealth
            readError = nil
            readFailure = nil
            switch readHealth {
            case .full:
                readOnlyReason = nil
            case let .readOnly(reason):
                if readOnlyReason != reason {
                    readOnlyReason = reason
                    await note(.readOnly(reason))
                }
            }
            if case .full = readHealth, let gate = read.ordinaryUsageAllowed {
                if !gate { limitIsBackUntold = false } else if lastGate == false { limitIsBackUntold = true }
                lastGate = gate
                await noteLimitIsBack()
            }
            recordHistory(read)
        } catch {
            // The snapshot kept here ages past 30 s, which closes the gate on its own.
            readError = AppServerDelivery.describe(error)
            readFailure = LimitsReadFailure.classify(error)
        }
    }

    /// Held back while a guarded desktop chat may be about to say the same (`tellDesktopReady`,
    /// `tellDesktopClosed`), which can be on a later tick than the read. `runContinues` tells it after all
    /// when no chat did.
    private func noteLimitIsBack() async {
        guard limitIsBackUntold else { return }
        let desktopTells = waitingSessions().contains { session in
            guard session.host == .desktop, case let .usageLimit(_, turn) = session.lastStop else { return false }
            let id = session.threadId
            if !continuesDesktop { return state.desktopReadyNotified[id] != turn }
            return desktopQueueSupport == nil || (!desktopAppIsRunning && state.desktopClosedNotified[id] != turn)
        }
        guard !desktopTells else { return }
        limitIsBackUntold = false
        await note(.limitIsBack)
    }

    private func recordHistory(_ read: AccountSnapshot) {
        guard read.fiveHour != nil || read.weekly != nil else { return }
        if historySamples == nil { historySamples = (try? history.samples()) ?? [] }
        let sample = UsageSample(date: read.readAt, fiveHour: read.fiveHour?.usedPercent, weekly: read.weekly?.usedPercent)
        do {
            if try history.append(sample: sample) {
                historySamples?.append(sample)
                let cutoff = read.readAt.addingTimeInterval(-UsageHistory.retention)
                historySamples?.removeAll { $0.date < cutoff }
            }
        } catch {
            Self.logger.error("usage history not saved: \(String(describing: error), privacy: .public)")
        }
        let samples = historySamples ?? []
        forecast = EngineForecast(
            fiveHour: Forecast.runOut(
                samples: samples.compactMap { s in s.fiveHour.map { (s.date, $0) } }, now: now,
                resetsAt: read.fiveHour?.resetsAt),
            weekly: Forecast.runOut(
                samples: samples.compactMap { s in s.weekly.map { (s.date, $0) } }, now: now,
                resetsAt: read.weekly?.resetsAt))
    }

    private func refreshUsageIfDue() async {
        if let last = lastUsageAttemptAt, now.timeIntervalSince(last) < Self.usageRefresh { return }
        lastUsageAttemptAt = now
        // A failing usage read only leaves the chart as it was.
        if let report = try? await dependencies.account.readUsage() { usage = report }
    }

    private func isFresh(_ read: AccountSnapshot) -> Bool {
        now.timeIntervalSince(read.readAt) <= Self.freshRead
    }

    /// Health as the policies see it: an unusable state file also stops every automatic action.
    private var effectiveHealth: ProtocolHealth {
        stateUnusable ? .readOnly(reason: "state.json unusable") : health
    }

    // MARK: - Sessions, stops, loop records, confirmations

    private func trackSessions() async {
        var changed = false
        let byId = Dictionary(sessions.map { ($0.threadId, $0) }, uniquingKeysWith: { first, _ in first })

        for pending in state.pendingDeliveries {
            let request = ContinueRequest(
                threadId: pending.threadId, text: pending.text, clientMessageId: pending.clientMessageId, tab: nil)
            let target = pending.isDesktop ? GuardTarget.desktop(threadId: pending.threadId) : nil
            if let session = byId[pending.threadId] ?? scannedDesktop?[pending.threadId],
               DeliveryConfirmer.isConfirmed(request: request, session: session) {
                // Counted when sent (spec §7.4); confirmation only verifies the delivery.
                state.pendingDeliveries.removeAll { $0.clientMessageId == pending.clientMessageId }
                state.stops[pending.threadId] = nil
                state.settledStops[pending.threadId] = nil
                changed = true
                if pending.isDesktop {
                    // Only now is it known that ChatGPT took the message, also when it was being withdrawn.
                    if pending.withdrawal == .cancelled, pending.leftQueueAt == nil {
                        noteTooLateToCancel(pending)
                    }
                    await note(.continueSent(threadId: pending.threadId), text: pending.text, target: target)
                }
            } else if pending.isUnconfirmed(now: now), unconfirmedNoted.insert(pending.clientMessageId).inserted {
                await note(.unconfirmed(threadId: pending.threadId), text: pending.text, target: target)
            }
        }
        let stale = state.pendingDeliveries.count
        // One whose "Send again" waits for the folder still has the id to send with.
        state.pendingDeliveries.removeAll {
            now.timeIntervalSince($0.sentAt) > Self.pendingMaxAge && !$0.mayBeQueued && folderWaits[$0.threadId] == nil
        }
        if state.pendingDeliveries.count != stale { changed = true }

        let fresh = snapshot.flatMap { isFresh($0) && health == .full ? $0 : nil }
        // Without its rollout nothing is known about a session, which is not "finished".
        for session in sessions where session.rolloutStatus == .read {
            let id = session.threadId
            // Our continue may be in flight: the rollout writes `task_started` before the user message.
            let confirming = state.pendingDeliveries.contains {
                $0.threadId == id && ($0.mayBeQueued || !$0.isUnconfirmed(now: now))
            }
            var waitingTurn: String?
            if case let .usageLimit(stopAt, turn) = session.lastStop, !session.userActivityAfterStop {
                waitingTurn = turn
                // Classified once, from a fresh full read only, and kept while the stop is current.
                if state.stops[id]?.turnId != turn, let read = fresh {
                    if var loop = state.loop[id], loop.consecutive > 0, let sent = loop.lastSentAt, stopAt > sent {
                        // Without its start, as after a lot of output, it took no longer than since the continue.
                        let duration = session.lastTurnDurations.last ?? stopAt.timeIntervalSince(sent)
                        loop.shortTurnsInARow = duration < Self.shortTurn ? loop.shortTurnsInARow + 1 : 0
                        state.loop[id] = loop
                    }
                    let info = ContinuePolicy.classifyStop(turnId: turn, snapshot: read)
                    state.stops[id] = info
                    changed = true
                    if isWatched(session),
                       ContinuePolicy.isWaitingOnUsageLimit(session: session, snapshot: read, stopInfo: info, now: now) {
                        let target = session.host == .desktop ? GuardTarget.desktop(threadId: id) : nil
                        await note(.limitReached, target: target, once: "limitReached|\(id)|\(turn)")
                    }
                }
            } else if state.stops[id] != nil, !confirming {
                // Superseded. Activity while our continue is still pending (even unconfirmed) is taken as
                // ours, so a Codex that never writes our client id cannot reset the loop guard.
                let ours = state.pendingDeliveries.contains { $0.threadId == id }
                state.stops[id] = nil
                if session.hasFinished || (session.userActivityAfterStop && !ours) { resetLoop(id) }
                changed = true
            }
            if session.hasFinished, let loop = state.loop[id], loop.consecutive != 0 || loop.shortTurnsInARow != 0 {
                resetLoop(id)
                changed = true
            }
            if let settled = state.settledStops[id], settled != waitingTurn, !confirming {
                state.settledStops[id] = nil
                state.pendingDeliveries.removeAll { $0.threadId == id }
                changed = true
            }
            if let told = state.desktopReadyNotified[id], told != waitingTurn {
                state.desktopReadyNotified[id] = nil
                changed = true
            }
            if let told = state.desktopClosedNotified[id], told != waitingTurn {
                state.desktopClosedNotified[id] = nil
                changed = true
            }
            if let awaited = state.desktopAwaited[id], awaited != waitingTurn {
                state.desktopAwaited[id] = nil
                changed = true
            }
        }
        if changed { saveState() }
    }

    /// True once per stop that is not classified yet: it gets one extra read, never a read every tick
    /// while reads fail or stay read-only (the spec §5 cadence applies after that).
    private func hasUnrecordedStop() -> Bool {
        var found = false
        for session in sessions where isWatched(session) {
            guard case let .usageLimit(at, turn) = session.lastStop, !session.userActivityAfterStop,
                  state.stops[session.threadId]?.turnId != turn, now.timeIntervalSince(at) <= ContinuePolicy.maxStopAge
            else { continue }
            if forcedReadStops.insert("\(session.threadId)|\(turn)").inserted { found = true }
        }
        return found
    }

    /// ChatGPT is about to be woken for a queued message, which takes a fresh answer (`mayWake`).
    private func needsReadToWake() -> Bool {
        guard snapshot.map({ !isFresh($0) }) ?? true else { return false }
        return state.pendingDeliveries.contains { DesktopQueuePolicy.isDueForWake($0, now: now) }
    }

    private func resetLoop(_ threadId: String) {
        guard var loop = state.loop[threadId] else { return }
        loop.consecutive = 0
        loop.shortTurnsInARow = 0
        state.loop[threadId] = loop
    }

    /// The sessions that may notify, wait or set the polling pace: every Terminal session, but only
    /// guarded desktop chats. A desktop chat that is only in the scan for its guard is too old for a
    /// stop that still counts.
    private func isWatched(_ session: SessionState) -> Bool {
        switch session.host {
        case .terminal: return true
        case .desktop: return isGuarded(.desktop(threadId: session.threadId)) && isRecent(session)
        }
    }

    private func isRecent(_ session: SessionState) -> Bool {
        now.timeIntervalSince(session.lastActivityAt) <= SessionScanner.maxAge
    }

    private func isWaiting(_ session: SessionState) -> Bool {
        guard let snapshot else { return false }
        return ContinuePolicy.isWaitingOnUsageLimit(
            session: session, snapshot: snapshot, stopInfo: state.stops[session.threadId], now: now)
    }

    /// Watched sessions on a usage-limit stop that could still be continued.
    private func waitingSessions() -> [SessionState] {
        sessions.filter { isWatched($0) && isWaiting($0) }
    }

    // MARK: - Reset credits

    private func remindExpiringCredits() async {
        guard let read = snapshot, isFresh(read), health == .full else { return }
        var changed = false
        let listed = Set(read.credits.map(\.id))
        if !state.expiryNotified.isSubset(of: listed) {
            state.expiryNotified.formIntersection(listed)
            changed = true
        }
        if settings.expiryReminders {
            for credit in ResetPolicy.expiringSoon(credits: read.credits, now: now) where !state.expiryNotified.contains(credit.id) {
                guard let expiresAt = credit.expiresAt else { continue }
                state.expiryNotified.insert(credit.id)
                changed = true
                await note(.resetExpiring(creditId: credit.id, at: expiresAt))
            }
        }
        if changed { saveState() }
    }

    private func considerAutoSpend() async {
        guard !autoSpendBlocked, !stateUnusable, let read = snapshot, isFresh(read) else { return }
        let pendingConsume: Bool
        do {
            pendingConsume = try await ledger.pending() != nil
        } catch {
            pendingConsume = true
        }
        let decision = ResetPolicy.decideAuto(
            snapshot: read, health: effectiveHealth, settings: settings, state: state, sessions: sessions,
            paused: isPaused, now: now, hasPendingConsume: pendingConsume)
        guard case let .spend(creditId) = decision, let marker = ResetPolicy.marker(for: read, now: now),
              !isTerminating else { return }
        // The marker, kept whatever the outcome, limits automatic spends to one per week (D9).
        var next = state
        next.autoSpend = marker
        guard save(next) else { return }
        let result = await executor.spend(creditId: creditId, reason: .auto)
        await handleSpend(result, creditId: creditId, reason: .auto)
    }

    private func runUseReset(_ creditId: String) async -> SpendResult {
        if !bootstrapped { await runBootstrap() }
        settings = dependencies.settings()
        // This call may have waited behind an automatic spend: check the credit against a fresh read.
        await readLimits()
        if case let .readOnly(reason) = effectiveHealth {
            // Read-only mode never spends (spec §6); `.busy` means nothing was sent.
            await note(.readOnly(reason))
            return .busy
        }
        guard let read = snapshot, isFresh(read), CreditPresentation.stillAvailable(creditId: creditId, in: read) else {
            Self.logger.notice("reset spend for \(creditId, privacy: .public) not sent: credit no longer available")
            return .busy
        }
        let result = await executor.spend(creditId: creditId, reason: .manual)
        await handleSpend(result, creditId: creditId, reason: .manual)
        return result
    }

    private func handleSpend(_ result: SpendResult, creditId: String, reason: SpendReason) async {
        switch result {
        case let .outcome(outcome):
            await note(.resetUsed(outcome), detail: "outcome \(outcome), credit \(creditId), \(reason.rawValue)")
            await readLimits()
        case .unknown:
            autoSpendBlocked = true
            await note(.resetResultUnknown(creditId: creditId), detail: "credit \(creditId), \(reason.rawValue)")
            await note(.readOnly(Localization.string(
                "engine.readOnly.autoSpend",
                "A reset credit spend has an unknown result, so automatic spending is paused until the app restarts.")),
                once: "autoSpendBlocked")
        case .busy:
            Self.logger.notice("reset spend for \(creditId, privacy: .public) not sent: another spend is pending")
        }
    }

    // MARK: - Tabs

    private func refreshTabs() async {
        let listed = await dependencies.environment.terminalTabs()
        do {
            loadedCwds = try await dependencies.delivery.loadedThreadCwds()
        } catch {
            loadedCwds = nil
            Self.logger.notice("daemon not reachable: \(AppServerDelivery.describe(error), privacy: .public)")
        }
        // A failed listing keeps the last known tabs: nothing is pruned or auto-guarded on it.
        if let listed {
            var next = pruned(state, present: listed)
            if settings.guardNewTabsAutomatically {
                for tab in listed where !next.guardedTabs.contains(where: { $0.ref == tab.ref }) && !next.untickedTabs.contains(tab.ref) {
                    next.guardedTabs.append(GuardedTab(ref: tab.ref, addedAt: now))
                }
            }
            if next != state, !save(next) { state = next }
            currentTabs = listed
        }
        let all = currentTabs
        // All Codex tabs take part, so same-folder duplicates are seen; guarding filters afterwards. Only
        // loaded threads the scanner knows count, as in the popover's SessionsPresentation. Desktop chats
        // are never in a tab.
        let known = Set(sessions.filter { $0.host == .terminal }.map(\.threadId))
        let waiting = waitingSessions().filter { $0.host == .terminal }
        mapping = loadedCwds.map {
            TabMatcher.match(tabs: all, threads: waiting, loadedThreadCwds: $0, knownThreadIds: known)
        } ?? [:]
        publishTabs()
    }

    /// Drops guards and unticks whose Codex process is no longer listed. A ref includes the pid and the
    /// start time, so a closed tab, or another process on the same tty, never inherits a guard.
    private func pruned(_ current: AppState, present listed: [TerminalTab]) -> AppState {
        let present = Set(listed.map(\.ref))
        var next = current
        next.guardedTabs.removeAll { !present.contains($0.ref) }
        next.untickedTabs.removeAll { !present.contains($0) }
        return next
    }

    private func isGuarded(_ target: GuardTarget) -> Bool {
        switch target {
        case let .terminal(tab): return state.guardedTabs.contains { $0.ref == tab }
        case let .desktop(threadId): return state.guardedDesktopThreads.contains { $0.threadId == threadId }
        }
    }

    private func publishTabs() {
        tabs = currentTabs.map { tab in
            let thread = mapping[tab.ref]
            return EngineTab(
                tab: tab, isGuarded: isGuarded(.terminal(tab.ref)), threadId: thread, isWaiting: thread != nil,
                continueStatus: thread.flatMap(continueStatus))
        }
    }

    /// Uses the same threshold as "Send again" in `runContinueNow`, so the button never meets "still being confirmed".
    private func continueStatus(of threadId: String) -> ContinueStatus? {
        // Before the unconfirmed message it may be sending again.
        if folderWaits[threadId] != nil { return .waitingForFolder }
        if let pending = state.pendingDeliveries.first(where: { $0.threadId == threadId }) {
            if pending.isUnconfirmed(now: now) { return .unconfirmed }
            return pending.canBeCancelled ? .queued : .confirming
        }
        guard let session = sessions.first(where: { $0.threadId == threadId }),
              case let .usageLimit(_, turn) = session.lastStop, state.settledStops[threadId] == turn else { return nil }
        return .settled
    }

    // MARK: - Desktop chats

    /// Drops the guards of chats that are archived, deleted or untouched for 30 days, then guards new
    /// ones when that is on. `looked`: the guards `scan` was asked to look for; one added meanwhile
    /// is not judged by it. Call only with a scan that could read the index.
    private func updateDesktopGuards(_ scan: SessionScan, looked: Set<String>) {
        var next = state
        let gone = looked.subtracting(scan.sessions.map(\.threadId)).subtracting(scan.unidentifiedThreadIds)
        next.guardedDesktopThreads.removeAll { gone.contains($0.threadId) }
        for id in gone {
            next.desktopReadyNotified[id] = nil
            next.desktopClosedNotified[id] = nil
            next.desktopAwaited[id] = nil
        }
        if settings.guardNewDesktopThreadsAutomatically, let since = settings.guardNewDesktopThreadsSince {
            for session in scan.sessions where session.host == .desktop && session.threadSource == "user" {
                let id = session.threadId
                guard let createdAt = session.createdAt, createdAt > since, !next.untickedDesktopThreads.contains(id),
                      !next.guardedDesktopThreads.contains(where: { $0.threadId == id }) else { continue }
                next.guardedDesktopThreads.append(GuardedDesktopThread(threadId: id, addedAt: now))
            }
        }
        if next != state, !save(next) { state = next }
    }

    private func publishDesktopThreads() {
        desktopThreads = desktopSessions.map { session in
            let status: EngineDesktopThread.Status
            if session.rolloutStatus != .read {
                status = .unknown
            } else {
                status = isRecent(session) && isWaiting(session) ? .waiting : .idle
            }
            return EngineDesktopThread(
                threadId: session.threadId, name: session.name ?? SessionName.make(name: nil, cwd: session.cwd),
                cwd: session.cwd.isEmpty ? nil : session.cwd, lastActivityAt: session.lastActivityAt,
                isGuarded: isGuarded(.desktop(threadId: session.threadId)), status: status,
                continueStatus: continueStatus(of: session.threadId))
        }
    }

    /// Guarded desktop chats are continued. Otherwise the owner is only told: the mode or auto-continue
    /// says so, or this ChatGPT has no thread queue (D42).
    private var continuesDesktop: Bool {
        settings.desktopMode == .automatic && settings.autoContinue && dependencies.desktopDelivery != nil
            && desktopQueueSupport != false
    }

    /// Asks once per ChatGPT launch, then hourly until the answer is yes, so that a chat doesn't promise
    /// for hours to continue when it can't. Only reads the queue.
    private func probeDesktopQueue(_ session: SessionState) async {
        guard settings.desktopMode == .automatic, settings.autoContinue, desktopQueueSupport != true, desktopAppIsRunning,
              let delivery = dependencies.desktopDelivery,
              lastQueueProbeAt.map({ now.timeIntervalSince($0) >= Self.queueProbeInterval }) ?? true else { return }
        lastQueueProbeAt = now
        do {
            _ = try await delivery.queueState(threadId: session.threadId, clientMessageId: UUID())
            desktopQueueSupport = true
        } catch DesktopQueueError.unsupported, DesktopQueueError.appNotFound {
            desktopQueueSupport = false
        } catch {
            // Says nothing about support; sending finds out.
            Self.logger.notice("thread queue not probed: \(String(describing: error), privacy: .public)")
        }
    }

    /// Nothing is sent to this guarded chat: the owner is told once per stop when the limit is back.
    private func tellDesktopReady(_ id: String, turn: String) async {
        if settings.desktopMode == .automatic, desktopQueueSupport == false { logDesktopUnsupported(id, turn: turn) }
        guard state.desktopReadyNotified[id] != turn, let read = snapshot else { return }
        if health == .full, isFresh(read), read.ordinaryUsageAllowed == true {
            state.desktopReadyNotified[id] = turn
            saveState()
            limitIsBackUntold = false
            await note(.desktopReady(threadId: id), target: .desktop(threadId: id))
            return
        }
        guard health == .full, !isPaused, !Notice.mustShow(settings: settings) else { return }
        waitsForContinue = true
        let wait = state.stops[id]?.resetsAt?.timeIntervalSince(now) ?? 0
        if wait < Self.keepAwakeMaxWait { wantAwake = true }
        await noteStillReached(id, turn: turn)
    }

    /// The limit is back but ChatGPT is closed. It is not opened for the owner, who is told once per stop (D39).
    private func tellDesktopClosed(_ id: String, turn: String) async {
        // Whenever that will be: the countdown is then news again.
        countdownTold[id] = nil
        guard state.desktopClosedNotified[id] != turn else { return }
        state.desktopClosedNotified[id] = turn
        saveState()
        limitIsBackUntold = false
        await note(.desktopClosed(threadId: id), target: .desktop(threadId: id))
    }

    private static var desktopUnsupportedReason: String {
        Localization.string("engine.skip.desktopUnsupported", "This ChatGPT version can't be continued automatically.")
    }

    private static var desktopQueueBusyReason: String {
        Localization.string("engine.skip.desktopQueueBusy", "This chat already has queued messages, so nothing was sent.")
    }

    private static var desktopFolderMissingReason: String {
        Localization.string("engine.skip.desktopFolderMissing", "The chat's project folder no longer exists.")
    }

    private static var desktopExpiredReason: String {
        Localization.string("engine.skip.desktopExpired", "This chat waited too long to continue automatically.")
    }

    /// A stop that was to be continued automatically got too old for it, most often because ChatGPT stayed
    /// closed. Said once, as "it continues" was the last the owner heard of it.
    private func giveUpExpiredDesktopStops() async {
        guard continuesDesktop else { return }
        for session in sessions where session.host == .desktop && session.rolloutStatus == .read {
            let id = session.threadId
            guard case let .usageLimit(stopAt, turn) = session.lastStop, !session.userActivityAfterStop,
                  state.desktopAwaited[id] == turn || state.desktopClosedNotified[id] == turn,
                  state.settledStops[id] != turn, isGuarded(.desktop(threadId: id)),
                  !state.pendingDeliveries.contains(where: { $0.threadId == id }),
                  let info = state.stops[id], info.turnId == turn, ContinuePolicy.isTooOld(info, stopAt: stopAt, now: now)
            else { continue }
            settle(id, turn)
            await skip(id, Self.desktopExpiredReason, target: .desktop(threadId: id))
        }
    }

    private func rememberAwaited(_ id: String, turn: String) {
        guard state.desktopAwaited[id] != turn else { return }
        state.desktopAwaited[id] = turn
        saveState()
    }

    /// Activity only, once per stop: the notification is `desktopReady`, with its "Open chat" button.
    private func logDesktopUnsupported(_ id: String, turn: String) {
        guard notedKeys.insert("desktopUnsupported|\(id)|\(turn)").inserted else { return }
        logDesktop(.continueSkipped, id, detail: Self.desktopUnsupportedReason)
    }

    private func logDesktop(_ kind: ActivityKind, _ id: String, text: String? = nil, detail: String? = nil) {
        appendActivity(ActivityEntry(
            date: now, kind: kind, threadId: id, tab: GuardTarget.desktop(threadId: id).activityLabel, text: text,
            detail: detail, codexVersion: dependencies.codexVersion))
    }

    /// Whether the system and the other chats let this one continue now. Tells the owner, or settles the
    /// stop, when they don't.
    private func isDesktopReady(_ session: SessionState, turn: String) async -> Bool {
        let id = session.threadId
        guard await dependencies.environment.desktopApp() == .running else {
            await tellDesktopClosed(id, turn: turn)
            return false
        }
        if !session.cwd.isEmpty, await !dependencies.environment.projectFolderExists(session.cwd) {
            settle(id, turn)
            await skip(id, Self.desktopFolderMissingReason, target: .desktop(threadId: id))
            return false
        }
        // One message at a time, so that each is sent on a limits read taken after the one before (D43).
        let anotherIsQueued = state.pendingDeliveries.contains {
            $0.threadId != id && $0.mayBeQueued && !$0.isUnconfirmed(now: now)
        }
        let use = folderUse(besides: session)
        guard !anotherIsQueued, use == .free else {
            waitsForContinue = true
            countdownTold[id] = nil
            // Not for a message that may never leave its queue.
            if anotherIsQueued || use == .busy { wantAwake = true }
            return false
        }
        return true
    }

    /// Whether another session uses the chat's folder, one inside it or one around it: any Terminal session or
    /// desktop chat, guarded or not, so that two agents never change the same files at once (D43). Only
    /// desktop chats wait; a Terminal session that is about to be continued there goes first, as it wouldn't
    /// wait itself.
    private func folderUse(besides session: SessionState) -> FolderUse {
        var result = FolderUse.free
        for other in sessions where other.threadId != session.threadId && TabMatcher.isNested(other.cwd, session.cwd) {
            let use = folderUse(of: other)
            if use != .free {
                if use == .busy { return .busy }
                result = use
            }
        }
        return result
    }

    private func folderUse(of session: SessionState) -> FolderUse {
        if session.isTurnRunning, now.timeIntervalSince(session.lastActivityAt) < DesktopQueuePolicy.runningMaxSilence {
            return .busy
        }
        let pending = state.pendingDeliveries.filter { $0.threadId == session.threadId }
        if pending.contains(where: { !$0.isUnconfirmed(now: now) }) || isTerminalContinueDue(session) { return .busy }
        return pending.contains(where: \.mayBeQueued) ? .stuck : .free
    }

    /// The session waits in a guarded Terminal tab and is the next to continue there.
    private func isTerminalContinueDue(_ session: SessionState) -> Bool {
        guard session.host == .terminal, automaticContinueAllowed, isWaiting(session),
              case let .usageLimit(_, turn) = session.lastStop, state.settledStops[session.threadId] != turn,
              let tab = mapping.first(where: { $0.value == session.threadId })?.key else { return false }
        return isGuarded(.terminal(tab)) && !state.pendingDeliveries.contains { $0.threadId == session.threadId }
    }

    /// Sends the "Continue now" requests whose folder is free again, on a limits read of now.
    private func sendFolderWaits() async {
        for (id, turn) in folderWaits {
            guard let chats = scannedDesktop else { return }
            guard let session = chats[id], session.rolloutStatus == .read, !DesktopQueuePolicy.hasMovedOn(session, from: turn),
                  !state.pendingDeliveries.contains(where: { $0.threadId == id && !$0.isUnconfirmed(now: now) }) else {
                // Not for an unconfirmed message: this is its "Send again".
                folderWaits[id] = nil
                continue
            }
            let use = folderUse(besides: session)
            guard use == .free else {
                waitsForContinue = true
                if use == .busy { wantAwake = true }
                continue
            }
            await readLimits()
            guard readError == nil, folderWaits.removeValue(forKey: id) != nil else { continue }
            let request = beginManualContinue(id)
            await continueByHand(request)
            endManualContinue(request)
        }
    }

    /// The owner has not cancelled, paused or unticked while the Engine was waiting on something.
    private func mayStillSend(_ id: String, turn: String, to target: GuardTarget) -> Bool {
        !isPaused && isGuarded(target) && state.settledStops[id] != turn
            && !state.pendingDeliveries.contains { $0.threadId == id }
    }

    /// The countdown ended (or there is none): everything is looked at again right before the message is
    /// queued. What may pass on its own (gate, ChatGPT closed, folder in use) leaves the stop for later.
    private func deliverToDesktop(_ id: String, turn: String, text: String) async {
        let target = GuardTarget.desktop(threadId: id)
        settings = dependencies.settings()
        let lastRead = snapshot.map { now.timeIntervalSince($0.readAt) } ?? .infinity
        if sentSinceRead || readError != nil || lastRead > 5 { await readLimits() }
        await scanSessions()
        // An index or rollout that can't be read right now says nothing about the chat.
        guard let chats = scannedDesktop, chats[id]?.rolloutStatus ?? .read == .read, continuesDesktop,
              mayStillSend(id, turn: turn, to: target) else { return }
        guard let session = chats[id], !DesktopQueuePolicy.hasMovedOn(session, from: turn) else {
            settle(id, turn)
            await skip(id, Localization.string("engine.skip.sessionChanged", "The session changed during the countdown."), target: target)
            return
        }
        guard readError == nil, let read = snapshot else { return }
        let decision = ContinuePolicy.decide(inputs(session, read, settings: settings, loop: state.loop[id] ?? LoopRecord(), paused: isPaused))
        switch decision {
        case .countdown, .send:
            break
        case .waitUntil, .waitForGate, .notEligible(.paused):
            return
        default:
            settle(id, turn)
            await skip(id, Self.reason(for: decision), target: target)
            return
        }
        guard await isDesktopReady(session, turn: turn), mayStillSend(id, turn: turn, to: target) else { return }
        await sendToDesktop(id, turn: turn, text: text, reuse: nil, isManual: false)
    }

    /// Why "Continue now" can't reach this chat; nil when it can.
    private func manualDesktopObstacle(_ session: SessionState) async -> String? {
        guard dependencies.desktopDelivery != nil else { return Self.desktopUnsupportedReason }
        guard await dependencies.environment.desktopApp() == .running else {
            return Localization.string("notify.desktopClosed.title", "ChatGPT is closed")
        }
        if !session.cwd.isEmpty, await !dependencies.environment.projectFolderExists(session.cwd) {
            return Self.desktopFolderMissingReason
        }
        // The gate must be this call's answer, not one from before a failed read.
        return readError == nil ? nil : Self.reason(for: .waitForGate)
    }

    /// Stores the pending delivery, then queues the message, once. From there `watchDesktopQueue` takes
    /// over; "Continue sent" is only said when the rollout shows the message.
    private func sendToDesktop(_ id: String, turn: String, text: String, reuse: PendingDelivery?, isManual: Bool) async {
        let target = GuardTarget.desktop(threadId: id)
        let wasSettled = state.settledStops[id] == turn
        guard !isTerminating, let delivery = dependencies.desktopDelivery,
              let pending = await store(id, turn: turn, text: text, target: target, reuse: reuse, isManual: isManual)
        else { return }
        let messageId = pending.clientMessageId
        queueLooks[messageId] = nil
        sendingThread = id
        let result: Result<String, Error>
        do {
            result = .success(try await delivery.enqueue(
                ContinueRequest(threadId: id, text: pending.text, clientMessageId: messageId, tab: nil)))
        } catch {
            result = .failure(error)
        }
        sendingThread = nil
        // When nothing was added, `dropUnsent` says so and the reason doesn't matter to the owner any more.
        let isCancelled = pendingDelivery(messageId)?.withdrawal == .cancelled
        switch result {
        case let .success(itemId):
            desktopQueueSupport = true
            countSend(pending)
            updatePending(messageId) { $0.queuedSubmissionId = itemId }
            logDesktop(.continueScheduled, id, text: pending.text, detail: "queued in ChatGPT")
            // Cancelled, paused or unticked while it was being added.
            await withdrawIfRequested(messageId)
        case let .failure(DesktopQueueError.busy(ownId?)):
            // Sent again while the first one still waits, now among the owner's own messages.
            countSend(pending)
            updatePending(messageId) {
                $0.queuedSubmissionId = ownId
                $0.withdrawal = $0.withdrawal ?? .queueBusy
            }
            await withdrawIfRequested(messageId)
        case .failure(DesktopQueueError.busy(nil)):
            dropUnsent(pending, restoring: reuse)
            if !isCancelled { await skip(id, Self.desktopQueueBusyReason, target: target) }
        case .failure(DesktopQueueError.unsupported), .failure(DesktopQueueError.appNotFound):
            desktopQueueSupport = false
            lastQueueProbeAt = now
            // The stop is open again: the owner is told that it waits, as in "notify only" (D42).
            dropUnsent(pending, restoring: reuse, reopening: true)
            if isCancelled { break }
            if isManual { await skip(id, Self.desktopUnsupportedReason, target: target) } else { logDesktopUnsupported(id, turn: turn) }
        case let .failure(DesktopQueueError.failed(reason)):
            if isCancelled {
                dropUnsent(pending, restoring: reuse)
            } else if !isManual, let retryAt = nextTry(id, turn: turn) {
                // Often only a slow or restarting server. The gate and everything else are looked at again.
                dropUnsent(pending, restoring: reuse, reopening: true)
                logDesktop(.error, id, text: pending.text, detail: "\(reason); next try \(retryAt.ISO8601Format())")
            } else {
                // A failed "Continue now" leaves the automatic continue as it was.
                dropUnsent(pending, restoring: reuse, reopening: isManual && !wasSettled)
                await skip(id, reason, target: target)
            }
        case .failure(is CancellationError):
            // The Engine stops before anything was added.
            dropUnsent(pending, restoring: reuse, reopening: true)
        case let .failure(error):
            // It may be in the queue. Never added again on its own: the queue and the rollout are asked for
            // the same client message id.
            countSend(pending)
            var reason = String(describing: error)
            if case let DesktopQueueError.outcomeUnknown(text) = error { reason = text }
            logDesktop(.error, id, text: pending.text, detail: "delivery outcome unknown: \(reason)")
        }
        publishDesktopThreads()
    }

    /// Counts an add that failed without changing anything. Nil when it was the last try for this stop.
    private func nextTry(_ id: String, turn: String) -> Date? {
        let earlier = failedAdds[id].flatMap { $0.turnId == turn ? $0.count : nil } ?? 0
        guard earlier < DesktopQueuePolicy.retryDelays.count else {
            failedAdds[id] = nil
            return nil
        }
        let retryAt = now.addingTimeInterval(DesktopQueuePolicy.retryDelays[earlier])
        failedAdds[id] = FailedAdd(turnId: turn, count: earlier + 1, retryAt: retryAt)
        return retryAt
    }

    /// Nothing was added to the queue. What was known about an earlier attempt with the same id is kept.
    /// Once the owner has cancelled it, that is logged and `reopening` doesn't apply.
    private func dropUnsent(_ pending: PendingDelivery, restoring earlier: PendingDelivery?, reopening: Bool = false) {
        let isCancelled = pendingDelivery(pending.clientMessageId)?.withdrawal == .cancelled
        state.pendingDeliveries.removeAll { $0.clientMessageId == pending.clientMessageId }
        if let earlier {
            state.pendingDeliveries.append(earlier)
            unconfirmedNoted.insert(earlier.clientMessageId)
        } else if reopening, !isCancelled {
            state.settledStops[pending.threadId] = nil
        }
        saveState()
        if isCancelled { answerCancel(of: pending, text: pending.text) }
    }

    // MARK: - The desktop chats' queue

    private func pendingDelivery(_ messageId: UUID) -> PendingDelivery? {
        state.pendingDeliveries.first { $0.clientMessageId == messageId }
    }

    private func updatePending(_ messageId: UUID, _ change: (inout PendingDelivery) -> Void) {
        guard let index = state.pendingDeliveries.firstIndex(where: { $0.clientMessageId == messageId }) else { return }
        change(&state.pendingDeliveries[index])
        saveState()
    }

    /// Marks the message to be taken back; the queue is asked on the next tick, or once its add has returned.
    private func requestWithdrawal(_ messageId: UUID, _ reason: WithdrawReason) {
        updatePending(messageId) { $0.withdrawal = reason }
        queueLooks[messageId] = nil
        publishDesktopThreads()
        wake()
    }

    private func noteTooLateToCancel(_ pending: PendingDelivery) {
        answerCancel(
            of: pending, text: nil,
            detail: Localization.string("engine.cancel.tooLate", "Too late to cancel: the continue was already sent."))
    }

    /// What became of the owner's cancel, once for every send.
    private func answerCancel(of pending: PendingDelivery, text: String?, detail: String? = nil) {
        guard notedKeys.insert("cancel|\(pending.clientMessageId)|\(pending.sentAt.timeIntervalSince1970)").inserted else { return }
        appendActivity(ActivityEntry(
            date: now, kind: .continueCancelled, threadId: pending.threadId,
            tab: pending.isDesktop ? GuardTarget.desktop(threadId: pending.threadId).activityLabel : nil, text: text,
            detail: detail, codexVersion: dependencies.codexVersion))
    }

    /// The message is not in the queue any more, and it wasn't taken back.
    private func noteLeftQueue(_ messageId: UUID) {
        updatePending(messageId) { $0.leftQueueAt = now }
        if let pending = pendingDelivery(messageId), pending.withdrawal == .cancelled { noteTooLateToCancel(pending) }
    }

    /// Follows every message that ChatGPT may still take from a queue. Runs after `trackSessions`, which has
    /// removed those the same scan confirmed.
    private func watchDesktopQueue() async {
        for pending in state.pendingDeliveries where pending.mayBeQueued {
            await watchQueued(pending.clientMessageId)
        }
        let open = Set(state.pendingDeliveries.map(\.clientMessageId))
        queueLooks = queueLooks.filter { open.contains($0.key) }
    }

    /// `now`: whatever was asked last, and when.
    private func watchQueued(_ messageId: UUID, now isUrgent: Bool = false) async {
        guard let delivery = dependencies.desktopDelivery, let first = pendingDelivery(messageId) else { return }
        if first.withdrawnAt != nil {
            await concludeWithdrawal(first)
            return
        }
        guard isUrgent || DesktopQueuePolicy.isDueForLook(first, lastLook: queueLooks[messageId], now: now) else { return }
        let appIsRunning = await dependencies.environment.desktopApp() == .running
        let id = first.threadId
        // At launch nothing has been read yet: then this only takes back what has been there too long.
        let gate = snapshot.flatMap { isFresh($0) ? $0.ordinaryUsageAllowed : nil }
        let session = scannedDesktop?[id], stopTurn = state.settledStops[id], isHealthy = effectiveHealth == .full
        let reason = DesktopQueuePolicy.withdrawal(
            of: first, session: session, stopTurn: stopTurn, gate: gate, isHealthy: isHealthy,
            appIsRunning: appIsRunning, settings: settings, now: now)
        if let reason { updatePending(messageId) { $0.withdrawal = $0.withdrawal ?? reason } }
        guard let pending = pendingDelivery(messageId) else { return }
        let wakes = DesktopQueuePolicy.isDueForWake(pending, now: now)
            && DesktopQueuePolicy.mayWake(session: session, stopTurn: stopTurn, gate: gate, isHealthy: isHealthy)
        guard pending.withdrawal != nil || wakes || pending.queuedSubmissionId == nil else { return }

        queueLooks[messageId] = now
        if pending.queuedSubmissionId == nil || wakes {
            let queue: DesktopQueueState
            do {
                queue = try await delivery.queueState(threadId: id, clientMessageId: messageId)
            } catch {
                await queueCallFailed(error, for: pending)
                return
            }
            desktopAppMissingSince = nil
            switch queue {
            case let .queued(itemId):
                updatePending(messageId) { $0.queuedSubmissionId = itemId }
            case let .busy(ownId?):
                updatePending(messageId) {
                    $0.queuedSubmissionId = ownId
                    $0.withdrawal = $0.withdrawal ?? .queueBusy
                }
            case .notQueued, .busy(nil):
                if pending.queuedSubmissionId != nil {
                    noteLeftQueue(messageId)
                } else if now.timeIntervalSince(pending.sentAt) > Self.confirmWindow {
                    // One empty queue right after an unknown outcome proves nothing; after this long it is
                    // clear that the message doesn't wait there, but not whether it was ever sent.
                    updatePending(messageId) { $0.leftQueueAt = $0.sentAt }
                    if let gone = pendingDelivery(messageId), gone.withdrawal == .cancelled { answerCancel(of: gone, text: gone.text) }
                }
                return
            }
        }
        if pendingDelivery(messageId)?.withdrawal != nil {
            await withdrawIfRequested(messageId)
        } else if wakes {
            // Written down first: a second link is never opened.
            updatePending(messageId) { $0.wokenAt = now }
            await dependencies.environment.wakeDesktopThread(id)
        }
    }

    private func withdrawIfRequested(_ messageId: UUID) async {
        guard let delivery = dependencies.desktopDelivery, let pending = pendingDelivery(messageId),
              pending.withdrawal != nil, pending.withdrawnAt == nil, let itemId = pending.queuedSubmissionId else { return }
        queueLooks[messageId] = now
        do {
            let removed = try await delivery.withdraw(threadId: pending.threadId, queuedSubmissionId: itemId)
            desktopAppMissingSince = nil
            // Quitting may ask while a tick does; one of the two is then told that the item is gone.
            if removed {
                updatePending(messageId) {
                    $0.withdrawnAt = now
                    $0.leftQueueAt = nil
                }
            } else if pendingDelivery(messageId)?.withdrawnAt == nil {
                // ChatGPT took it, or an earlier removal without an answer worked: the rollout tells.
                noteLeftQueue(messageId)
            }
        } catch {
            // Asked again on a later tick.
            await queueCallFailed(error, for: pending)
        }
    }

    /// A message can't be followed, let alone sent, once ChatGPT is uninstalled: after an hour it is
    /// forgotten. Any other failure is asked about again for as long as it takes.
    private func queueCallFailed(_ error: Error, for pending: PendingDelivery) async {
        Self.logger.notice("thread queue call failed: \(String(describing: error), privacy: .public)")
        guard case DesktopQueueError.appNotFound = error, await dependencies.environment.desktopApp() == .notInstalled else {
            desktopAppMissingSince = nil
            return
        }
        let since = desktopAppMissingSince ?? now
        desktopAppMissingSince = since
        guard now.timeIntervalSince(since) >= DesktopQueuePolicy.forgetAfterUninstall else { return }
        state.pendingDeliveries.removeAll { $0.clientMessageId == pending.clientMessageId }
        saveState()
        await skip(
            pending.threadId, Localization.string("diagnostics.desktop.missing", "ChatGPT app is not installed"),
            target: .desktop(threadId: pending.threadId))
    }

    /// The message was removed and no turn of ours has shown up in a later scan: it was not sent. The try
    /// still counts for the loop guard.
    private func concludeWithdrawal(_ pending: PendingDelivery) async {
        guard let withdrawnAt = pending.withdrawnAt, let reason = pending.withdrawal else { return }
        let id = pending.threadId
        let scannedLater = lastScanAt.map { $0.timeIntervalSince(withdrawnAt) >= DesktopQueuePolicy.withdrawSettle } ?? false
        let isKnown = scannedDesktop.map { $0[id]?.rolloutStatus ?? .read == .read } ?? false
        // A turn that has started since may be ours: its client id comes later than its start.
        let hasStarted = scannedDesktop?[id].map {
            $0.rolloutStatus == .read && DesktopQueuePolicy.hasMovedOn($0, from: state.settledStops[id])
        } ?? false
        guard scannedLater, (isKnown && !hasStarted) || now.timeIntervalSince(withdrawnAt) >= Self.confirmWindow else { return }
        state.pendingDeliveries.removeAll { $0.clientMessageId == pending.clientMessageId }
        if reason.resumesLater { state.settledStops[id] = nil }
        saveState()
        let target = GuardTarget.desktop(threadId: id)
        switch reason {
        case .notPickedUp where hasStarted:
            await skip(id, Self.reason(for: .notEligible(.userActed)), target: target)
        case .notPickedUp:
            await skip(id, Localization.string("engine.skip.desktopNotPickedUp", "ChatGPT didn't pick up the message, so it was withdrawn."), target: target)
        case .ownerActed:
            await skip(id, Self.reason(for: .notEligible(.userActed)), target: target)
        case .queueBusy:
            await skip(id, Self.desktopQueueBusyReason, target: target)
        // The owner did these, or the chat's normal flow tells what it waits for: no notification.
        case .cancelled:
            answerCancel(of: pending, text: pending.text)
        case .paused:
            logDesktop(.continueSkipped, id, text: pending.text, detail: Self.reason(for: .notEligible(.paused)))
        case .modeChanged:
            logDesktop(.continueSkipped, id, text: pending.text, detail: Self.reason(for: .notEligible(.autoContinueOff)))
        case .readOnly:
            logDesktop(.continueSkipped, id, text: pending.text, detail: Self.reason(for: .notEligible(.readOnly)))
        case .quit:
            logDesktop(.continueCancelled, id, text: pending.text, detail: "Limit Guard was quit")
        case .limitClosed:
            logDesktop(.continueSkipped, id, text: pending.text, detail: Self.reason(for: .waitForGate))
        case .appClosed:
            logDesktop(.continueSkipped, id, text: pending.text, detail: EngineNote.desktopClosed(threadId: id).detail)
        }
    }

    // MARK: - Continues

    /// Notice accepted, not paused, auto-continue on, protocol and state usable.
    private var automaticContinueAllowed: Bool {
        !Notice.mustShow(settings: settings) && !isPaused && settings.autoContinue && effectiveHealth == .full
    }

    private func runContinues() async {
        wantAwake = false
        waitsForContinue = false
        if let due = countdown, now >= due.until {
            countdown = nil
            await fire(due)
        }
        await giveUpExpiredDesktopStops()
        await sendFolderWaits()
        guard snapshot != nil else {
            publishNextAction(earliestWait: nil)
            return
        }
        var earliestWait: (date: Date, target: ContinueTarget)?
        for session in waitingSessions() {
            guard case let .usageLimit(_, turn) = session.lastStop else { continue }
            let id = session.threadId
            var closed = false
            if session.host == .desktop {
                await probeDesktopQueue(session)
                closed = !desktopAppIsRunning
            }
            if state.settledStops[id] == turn || state.pendingDeliveries.contains(where: { $0.threadId == id }) { continue }
            let target: GuardTarget
            if session.host == .desktop {
                target = .desktop(threadId: id)
                // Unticked while this tick was waiting on something.
                guard isGuarded(target) else { continue }
                guard continuesDesktop else {
                    await tellDesktopReady(id, turn: turn)
                    continue
                }
            } else {
                guard let tab = mapping.first(where: { $0.value == id })?.key, isGuarded(.terminal(tab)) else {
                    if mapping.values.contains(id) == false, automaticContinueAllowed { await noteUnmapped(session, turn: turn) }
                    continue
                }
                target = .terminal(tab)
            }
            if countdown?.threadId == id { continue }
            // Read again for every session: sending to the one before may have taken a new snapshot.
            guard let read = snapshot else { break }
            let text = continueText(for: session)
            let next = ContinueTarget(threadId: id, turnId: turn, text: text)
            let decision = ContinuePolicy.decide(inputs(session, read, settings: settings, loop: state.loop[id] ?? LoopRecord(), paused: isPaused))
            if session.host == .desktop {
                switch decision {
                case .waitUntil, .waitForGate:
                    rememberAwaited(id, turn: turn)
                    // Closed again: by the time it opens, the countdown is news.
                    if isFresh(read), read.ordinaryUsageAllowed == false { countdownTold[id] = nil }
                case .countdown, .send:
                    rememberAwaited(id, turn: turn)
                    if let failed = failedAdds[id], failed.turnId == turn, now < failed.retryAt {
                        waitsForContinue = true
                        wantAwake = true
                        if earliestWait.map({ failed.retryAt < $0.date }) ?? true { earliestWait = (failed.retryAt, next) }
                        continue
                    }
                default:
                    break
                }
            }
            switch decision {
            case .notEligible:
                continue
            case let .waitUntil(date):
                waitsForContinue = true
                // With ChatGPT closed there is no time to promise and nothing to stay awake for.
                if closed { continue }
                if date.timeIntervalSince(now) < Self.keepAwakeMaxWait { wantAwake = true }
                if earliestWait.map({ date < $0.date }) ?? true { earliestWait = (date, next) }
            case .waitForGate:
                waitsForContinue = true
                await noteStillReached(id, turn: turn)
                if closed { continue }
                wantAwake = true
                let check = PollSchedule.nextLimitsRead(
                    after: lastReadAttemptAt ?? now, snapshot: read,
                    stopResets: state.stops[id]?.resetsAt.map { [$0] } ?? [], continuePending: true)
                if earliestWait.map({ check < $0.date }) ?? true { earliestWait = (check, next) }
            case let .countdown(seconds):
                guard countdown == nil else { continue }
                if session.host == .desktop {
                    // It would end like the last one, in a failed read. Shown until the next one, to be cancelled.
                    guard readError == nil else {
                        waitsForContinue = true
                        if closed { continue }
                        wantAwake = true
                        let check = PollSchedule.nextLimitsRead(
                            after: lastReadAttemptAt ?? now, snapshot: read, stopResets: [], continuePending: true)
                        if earliestWait.map({ check < $0.date }) ?? true { earliestWait = (check, next) }
                        continue
                    }
                    guard await isDesktopReady(session, turn: turn), countdown == nil, mayStillSend(id, turn: turn, to: target)
                    else { continue }
                }
                let pid = currentTabs.first { $0.ref == target.tab }?.codexPid
                countdown = Countdown(
                    threadId: id, turnId: turn, text: text, until: now.addingTimeInterval(TimeInterval(seconds)), target: target, pid: pid)
                if session.host == .terminal || isNewCountdown(id, turn: turn, seconds: TimeInterval(seconds)) {
                    await note(.continueCountdown(threadId: id, turnId: turn, seconds: seconds), text: text, target: target)
                }
            case .send:
                guard countdown == nil else { continue }
                if session.host == .desktop {
                    await deliverToDesktop(id, turn: turn, text: text)
                } else {
                    await deliverAutomatically(session, turn: turn, text: text, target: target)
                }
            case .stopLoopGuard:
                settle(id, turn)
                await note(.loopStopped(threadId: id), target: target)
            case .stopRunaway:
                settle(id, turn)
                await note(.runawayStopped(threadId: id), target: target)
            }
        }
        // Awake as well until a queued message is taken or withdrawn.
        if countdown != nil || state.pendingDeliveries.contains(where: { $0.mayBeQueued && !$0.isUnconfirmed(now: now) }) {
            wantAwake = true
        }
        if limitIsBackUntold, let read = snapshot, isFresh(read), read.ordinaryUsageAllowed == true {
            // No desktop chat said it.
            limitIsBackUntold = false
            await note(.limitIsBack)
        }
        // Cancelled or paused while this tick was waiting on something.
        if let wait = earliestWait, isPaused || state.settledStops[wait.target.threadId] == wait.target.turnId { earliestWait = nil }
        publishNextAction(earliestWait: earliestWait)
        publishTabs()
    }

    /// Whether the owner has to be told about the countdown that starts now: its Cancel is their only chance.
    private func isNewCountdown(_ id: String, turn: String, seconds: TimeInterval) -> Bool {
        let until = now.addingTimeInterval(seconds)
        if let last = countdownTold[id], last.turnId == turn,
           now.timeIntervalSince(last.until) <= DesktopQueuePolicy.countdownRepeat,
           now.timeIntervalSince(last.toldAt) < DesktopQueuePolicy.countdownSilence {
            countdownTold[id]?.until = until
            return false
        }
        countdownTold[id] = ToldCountdown(turnId: turn, toldAt: now, until: until)
        return true
    }

    private func noteStillReached(_ threadId: String, turn: String) async {
        guard let resetsAt = state.stops[threadId]?.resetsAt, now.timeIntervalSince(resetsAt) > Self.stillReachedAfter else { return }
        await note(.limitStillReached, once: "stillReached|\(threadId)|\(turn)")
    }

    private func publishNextAction(earliestWait: (date: Date, target: ContinueTarget)?) {
        if let countdown {
            nextContinue = ContinueTarget(threadId: countdown.threadId, turnId: countdown.turnId, text: countdown.text)
            nextAction = NextAction(kind: .countdown(until: countdown.until, threadId: countdown.threadId, text: countdown.text))
        } else if let wait = earliestWait {
            nextContinue = wait.target
            nextAction = NextAction(kind: .continueAt(wait.date, threadId: wait.target.threadId, text: wait.target.text))
        } else {
            nextContinue = nil
            let armed = settings.autoSpendEnabled && !autoSpendBlocked && !isPaused
                && !Notice.mustShow(settings: settings) && effectiveHealth == .full
            nextAction = armed ? NextAction(kind: .autoSpendArmed(threshold: settings.autoSpendThreshold)) : nil
        }
    }

    /// The countdown ended: re-check everything right before sending (spec §7.2 step 4).
    private func fire(_ due: Countdown) async {
        if case .desktop = due.target {
            await deliverToDesktop(due.threadId, turn: due.turnId, text: due.text)
            return
        }
        guard let session = sessions.first(where: { $0.threadId == due.threadId }),
              case let .usageLimit(_, turn) = session.lastStop, turn == due.turnId, !session.userActivityAfterStop
        else {
            settle(due.threadId, due.turnId)
            await skip(due.threadId, Localization.string("engine.skip.sessionChanged", "The session changed during the countdown."), target: due.target)
            return
        }
        guard let ref = due.target.tab, let tab = currentTabs.first(where: { $0.ref == ref }), tab.codexPid == due.pid else {
            settle(due.threadId, due.turnId)
            await skip(due.threadId, Self.tabChangedReason, target: due.target)
            return
        }
        await deliverAutomatically(session, turn: turn, text: due.text, target: due.target)
    }

    /// Why a continue for `threadId` can't go to the tab `target` right now; nil when it can.
    private func obstacle(to target: GuardTarget, threadId: String) -> String? {
        guard loadedCwds != nil else { return Self.daemonReason }
        guard let tab = target.tab, mapping[tab] == threadId, isGuarded(target) else { return Self.tabChangedReason }
        return nil
    }

    private static var tabChangedReason: String {
        Localization.string("engine.skip.tabChanged", "The Terminal tab changed, so nothing was sent.")
    }

    private static var daemonReason: String {
        Localization.string("engine.skip.daemonUnreachable", "Codex daemon not reachable")
    }

    private func deliverAutomatically(_ session: SessionState, turn: String, text: String, target: GuardTarget) async {
        let id = session.threadId
        guard let read = snapshot else { return }
        if let reason = obstacle(to: target, threadId: id) {
            settle(id, turn)
            await skip(id, reason, target: target)
            return
        }
        let decision = ContinuePolicy.decide(inputs(session, read, settings: settings, loop: state.loop[id] ?? LoopRecord(), paused: isPaused))
        switch decision {
        case .countdown, .send:
            // Cancelled while this tick was waiting on something: nothing is sent.
            guard state.settledStops[id] != turn else { return }
            await send(threadId: id, turn: turn, text: text, tab: target.tab, reuse: nil)
        case .waitUntil, .waitForGate:
            // The gate closed again: the normal flow takes over on a later tick.
            return
        default:
            settle(id, turn)
            await skip(id, Self.reason(for: decision), target: target)
        }
    }

    /// A waiting session with no tab: when a guarded tab in its folder exists, the owner is told why
    /// nothing happens (D18), once per stop.
    private func noteUnmapped(_ session: SessionState, turn: String) async {
        let folder = TabMatcher.normalize(session.cwd)
        guard currentTabs.contains(where: { isGuarded(.terminal($0.ref)) && $0.cwd.map(TabMatcher.normalize) == folder }) else { return }
        let daemonDown = loadedCwds == nil
        let reason = daemonDown
            ? Self.daemonReason
            : Localization.string("engine.skip.ambiguous", "Several Codex tabs could be this session; continue it by hand.")
        await note(
            .continueSkipped(threadId: session.threadId, reason: reason),
            once: "unmapped|\(session.threadId)|\(turn)|\(daemonDown)")
    }

    private func runContinueNow(_ request: ManualContinue) async {
        guard !isTerminating else { return }
        if !bootstrapped { await runBootstrap() }
        settings = dependencies.settings()
        await scanSessions()
        await readLimits()
        await trackSessions()
        publishDesktopThreads()
        await continueByHand(request)
    }

    /// The rest of "Continue now", on a scan and a limits read of now. A cancelled one ends without a word:
    /// the cancel has been logged.
    private func continueByHand(_ request: ManualContinue) async {
        guard !request.isCancelled else { return }
        let threadId = request.threadId
        guard let session = sessions.first(where: { $0.threadId == threadId }),
              case let .usageLimit(_, turn) = session.lastStop, !session.userActivityAfterStop,
              let read = snapshot
        else {
            await skip(threadId, Localization.string("engine.skip.notWaiting", "This session isn't waiting on the usage limit."))
            return
        }
        let desktop = session.host == .desktop ? GuardTarget.desktop(threadId: threadId) : nil
        if desktop != nil, settings.desktopMode != .automatic {
            // Not offered in this mode, so only a late click gets here.
            appendActivity(ActivityEntry(
                date: now, kind: .continueSkipped, threadId: threadId, tab: desktop?.activityLabel,
                detail: "ChatGPT desktop chats are set to notify only", codexVersion: dependencies.codexVersion))
            return
        }
        var reuse: PendingDelivery?
        if let pending = state.pendingDeliveries.first(where: { $0.threadId == threadId }) {
            guard pending.isUnconfirmed(now: now) else {
                await skip(threadId, Localization.string("engine.skip.confirming", "The last continue is still being confirmed."), target: desktop)
                return
            }
            // "Send again": the same clientMessageId, so the rollout can still confirm the first one.
            reuse = pending
        }
        let obstacle: String?
        if desktop == nil {
            obstacle = (try? await dependencies.delivery.loadedThreadCwds()) == nil ? Self.daemonReason : nil
        } else {
            obstacle = await manualDesktopObstacle(session)
        }
        // The last chance to cancel: nothing below waits before the message is written down and sent.
        guard !request.isCancelled else { return }
        if let obstacle {
            await skip(threadId, obstacle, target: desktop)
            return
        }
        var manual = settings
        manual.autoContinue = true
        manual.countdownSeconds = 0
        // The owner asked: no loop guard or minimum gap, the gate and every other rule still apply.
        let decision = ContinuePolicy.decide(ContinueInputs(
            session: session, snapshot: read, snapshotAge: now.timeIntervalSince(read.readAt), health: effectiveHealth,
            settings: manual, loop: LoopRecord(), isGuarded: true, paused: false, now: now,
            stopInfo: state.stops[threadId]))
        guard decision == .send else {
            await skip(threadId, Self.reason(for: decision), target: desktop)
            return
        }
        endManualContinue(request)
        if countdown?.threadId == threadId { countdown = nil }
        if desktop != nil, folderUse(besides: session) != .free {
            folderWaits[threadId] = turn
            logDesktop(.continueScheduled, threadId, detail: "waits for another session in the same folder")
            if nextContinue?.threadId == threadId { publishNextAction(earliestWait: nil) }
            publishDesktopThreads()
            return
        }
        let text = reuse?.text ?? continueText(for: session)
        if desktop != nil {
            await sendToDesktop(threadId, turn: turn, text: text, reuse: reuse, isManual: true)
        } else {
            await send(threadId: threadId, turn: turn, text: text, tab: mapping.first { $0.value == threadId }?.key, reuse: reuse)
        }
        if nextContinue?.threadId == threadId { publishNextAction(earliestWait: nil) }
        publishTabs()
    }

    /// Writes down what is about to be sent and settles the stop. Nil, and nothing may be sent, when the
    /// state can't be saved first (D24).
    private func store(
        _ threadId: String, turn: String, text: String, target: GuardTarget?, reuse: PendingDelivery?, isManual: Bool = false
    ) async -> PendingDelivery? {
        // "Send again" keeps the client message id and starts over with everything else.
        var pending = PendingDelivery(
            threadId: threadId, clientMessageId: reuse?.clientMessageId ?? UUID(), text: reuse?.text ?? text, sentAt: now,
            host: target.map { $0.tab == nil } == true ? .desktop : nil)
        if isManual { pending.isManual = true }
        var next = state
        next.pendingDeliveries.removeAll { $0.clientMessageId == pending.clientMessageId }
        next.pendingDeliveries.append(pending)
        next.settledStops[threadId] = turn
        guard save(next) else {
            await skip(threadId, Localization.string("engine.skip.stateNotSaved", "The app's state couldn't be saved, so nothing was sent."), target: target)
            return nil
        }
        unconfirmedNoted.remove(pending.clientMessageId)
        // From here a cancel is too late: the next action no longer points at this continue.
        if countdown?.threadId == threadId { countdown = nil }
        if nextContinue?.threadId == threadId {
            nextContinue = nil
            nextAction = nil
        }
        return pending
    }

    /// A continue that may have reached Codex counts against the loop guard, confirmed or not.
    private func countSend(_ pending: PendingDelivery) {
        var loop = state.loop[pending.threadId] ?? LoopRecord()
        loop.consecutive += 1
        loop.lastSentAt = pending.sentAt
        state.loop[pending.threadId] = loop
        failedAdds[pending.threadId] = nil
        // Should this message be taken back and the stop continued again, that is another countdown.
        countdownTold[pending.threadId] = nil
        sentSinceRead = true
        saveState()
    }

    /// Stores the pending delivery, then sends it to a Terminal session. `tab` is nil when no tab could be
    /// matched to it ("Continue now").
    private func send(threadId: String, turn: String, text: String, tab: TabRef?, reuse: PendingDelivery?) async {
        let target = tab.map(GuardTarget.terminal)
        guard !isTerminating, let pending = await store(threadId, turn: turn, text: text, target: target, reuse: reuse) else { return }
        sendingThread = threadId
        let request = ContinueRequest(threadId: threadId, text: pending.text, clientMessageId: pending.clientMessageId, tab: tab)
        let result = await dependencies.delivery.deliver(request)
        sendingThread = nil
        switch result {
        case .sent:
            countSend(pending)
            await note(.continueSent(threadId: threadId), text: pending.text, target: target)
        case let .refused(reason):
            // Nothing was sent; the stop stays settled, the owner can still continue it by hand.
            state.pendingDeliveries.removeAll { $0.clientMessageId == pending.clientMessageId }
            saveState()
            await skip(threadId, reason, target: target)
        case let .failed(reason):
            // The outcome is unknown: confirm through the rollout, never resend automatically.
            countSend(pending)
            appendActivity(ActivityEntry(
                date: now, kind: .error, threadId: threadId, tab: target?.activityLabel, text: pending.text,
                detail: "delivery outcome unknown: \(reason)", codexVersion: dependencies.codexVersion))
        }
        publishTabs()
    }

    private func settle(_ threadId: String, _ turn: String) {
        state.settledStops[threadId] = turn
        saveState()
        publishTabs()
    }

    private func continueText(for session: SessionState) -> String {
        ContinueText.resolve(sample: session.languageSample, table: settings.continueTexts, fallback: settings.fallbackText).text
    }

    private func inputs(_ session: SessionState, _ read: AccountSnapshot, settings: Settings, loop: LoopRecord, paused: Bool) -> ContinueInputs {
        ContinueInputs(
            session: session, snapshot: read, snapshotAge: now.timeIntervalSince(read.readAt), health: effectiveHealth,
            settings: settings, loop: loop, isGuarded: true, paused: paused, now: now,
            stopInfo: state.stops[session.threadId])
    }

    static func reason(for decision: ContinueDecision) -> String {
        switch decision {
        case .notEligible(.finished): return Localization.string("engine.skip.finished", "The session's last turn finished.")
        case .notEligible(.otherError): return Localization.string("engine.skip.otherError", "The session stopped with another error.")
        case .notEligible(.userActed): return Localization.string("engine.skip.userActed", "You typed in the session after the stop.")
        case .notEligible(.tooOld): return Localization.string("engine.skip.tooOld", "The stop is too old to continue.")
        case .notEligible(.notGuarded): return Localization.string("engine.skip.notGuarded", "The tab isn't guarded.")
        case .notEligible(.paused): return Localization.string("engine.skip.paused", "Limit Guard is paused.")
        case .notEligible(.readOnly):
            return Localization.string("engine.skip.readOnly", "Codex changed how it reports usage, so automatic actions are paused.")
        case .notEligible(.noticeNotAccepted):
            return Localization.string("engine.skip.notice", "The legal notice hasn't been accepted yet.")
        case .notEligible(.autoContinueOff): return Localization.string("engine.skip.autoContinueOff", "Auto-continue is off.")
        case .waitUntil, .waitForGate: return Localization.string("engine.skip.limitNotBack", "Codex still reports the limit as reached.")
        case .stopLoopGuard: return Localization.string("engine.skip.loopGuard", "Stopped after the maximum number of tries.")
        case .stopRunaway:
            return Localization.string("engine.skip.runaway", "Stopped: the last continued turns each ended within a minute.")
        case .countdown, .send: return ""
        }
    }

    // MARK: - Keep-awake and polling

    /// On between a guarded usage-limit stop and its continue when the wait is under 6 h (D14).
    private func updateKeepAwake() async {
        let on = settings.keepAwake && wantAwake
        guard on != keepAwakeOn else { return }
        keepAwakeOn = on
        await dependencies.environment.setKeepAwake(on)
    }

    private func scheduleNextRead() {
        let waiting = Set(waitingSessions().map(\.threadId))
        let resets = state.stops.filter { waiting.contains($0.key) }.compactMap(\.value.resetsAt)
        // A queued message that can't be taken back is kept, but doesn't set the pace for days.
        let pending = countdown != nil || waitsForContinue
            || state.pendingDeliveries.contains { now.timeIntervalSince($0.sentAt) <= Self.pendingMaxAge }
        nextLimitsReadAt = PollSchedule.nextLimitsRead(
            after: lastReadAttemptAt ?? now, snapshot: snapshot, stopResets: resets, continuePending: pending)
    }

    // MARK: - Notes, activity, state

    private func skip(_ threadId: String, _ reason: String, target: GuardTarget? = nil) async {
        await note(.continueSkipped(threadId: threadId, reason: reason), target: target)
    }

    /// Logs the note and, when its toggle is on, hands it to the environment. `once` drops repeats.
    private func note(_ note: EngineNote, text: String? = nil, target: GuardTarget? = nil, detail: String? = nil, once key: String? = nil) async {
        if let key, !notedKeys.insert(key).inserted { return }
        // The countdown's notification goes with it, so one that starts over has to be told again.
        if note.endsCountdown, let id = note.threadId { countdownTold[id] = nil }
        appendActivity(ActivityEntry(
            date: now, kind: note.activityKind, threadId: note.threadId, tab: target?.activityLabel, text: text,
            detail: detail ?? note.detail, codexVersion: dependencies.codexVersion))
        if note.isEnabled(in: settings.notify) { await dependencies.environment.notify(note) }
    }

    private func appendActivity(_ entry: ActivityEntry) {
        do {
            try activity.append(entry)
        } catch {
            Self.logger.error("activity not saved: \(String(describing: error), privacy: .public)")
        }
    }

    /// Saves `next` and makes it the current state; false (and nothing changed) when it could not be saved.
    private func save(_ next: AppState) -> Bool {
        guard !stateUnusable else { return false }
        do {
            try stateStore.save(next)
            state = next
            return true
        } catch {
            Self.logger.error("state not saved: \(String(describing: error), privacy: .public)")
            return false
        }
    }

    private func saveState() {
        _ = save(state)
    }
}

/// Resumes a continuation with whichever answer comes first.
@MainActor
private final class FirstAnswer {
    private var continuation: CheckedContinuation<Bool, Never>?

    init(_ continuation: CheckedContinuation<Bool, Never>) { self.continuation = continuation }

    func give(_ answer: Bool) {
        continuation?.resume(returning: answer)
        continuation = nil
    }
}
