import Foundation
import SQLite3
import Testing
@testable import LimitGuardCore

// MARK: - Test doubles

private let t0 = Date(timeIntervalSince1970: 1_790_000_000)
private let turkishSample = "Lütfen bu projedeki testleri çalıştır ve başarısız olanları düzelt, sonra bana kısa bir özet ver."
private let tty1 = "/dev/ttys001"
private let tty2 = "/dev/ttys002"
private let consumeMethod = "account/rateLimitResetCredit/consume"
private let limitsMethod = "account/rateLimits/read"

/// Manual time: tests drive the Engine through `tick()` and move the clock themselves.
final class TestClock: EngineClock, @unchecked Sendable {
    private let lock = NSLock()
    private var _now: Date

    init(_ now: Date) { _now = now }

    var now: Date { lock.withLock { _now } }

    func advance(by seconds: TimeInterval) {
        lock.withLock { _now = _now.addingTimeInterval(seconds) }
    }

    func sleep(until date: Date) async throws {
        while now < date { try await Task.sleep(for: .milliseconds(5)) }
    }
}

private final class Box<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: Value
    init(_ value: Value) { _value = value }
    var value: Value {
        get { lock.withLock { _value } }
        set { lock.withLock { _value = newValue } }
    }
}

private final class FakeSessions: SessionSource, @unchecked Sendable {
    let current = Box<[SessionState]>([])
    func scan(now: Date) async -> [SessionState] { current.value }
}

private final class FakeEnvironment: EngineEnvironment, @unchecked Sendable {
    /// nil: the process listing fails.
    let tabs = Box<[TerminalTab]?>([])
    let notes = Box<[EngineNote]>([])
    let keepAwake = Box<[Bool]>([])

    func terminalTabs() async -> [TerminalTab]? { tabs.value }
    func notify(_ note: EngineNote) async { notes.value.append(note) }
    func setKeepAwake(_ on: Bool) async { keepAwake.value.append(on) }
}

/// A delivery whose `deliver` waits until `release()`, to hold a send in flight.
private final class SuspendingDelivery: EngineDelivery, @unchecked Sendable {
    let cwds: [String: String]
    let requests = Box<[ContinueRequest]>([])
    private let lock = NSLock()
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var released = false

    init(cwds: [String: String]) { self.cwds = cwds }

    func loadedThreadCwds() async throws -> [String: String] { cwds }

    func deliver(_ request: ContinueRequest) async -> DeliveryResult {
        requests.value.append(request)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let go = lock.withLock { () -> Bool in
                if released { return true }
                waiting.append(continuation)
                return false
            }
            if go { continuation.resume() }
        }
        return .sent
    }

    func release() {
        let all = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            released = true
            defer { waiting = [] }
            return waiting
        }
        all.forEach { $0.resume() }
    }
}

/// Polls until `condition` holds (at most about 2 s).
@MainActor
private func waitUntil(_ condition: () -> Bool) async throws {
    for _ in 0..<2000 where !condition() { try await Task.sleep(for: .milliseconds(1)) }
    #expect(condition())
}

private func acceptedSettings(_ change: (inout Settings) -> Void = { _ in }) -> Settings {
    var settings = Settings()
    settings.noticeAcceptedVersion = Notice.currentVersion
    settings.noticeAcceptedAt = t0
    change(&settings)
    return settings
}

private func limitsJSON(
    allowed: Bool?, five: Double = 100, fiveResets: Date? = t0.addingTimeInterval(3600),
    weekly: Double = 50, weeklyResets: Date? = t0.addingTimeInterval(5 * 86_400),
    accountId: String = "acct-1", reached: String? = nil, credits: [(String, Date?)] = []
) -> String {
    var root: [String: Any] = ["accountId": accountId]
    if let allowed { root["ordinaryUsageAllowed"] = allowed }
    var primary: [String: Any] = ["usedPercent": five, "windowDurationMins": 300]
    if let fiveResets { primary["resetsAt"] = Int(fiveResets.timeIntervalSince1970) }
    var secondary: [String: Any] = ["usedPercent": weekly, "windowDurationMins": 10_080]
    if let weeklyResets { secondary["resetsAt"] = Int(weeklyResets.timeIntervalSince1970) }
    var limits: [String: Any] = ["primary": primary, "secondary": secondary, "planType": "plus"]
    if let reached { limits["rateLimitReachedType"] = reached }
    root["rateLimits"] = limits
    root["rateLimitResetCredits"] = [
        "availableCount": credits.count,
        "credits": credits.map { id, expires -> [String: Any] in
            var credit: [String: Any] = ["id": id, "status": "available", "grantedAt": Int(t0.timeIntervalSince1970) - 86_400]
            if let expires { credit["expiresAt"] = Int(expires.timeIntervalSince1970) }
            return credit
        },
    ]
    let data = try! JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
    return String(decoding: data, as: UTF8.self)
}

private func waiting(
    _ id: String = "th1", at: Date = t0, turn: String = "turn-1", cwd: String = "/p",
    durations: [TimeInterval] = [], activity: Bool = false, seen: Set<String> = []
) -> SessionState {
    SessionState(
        threadId: id, cwd: cwd, originator: "codex-tui", lastStop: .usageLimit(at: at, turnId: turn),
        userActivityAfterStop: activity, lastActivityAt: at, lastTurnDurations: durations,
        languageSample: turkishSample, seenClientMessageIds: seen)
}

private func finished(_ id: String = "th1", at: Date) -> SessionState {
    SessionState(
        threadId: id, cwd: "/p", originator: "codex-tui", lastStop: .none, userActivityAfterStop: false,
        lastActivityAt: at, lastTurnDurations: [300], languageSample: turkishSample, seenClientMessageIds: [])
}

private func tab(_ tty: String = tty1, cwd: String? = "/p", pid: Int32 = 100, started: String? = nil) -> TerminalTab {
    TerminalTab(ref: ref(tty, pid: pid, started: started), title: "p", cwd: cwd, codexPid: pid, busy: false)
}

/// The tab's identity: tty, Codex pid and that process's start time.
private func ref(_ tty: String = tty1, pid: Int32 = 100, started: String? = nil) -> TabRef {
    TabRef(windowId: 0, tabIndex: 0, tty: tty, pid: pid, startTime: started ?? "start-\(pid)")
}

/// One Engine with fakes for codex (reads + consume), the shared daemon (delivery), the sessions
/// and the system, over a temporary data directory.
@MainActor
private final class Harness {
    let dir: TemporaryDirectory
    let clock = TestClock(t0)
    let account = FakeAppServer()
    let daemon = FakeAppServer()
    let sessions = FakeSessions()
    let env = FakeEnvironment()
    let settings: Box<Settings>
    let engine: Engine

    init(settings: Settings = acceptedSettings(), delivery: EngineDelivery? = nil, prepare: (URL) throws -> Void = { _ in }) throws {
        dir = try TemporaryDirectory()
        try prepare(dir.url)
        self.settings = Box(settings)
        let clock = clock
        let account = account
        let daemon = daemon
        let service = CodexAccountService(
            client: AppServerClient(transportFactory: { account }, clientName: "test", clientVersion: "0", backoff: [.zero]),
            now: { clock.now })
        let delivery = delivery ?? AppServerDelivery(
            client: AppServerClient(transportFactory: { daemon }, clientName: "test", clientVersion: "0", backoff: [.zero]))
        let box = self.settings
        engine = Engine(Engine.Dependencies(
            clock: clock, environment: env, account: service, sessions: sessions, delivery: delivery,
            dataDirectory: dir.url, settings: { box.value }, codexVersion: "codex-cli 0.0.0-test",
            resetSleeper: { _ in }))
    }

    deinit { dir.remove() }

    func limits(_ json: String) { account.script(limitsMethod, result: json) }

    /// The daemon has `threads` loaded, all in `cwd`.
    func loaded(_ threads: [String], cwd: String = "/p") {
        let ids = threads.map { "\"\($0)\"" }.joined(separator: ",")
        daemon.script("thread/loaded/list", result: #"{"data":[\#(ids)],"nextCursor":null}"#)
        daemon.script("thread/read", result: #"{"thread":{"cwd":"\#(cwd)","status":{"type":"systemError"},"ephemeral":false}}"#)
        daemon.script("turn/start", result: #"{"turn":{"id":"t-new","status":"inProgress"}}"#)
    }

    func turnStarts() -> [[String: Any]] {
        daemon.sentLines.compactMap { line in
            guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  object["method"] as? String == "turn/start" else { return nil }
            return object["params"] as? [String: Any]
        }
    }

    func sentText(_ params: [String: Any]) -> String? {
        ((params["input"] as? [[String: Any]])?.first)?["text"] as? String
    }

    func clientId(_ params: [String: Any]) -> String? { params["clientUserMessageId"] as? String }

    func consumes() -> [FakeAppServer.Request] { account.requests.filter { $0.method == consumeMethod } }

    func storedState() throws -> AppState {
        try #require(try JSONStore<AppState>(url: dir.url.appending(path: "state.json"), schemaVersion: 1).load())
    }

    func activity() throws -> [ActivityEntry] {
        try ActivityLog(url: dir.url.appending(path: "activity.json")).entries()
    }

    var notes: [EngineNote] { env.notes.value }

    func skips(_ thread: String = "th1") -> [String] {
        notes.compactMap { note in
            if case let .continueSkipped(id, reason) = note, id == thread { return reason }
            return nil
        }
    }

    /// Advances the clock in `step`s for `total` seconds, ticking after each step.
    func run(for total: TimeInterval, step: TimeInterval = 30) async {
        var elapsed: TimeInterval = 0
        while elapsed < total {
            clock.advance(by: step)
            elapsed += step
            await engine.tick()
        }
    }

    /// A guarded tab in /p running Codex for thread `th1`, which is waiting on a usage-limit stop.
    func standardWaitingSetup(guarded: Bool = true) {
        sessions.current.value = [waiting()]
        env.tabs.value = [tab()]
        loaded(["th1"])
        if guarded { engine.setGuarded(ref(), true) }
    }
}

// MARK: - Engine

@Suite("Engine")
@MainActor
struct EngineTests {
    /// The last limits read's failure is published by kind, so the popover can say "not signed in".
    @Test func readFailureIsPublishedByKind() async throws {
        let h = try Harness()
        h.account.scriptError(limitsMethod, code: -32600, message: "Unauthorized: please run codex login")
        await h.engine.tick()
        #expect(h.engine.readFailure == .notSignedIn)
        #expect(h.engine.readError != nil)

        h.limits(limitsJSON(allowed: true, five: 10))
        h.clock.advance(by: 600)
        await h.engine.tick()
        #expect(h.engine.readFailure == nil)
        #expect(h.engine.readError == nil)
    }

    @Test func happyPathContinues() async throws {
        let h = try Harness()
        h.standardWaitingSetup()
        h.limits(limitsJSON(allowed: false, five: 100, fiveResets: t0.addingTimeInterval(3600)))
        await h.engine.tick()
        #expect(h.turnStarts().isEmpty)
        #expect(h.engine.nextAction == NextAction(kind: .continueAt(t0.addingTimeInterval(3600), threadId: "th1", text: "devam et")))

        h.clock.advance(by: 3600)
        h.limits(limitsJSON(allowed: true, five: 0, fiveResets: t0.addingTimeInterval(6 * 3600)))
        await h.engine.tick()
        #expect(h.turnStarts().isEmpty)
        #expect(h.notes.contains(.continueCountdown(threadId: "th1", turnId: "turn-1", seconds: 10)))
        #expect(h.engine.nextAction == NextAction(kind: .countdown(until: t0.addingTimeInterval(3610), threadId: "th1", text: "devam et")))

        h.clock.advance(by: 10)
        await h.engine.tick()
        let starts = h.turnStarts()
        #expect(starts.count == 1)
        #expect(starts.first.flatMap(h.sentText) == "devam et")
        #expect(starts.first?["threadId"] as? String == "th1")
        #expect(h.notes.contains(.continueSent(threadId: "th1")))
        let pending = try h.storedState().pendingDeliveries
        #expect(pending.count == 1)
        #expect(pending.first?.clientMessageId.uuidString.lowercased() == starts.first.flatMap(h.clientId))
        #expect(try h.activity().contains { $0.kind == .continueSent && $0.text == "devam et" && $0.tab == tty1 })
    }

    @Test func recheckBeforeSendAborts() async throws {
        let h = try Harness()
        h.standardWaitingSetup()
        h.limits(limitsJSON(allowed: true, five: 0))
        await h.engine.tick()
        #expect(h.notes.contains(.continueCountdown(threadId: "th1", turnId: "turn-1", seconds: 10)))

        h.sessions.current.value = [waiting(activity: true)]
        h.clock.advance(by: 10)
        await h.engine.tick()
        await h.run(for: 300)
        #expect(h.turnStarts().isEmpty)
        #expect(h.skips().count == 1)
    }

    @Test func cancelDuringCountdown() async throws {
        let h = try Harness()
        h.standardWaitingSetup()
        h.limits(limitsJSON(allowed: true, five: 0))
        await h.engine.tick()
        #expect(h.engine.nextAction != nil)

        h.engine.cancelNextAction()
        #expect(h.engine.nextAction == nil)
        await h.run(for: 900)
        #expect(h.turnStarts().isEmpty)
        #expect(try h.activity().contains { $0.kind == .continueCancelled && $0.threadId == "th1" })
    }

    @Test func unconfirmedIsNeverResent() async throws {
        let h = try Harness()
        h.standardWaitingSetup()
        h.limits(limitsJSON(allowed: true, five: 0))
        await h.engine.tick()
        h.clock.advance(by: 10)
        await h.engine.tick()
        #expect(h.turnStarts().count == 1)

        await h.run(for: 150)
        #expect(h.notes.filter { $0 == .unconfirmed(threadId: "th1") }.count == 1)
        await h.run(for: 600)
        #expect(h.turnStarts().count == 1)
        #expect(h.notes.filter { $0 == .unconfirmed(threadId: "th1") }.count == 1)
        #expect(try h.activity().contains { $0.kind == .unconfirmed })
    }

    @Test func wakeRunsMissedContinueOnce() async throws {
        let h = try Harness()
        h.standardWaitingSetup()
        h.limits(limitsJSON(allowed: false, five: 100, fiveResets: t0.addingTimeInterval(3600)))
        await h.engine.tick()

        // The Mac slept through the reset.
        h.clock.advance(by: 3 * 3600)
        h.limits(limitsJSON(allowed: true, five: 0, fiveResets: t0.addingTimeInterval(8 * 3600)))
        await h.engine.tick()
        #expect(h.turnStarts().isEmpty)
        h.clock.advance(by: 10)
        await h.engine.tick()
        await h.run(for: 600)
        #expect(h.turnStarts().count == 1)
    }

    @Test func autoSpendThenContinue() async throws {
        let h = try Harness(settings: acceptedSettings { $0.autoSpendEnabled = true })
        h.standardWaitingSetup()
        let weeklyResets = t0.addingTimeInterval(3 * 86_400)
        let credits: [(String, Date?)] = [("c-late", t0.addingTimeInterval(10 * 86_400)), ("c-early", t0.addingTimeInterval(2 * 86_400))]
        h.account.scriptQueue(limitsMethod, [.result(limitsJSON(
            allowed: false, five: 40, weekly: 97, weeklyResets: weeklyResets, reached: "weekly", credits: credits))])
        h.limits(limitsJSON(allowed: true, five: 0, weekly: 0, weeklyResets: weeklyResets, credits: [("c-late", t0.addingTimeInterval(10 * 86_400))]))
        h.account.script(consumeMethod, result: #"{"outcome":"reset"}"#)

        await h.engine.tick()
        let consumes = h.consumes()
        #expect(consumes.count == 1)
        #expect(consumes.first?.params["creditId"] == "c-early")
        let methods = h.account.requests.map(\.method)
        let consumeIndex = try #require(methods.firstIndex(of: consumeMethod))
        #expect(methods[(consumeIndex + 1)...].contains(limitsMethod))
        #expect(h.notes.contains(.resetUsed(.reset)))
        #expect(try h.storedState().stops["th1"]?.isWeekly == true)

        h.clock.advance(by: 10)
        await h.engine.tick()
        await h.run(for: 300)
        #expect(h.turnStarts().count == 1)
        #expect(h.consumes().count == 1)
    }

    @Test func markerWrittenBeforeAutoSpend() async throws {
        let h = try Harness(settings: acceptedSettings { $0.autoSpendEnabled = true })
        h.standardWaitingSetup()
        h.limits(limitsJSON(allowed: false, five: 40, weekly: 98, reached: "weekly", credits: [("c1", nil)]))
        h.account.script(consumeMethod, result: #"{"outcome":"nothingToReset"}"#)
        let stateURL = h.dir.url.appending(path: "state.json")
        let seen = Box<AutoSpendMarker?>(nil)
        h.account.onRequest = { request in
            if request.method == consumeMethod {
                seen.value = (try? JSONStore<AppState>(url: stateURL, schemaVersion: 1).load())?.autoSpend
            }
        }
        await h.engine.tick()
        #expect(h.consumes().count == 1)
        #expect(seen.value == AutoSpendMarker(accountId: "acct-1", spentAt: t0))
        // Kept whatever the outcome.
        #expect(try h.storedState().autoSpend == AutoSpendMarker(accountId: "acct-1", spentAt: t0))
        #expect(h.notes.contains(.resetUsed(.nothingToReset)))
    }

    @Test func unknownSpendDisablesAutoSpend() async throws {
        let h = try Harness(settings: acceptedSettings { $0.autoSpendEnabled = true })
        h.standardWaitingSetup()
        h.limits(limitsJSON(allowed: false, five: 40, weekly: 98, accountId: "acct-1", reached: "weekly", credits: [("c1", nil)]))
        h.account.scriptError(consumeMethod, code: -32000, message: "boom")
        await h.engine.tick()
        #expect(h.consumes().count == 1)
        #expect(h.notes.contains { if case .readOnly = $0 { return true } else { return false } })

        // Another account would be allowed by the one-per-week marker; the unknown result blocks it.
        h.limits(limitsJSON(allowed: false, five: 40, weekly: 98, accountId: "acct-2", reached: "weekly", credits: [("c2", nil)]))
        await h.run(for: 900, step: 60)
        #expect(h.consumes().count == 1)
    }

    @Test func resumePendingAtLaunchUsesStoredKey() async throws {
        let key = UUID()
        let h = try Harness { dir in
            let store = JSONStore<LedgerFile>(url: dir.appending(path: "reset-ledger.json"), schemaVersion: 1)
            try store.save(LedgerFile(entries: [LedgerEntry(
                idempotencyKey: key, creditId: "c-stored", reason: .manual, createdAt: t0.addingTimeInterval(-600), attempts: 1)]))
        }
        h.limits(limitsJSON(allowed: false))
        h.account.script(consumeMethod, result: #"{"outcome":"reset"}"#)
        await h.engine.tick()
        let consumes = h.consumes()
        #expect(consumes.count == 1)
        #expect(consumes.first?.params["idempotencyKey"] == key.uuidString.lowercased())
        #expect(consumes.first?.params["creditId"] == "c-stored")
        #expect(h.notes.contains(.resetUsed(.reset)))
        let ledger = try JSONStore<LedgerFile>(url: h.dir.url.appending(path: "reset-ledger.json"), schemaVersion: 1).load()
        #expect(ledger?.entries.isEmpty == true)
    }

    @Test func expiredLedgerEntryIsNotedNotSent() async throws {
        let h = try Harness { dir in
            let store = JSONStore<LedgerFile>(url: dir.appending(path: "reset-ledger.json"), schemaVersion: 1)
            try store.save(LedgerFile(entries: [LedgerEntry(
                idempotencyKey: UUID(), creditId: "c-old", reason: .auto, createdAt: t0.addingTimeInterval(-25 * 3600), attempts: 4)]))
        }
        h.limits(limitsJSON(allowed: false))
        await h.engine.tick()
        #expect(h.consumes().isEmpty)
        #expect(h.notes.contains(.resetResultUnknown(creditId: "c-old")))
    }

    @Test func limitIsBackNotifiesOnce() async throws {
        let h = try Harness()
        h.limits(limitsJSON(allowed: false))
        await h.engine.tick()
        h.limits(limitsJSON(allowed: true, five: 0))
        await h.run(for: 1800, step: 60)
        #expect(h.notes.filter { $0 == .limitIsBack }.count == 1)
    }

    @Test func noticeNotAcceptedDoesNothing() async throws {
        let h = try Harness(settings: { var s = Settings(); s.autoSpendEnabled = true; return s }())
        h.standardWaitingSetup()
        h.limits(limitsJSON(allowed: true, five: 0, weekly: 99, credits: [("c1", nil)]))
        h.account.script(consumeMethod, result: #"{"outcome":"reset"}"#)
        await h.engine.tick()
        await h.run(for: 600)
        #expect(h.turnStarts().isEmpty)
        #expect(h.consumes().isEmpty)
        #expect(h.engine.snapshot?.ordinaryUsageAllowed == true)
    }

    @Test func keepAwakeOnlyWhileWaiting() async throws {
        let h = try Harness()
        h.standardWaitingSetup()
        h.limits(limitsJSON(allowed: false, five: 100, fiveResets: t0.addingTimeInterval(3600)))
        await h.engine.tick()
        #expect(h.env.keepAwake.value == [true])

        h.clock.advance(by: 3600)
        h.limits(limitsJSON(allowed: true, five: 0))
        await h.engine.tick()
        h.clock.advance(by: 10)
        await h.engine.tick()
        #expect(h.turnStarts().count == 1)
        #expect(h.env.keepAwake.value == [true, false])
    }

    @Test func keepAwakeNotForLongWaits() async throws {
        let h = try Harness()
        h.standardWaitingSetup()
        h.limits(limitsJSON(allowed: false, five: 100, fiveResets: t0.addingTimeInterval(7 * 3600)))
        await h.engine.tick()
        #expect(h.env.keepAwake.value.isEmpty)
    }

    @Test func stopInfoRecordedOnFirstSightAndCleared() async throws {
        let h = try Harness()
        h.standardWaitingSetup()
        h.limits(limitsJSON(allowed: false, five: 100, fiveResets: t0.addingTimeInterval(3600)))
        await h.engine.tick()
        let recorded = StopInfo(turnId: "turn-1", isWeekly: false, resetsAt: t0.addingTimeInterval(3600))
        #expect(try h.storedState().stops["th1"] == recorded)

        // The live window moves on; the recorded classification stays.
        h.limits(limitsJSON(allowed: false, five: 100, fiveResets: t0.addingTimeInterval(9000), weekly: 100))
        h.clock.advance(by: 60)
        await h.engine.tick()
        #expect(try h.storedState().stops["th1"] == recorded)

        h.sessions.current.value = [finished(at: t0.addingTimeInterval(120))]
        h.clock.advance(by: 60)
        await h.engine.tick()
        #expect(try h.storedState().stops["th1"] == nil)
    }

    @Test func unguardedTabIsNotContinued() async throws {
        let h = try Harness()
        h.standardWaitingSetup(guarded: false)
        h.limits(limitsJSON(allowed: true, five: 0))
        await h.engine.tick()
        await h.run(for: 600)
        #expect(h.turnStarts().isEmpty)
        #expect(h.engine.tabs.count == 1)
        #expect(h.engine.tabs.first?.isGuarded == false)
        #expect(h.engine.tabs.first?.threadId == "th1")
        #expect(h.engine.tabs.first?.isWaiting == true)
        #expect(h.env.keepAwake.value.isEmpty)
    }

    @Test func ambiguousTabsAreNotContinued() async throws {
        let h = try Harness()
        h.sessions.current.value = [waiting("th1"), waiting("th2", turn: "turn-2")]
        h.env.tabs.value = [tab(tty1, pid: 100), tab(tty2, pid: 200)]
        h.loaded(["th1", "th2"])
        h.engine.setGuarded(ref(tty1), true)
        h.engine.setGuarded(ref(tty2, pid: 200), true)
        h.limits(limitsJSON(allowed: true, five: 0))
        await h.engine.tick()
        await h.run(for: 600)
        #expect(h.turnStarts().isEmpty)
        #expect(h.skips("th1").count == 1)
        #expect(h.skips("th2").count == 1)
    }

    /// The empty thread a TUI opens at start stays loaded after `/resume`; the scanner does not know it,
    /// so the tab pairs with the real session, and the popover shows the same pairing.
    @Test func unknownLoadedThreadDoesNotMakeTheTabAmbiguous() async throws {
        let h = try Harness()
        h.sessions.current.value = [waiting("th1")]
        h.env.tabs.value = [tab()]
        h.loaded(["th1", "empty-thread"])
        h.limits(limitsJSON(allowed: true, five: 0))
        await h.engine.tick()
        #expect(h.engine.tabs.first?.threadId == "th1")
        let rows = SessionsPresentation.rows(
            tabs: h.engine.tabs, sessions: h.engine.sessions, snapshot: h.engine.snapshot, now: h.clock.now)
        #expect(rows.map(\.state) == [.waitingNotGuarded])
        #expect(rows.first?.threadId == "th1")
    }

    /// Two real sessions in the tab's folder stay ambiguous (D18), in the Engine and in the popover.
    @Test func twoKnownThreadsInOneFolderStayAmbiguous() async throws {
        let h = try Harness()
        h.sessions.current.value = [waiting("th1"), finished("th2", at: t0)]
        h.env.tabs.value = [tab()]
        h.loaded(["th1", "th2", "empty-thread"])
        h.limits(limitsJSON(allowed: true, five: 0))
        await h.engine.tick()
        #expect(h.engine.tabs.first?.threadId == nil)
        let rows = SessionsPresentation.rows(
            tabs: h.engine.tabs, sessions: h.engine.sessions, snapshot: h.engine.snapshot, now: h.clock.now)
        #expect(rows.map(\.state) == [.ambiguous])
    }

    @Test func daemonUnreachableSkipsWithNote() async throws {
        let h = try Harness()
        h.sessions.current.value = [waiting()]
        h.env.tabs.value = [tab()]
        h.engine.setGuarded(ref(), true)
        h.daemon.scriptError("thread/loaded/list", code: -32000, message: "no daemon")
        h.limits(limitsJSON(allowed: true, five: 0))
        await h.engine.tick()
        await h.run(for: 600)
        #expect(h.turnStarts().isEmpty)
        #expect(h.skips() == ["Codex daemon not reachable"])
    }

    @Test func daemonDownAtSendTimeSkipsWithNote() async throws {
        let h = try Harness()
        h.standardWaitingSetup()
        h.limits(limitsJSON(allowed: true, five: 0))
        await h.engine.tick()
        #expect(h.notes.contains(.continueCountdown(threadId: "th1", turnId: "turn-1", seconds: 10)))
        h.daemon.scriptError("thread/loaded/list", code: -32000, message: "no daemon")
        h.clock.advance(by: 10)
        await h.engine.tick()
        await h.run(for: 300)
        #expect(h.turnStarts().isEmpty)
        #expect(h.skips() == ["Codex daemon not reachable"])
    }

    /// Lets the current stop of `th1` be continued (countdown 0) and confirms the continue in the rollout.
    private func continueAndConfirm(_ h: Harness, turn: String, duration: TimeInterval) async throws {
        h.clock.advance(by: 130)
        let before = h.turnStarts().count
        h.sessions.current.value = [waiting(at: h.clock.now, turn: turn, durations: [duration])]
        await h.engine.tick()
        let starts = h.turnStarts()
        guard starts.count == before + 1 else { return }
        let id = try #require(starts.last.flatMap(h.clientId))
        h.clock.advance(by: 5)
        h.sessions.current.value = [waiting(at: h.clock.now - 5, turn: turn, durations: [duration], activity: true, seen: [id])]
        await h.engine.tick()
        #expect(try h.storedState().pendingDeliveries.isEmpty)
    }

    @Test func loopGuardStopsAfterThree() async throws {
        let h = try Harness(settings: acceptedSettings { $0.countdownSeconds = 0 })
        h.standardWaitingSetup()
        h.limits(limitsJSON(allowed: true, five: 0))
        for turn in 1...3 {
            try await continueAndConfirm(h, turn: "turn-\(turn)", duration: 300)
            #expect(h.turnStarts().count == turn)
        }
        #expect(try h.storedState().loop["th1"]?.consecutive == 3)
        try await continueAndConfirm(h, turn: "turn-4", duration: 300)
        await h.run(for: 600)
        #expect(h.turnStarts().count == 3)
        #expect(h.notes.filter { $0 == .loopStopped(threadId: "th1") }.count == 1)
    }

    @Test func ownerTypingResetsTheLoopCounter() async throws {
        let h = try Harness(settings: acceptedSettings { $0.countdownSeconds = 0 })
        h.standardWaitingSetup()
        h.limits(limitsJSON(allowed: true, five: 0))
        try await continueAndConfirm(h, turn: "turn-1", duration: 300)
        try await continueAndConfirm(h, turn: "turn-2", duration: 300)
        #expect(try h.storedState().loop["th1"]?.consecutive == 2)
        // A new stop inside the minimum gap (so nothing is sent yet), then the owner types.
        h.clock.advance(by: 10)
        let stopAt = h.clock.now
        h.sessions.current.value = [waiting(at: stopAt, turn: "turn-3", durations: [300])]
        await h.engine.tick()
        #expect(h.turnStarts().count == 2)
        #expect(try h.storedState().stops["th1"]?.turnId == "turn-3")
        h.clock.advance(by: 10)
        h.sessions.current.value = [waiting(at: stopAt, turn: "turn-3", durations: [300], activity: true)]
        await h.engine.tick()
        #expect(try h.storedState().loop["th1"]?.consecutive == 0)
        #expect(try h.storedState().stops["th1"] == nil)
    }

    @Test func runawayBrakeStops() async throws {
        let h = try Harness(settings: acceptedSettings { $0.countdownSeconds = 0; $0.maxContinues = 10 })
        h.standardWaitingSetup()
        h.limits(limitsJSON(allowed: true, five: 0))
        for turn in 1...3 {
            try await continueAndConfirm(h, turn: "turn-\(turn)", duration: 5)
        }
        try await continueAndConfirm(h, turn: "turn-4", duration: 5)
        await h.run(for: 600)
        #expect(h.turnStarts().count == 3)
        #expect(try h.storedState().loop["th1"]?.shortTurnsInARow == 3)
        #expect(h.notes.contains(.runawayStopped(threadId: "th1")))
    }

    @Test func unclassifiableStopKeepsTheCadence() async throws {
        let h = try Harness()
        h.standardWaitingSetup()
        // No `ordinaryUsageAllowed`: read-only, so the stop can never be classified.
        h.limits(limitsJSON(allowed: nil, five: 10, weekly: 10))
        await h.engine.tick()
        await h.run(for: 600)
        let reads = h.account.requests.filter { $0.method == limitsMethod }.count
        // Every 5 min plus the one extra read for the new stop; never one per 30 s tick.
        #expect(reads <= 4)
        #expect(h.turnStarts().isEmpty)
    }

    @Test func sendsAreSerialised() async throws {
        let delivery = SuspendingDelivery(cwds: ["th1": "/p"])
        let h = try Harness(settings: acceptedSettings { $0.countdownSeconds = 0 }, delivery: delivery)
        h.standardWaitingSetup()
        h.limits(limitsJSON(allowed: true, five: 0))
        let first = Task { await h.engine.tick() }
        try await waitUntil { delivery.requests.value.count == 1 }

        let secondDone = Box(false)
        let second = Task { await h.engine.tick(); secondDone.value = true }
        let third = Task { await h.engine.tick() }
        let manual = Task { await h.engine.continueNow(threadId: "th1") }
        try await Task.sleep(for: .milliseconds(50))
        // Nothing else runs while the first send is in flight.
        #expect(secondDone.value == false)
        delivery.release()
        _ = await (first.value, second.value, third.value, manual.value)
        #expect(secondDone.value)
        #expect(delivery.requests.value.count == 1)
    }

    @Test func cancelDuringSendIsTooLate() async throws {
        let delivery = SuspendingDelivery(cwds: ["th1": "/p"])
        let h = try Harness(delivery: delivery)
        h.standardWaitingSetup()
        h.limits(limitsJSON(allowed: true, five: 0))
        await h.engine.tick()
        #expect(h.engine.nextAction != nil)
        h.clock.advance(by: 10)
        let firing = Task { await h.engine.tick() }
        try await waitUntil { delivery.requests.value.count == 1 }
        #expect(h.engine.nextAction == nil)
        h.engine.cancelNextAction()
        delivery.release()
        await firing.value
        #expect(delivery.requests.value.count == 1)
        #expect(h.notes.contains(.continueSent(threadId: "th1")))
        let cancels = try h.activity().filter { $0.kind == .continueCancelled }
        #expect(cancels.count == 1)
        #expect(cancels.first?.detail == "Too late to cancel: the continue was already sent.")
    }

    @Test func cancelBetweenFireAndSendSendsNothing() async throws {
        let h = try Harness()
        h.standardWaitingSetup()
        h.limits(limitsJSON(allowed: true, five: 0))
        await h.engine.tick()
        // Cancel while the firing tick waits on the limits read.
        h.account.script(limitsMethod, result: limitsJSON(allowed: true, five: 0), delay: .milliseconds(100))
        h.clock.advance(by: 10)
        let firing = Task { await h.engine.tick() }
        try await Task.sleep(for: .milliseconds(30))
        h.engine.cancelNextAction()
        await firing.value
        await h.run(for: 300)
        #expect(h.turnStarts().isEmpty)
    }

    /// Each continue is followed by owner-looking activity without our client id, then a new stop.
    private func runUnconfirmedCycles(_ h: Harness, stops: Int, duration: TimeInterval) async {
        for turn in 1...stops {
            h.clock.advance(by: 130)
            let stopAt = h.clock.now
            h.sessions.current.value = [waiting(at: stopAt, turn: "turn-\(turn)", durations: [duration])]
            let before = h.turnStarts().count
            await h.engine.tick()
            // Only our own continue starts a turn; a stop we did not continue stays as it is.
            guard h.turnStarts().count > before else {
                await h.run(for: 150)
                continue
            }
            h.clock.advance(by: 5)
            h.sessions.current.value = [waiting(at: stopAt, turn: "turn-\(turn)", durations: [duration], activity: true)]
            await h.run(for: 150)
        }
    }

    @Test func loopGuardHoldsWithoutConfirmation() async throws {
        let h = try Harness(settings: acceptedSettings { $0.countdownSeconds = 0 })
        h.standardWaitingSetup()
        h.limits(limitsJSON(allowed: true, five: 0))
        await runUnconfirmedCycles(h, stops: 4, duration: 300)
        await h.run(for: 600)
        #expect(h.turnStarts().count == 3)
        #expect(h.notes.filter { $0 == .loopStopped(threadId: "th1") }.count == 1)
    }

    @Test func runawayBrakeHoldsWithoutConfirmation() async throws {
        let h = try Harness(settings: acceptedSettings { $0.countdownSeconds = 0; $0.maxContinues = 10 })
        h.standardWaitingSetup()
        h.limits(limitsJSON(allowed: true, five: 0))
        await runUnconfirmedCycles(h, stops: 4, duration: 5)
        #expect(h.turnStarts().count == 3)
        #expect(h.notes.filter { $0 == .runawayStopped(threadId: "th1") }.count == 1)
    }

    @Test func psFailureKeepsGuardedTabs() async throws {
        let h = try Harness()
        h.standardWaitingSetup()
        h.limits(limitsJSON(allowed: false))
        await h.engine.tick()
        h.env.tabs.value = nil
        await h.run(for: 120)
        #expect(try h.storedState().guardedTabs.map(\.ref) == [ref()])
        #expect(h.engine.tabs.map(\.tab.ref) == [ref()])
        h.env.tabs.value = [tab()]
        await h.run(for: 30)
        #expect(try h.storedState().guardedTabs.map(\.ref) == [ref()])
    }

    @Test func untickSticksWithAutoGuard() async throws {
        let h = try Harness(settings: acceptedSettings { $0.guardNewTabsAutomatically = true })
        h.standardWaitingSetup(guarded: false)
        h.limits(limitsJSON(allowed: false))
        await h.engine.tick()
        #expect(try h.storedState().guardedTabs.map(\.ref) == [ref()])
        h.engine.setGuarded(ref(), false)
        #expect(try h.storedState().untickedTabs == [ref()])
        h.env.tabs.value = nil
        await h.run(for: 60)
        h.env.tabs.value = [tab()]
        await h.run(for: 60)
        #expect(try h.storedState().guardedTabs.isEmpty)
        // Once the tab is gone the untick is forgotten; a new tab on that tty is guarded automatically.
        h.env.tabs.value = []
        await h.run(for: 30)
        #expect(try h.storedState().untickedTabs.isEmpty)
        h.env.tabs.value = [tab(pid: 300)]
        await h.run(for: 30)
        #expect(try h.storedState().guardedTabs.map(\.ref) == [ref(pid: 300)])
    }

    @Test func expiryReminderOncePerCredit() async throws {
        let h = try Harness()
        h.limits(limitsJSON(allowed: true, five: 0, credits: [("c-soon", t0.addingTimeInterval(10 * 3600)), ("c-later", t0.addingTimeInterval(5 * 86_400))]))
        await h.engine.tick()
        await h.run(for: 1800, step: 300)
        let reminders = h.notes.filter { if case .resetExpiring = $0 { return true } else { return false } }
        #expect(reminders == [.resetExpiring(creditId: "c-soon", at: t0.addingTimeInterval(10 * 3600))])
        #expect(try h.storedState().expiryNotified == ["c-soon"])
    }

    @Test func continueNowBypassesCountdownButNotGate() async throws {
        let h = try Harness()
        h.standardWaitingSetup(guarded: false)
        h.limits(limitsJSON(allowed: false))
        await h.engine.tick()
        await h.engine.continueNow(threadId: "th1")
        #expect(h.turnStarts().isEmpty)
        #expect(h.skips().count == 1)

        h.limits(limitsJSON(allowed: true, five: 0))
        h.clock.advance(by: 60)
        await h.engine.continueNow(threadId: "th1")
        #expect(h.turnStarts().count == 1)
        #expect(h.turnStarts().first.flatMap(h.sentText) == "devam et")
        #expect(!h.notes.contains { if case .continueCountdown = $0 { return true } else { return false } })
        // A second click while the first is being confirmed sends nothing.
        await h.engine.continueNow(threadId: "th1")
        #expect(h.turnStarts().count == 1)
    }

    @Test func manualResendReusesTheClientMessageId() async throws {
        let h = try Harness()
        h.standardWaitingSetup()
        h.limits(limitsJSON(allowed: true, five: 0))
        await h.engine.tick()
        h.clock.advance(by: 10)
        await h.engine.tick()
        await h.run(for: 150)
        #expect(h.notes.contains(.unconfirmed(threadId: "th1")))
        await h.engine.continueNow(threadId: "th1")
        let ids = h.turnStarts().compactMap(h.clientId)
        #expect(ids.count == 2)
        #expect(Set(ids).count == 1)
    }

    /// The tab row follows the continue: confirming, then unconfirmed ("Send again"), and "Send again" works.
    @Test func tabShowsUnconfirmedContinueAndSendAgainWorks() async throws {
        let h = try Harness()
        h.standardWaitingSetup()
        h.limits(limitsJSON(allowed: true, five: 0))
        await h.engine.tick()
        #expect(h.engine.tabs.map(\.continueStatus) == [nil])
        h.clock.advance(by: 10)
        await h.engine.tick()
        #expect(h.turnStarts().count == 1)
        #expect(h.engine.tabs.map(\.continueStatus) == [.confirming])
        await h.run(for: 150)
        #expect(h.engine.tabs.map(\.continueStatus) == [.unconfirmed])
        #expect(h.engine.canSendAgain(threadId: "th1"))
        #expect(h.engine.tabs.map(\.isGuarded) == [true])
        await h.engine.continueNow(threadId: "th1")
        #expect(h.turnStarts().count == 2)
        #expect(h.engine.tabs.map(\.continueStatus) == [.confirming])
    }

    @Test func cancelledStopShowsAsSettled() async throws {
        let h = try Harness()
        h.standardWaitingSetup()
        h.limits(limitsJSON(allowed: true, five: 0))
        await h.engine.tick()
        h.engine.cancelNextAction()
        #expect(h.engine.tabs.map(\.continueStatus) == [.settled])
        await h.run(for: 60)
        #expect(h.engine.tabs.map(\.continueStatus) == [.settled])
        #expect(h.turnStarts().isEmpty)
    }

    @Test func pauseBlocksContinues() async throws {
        let h = try Harness()
        h.standardWaitingSetup()
        h.limits(limitsJSON(allowed: true, five: 0))
        await h.engine.tick()
        h.engine.pause(true)
        #expect(h.engine.nextAction == nil)
        await h.run(for: 600)
        #expect(h.turnStarts().isEmpty)
        h.engine.pause(false)
        await h.run(for: 60, step: 10)
        #expect(h.turnStarts().count == 1)
    }

    // MARK: Manual spend through the Engine (spec §8.2)

    @Test func manualSpendConsumesOnceAndReadsAgain() async throws {
        let h = try Harness()
        h.account.scriptQueue(limitsMethod, [.result(limitsJSON(allowed: false, credits: [("c1", nil)]))])
        h.limits(limitsJSON(allowed: true, five: 0))
        h.account.script(consumeMethod, result: #"{"outcome":"reset"}"#)
        let result = await h.engine.useReset(creditId: "c1")
        #expect(result == .outcome(.reset))
        #expect(h.consumes().map { $0.params["creditId"] } == ["c1"])
        let methods = h.account.requests.map(\.method)
        let consumeIndex = try #require(methods.firstIndex(of: consumeMethod))
        #expect(methods[(consumeIndex + 1)...].contains(limitsMethod))
        #expect(h.notes.contains(.resetUsed(.reset)))
        #expect(try JSONStore<LedgerFile>(url: h.dir.url.appending(path: "reset-ledger.json"), schemaVersion: 1).load()?.entries.isEmpty == true)
    }

    @Test func manualSpendIsRefusedInReadOnlyMode() async throws {
        let h = try Harness()
        // An undecodable limits result puts the app in read-only mode.
        h.limits("[]")
        h.account.script(consumeMethod, result: #"{"outcome":"reset"}"#)
        await h.engine.tick()
        #expect(h.engine.health != .full)
        #expect(await h.engine.useReset(creditId: "c1") == .busy)
        #expect(h.consumes().isEmpty)
    }

    @Test func manualSpendIsRefusedWithAnUnusableStateFile() async throws {
        let h = try Harness { dir in
            try Data(#"{"schemaVersion":2}"#.utf8).write(to: dir.appending(path: "state.json"))
        }
        h.limits(limitsJSON(allowed: false, credits: [("c1", nil)]))
        h.account.script(consumeMethod, result: #"{"outcome":"reset"}"#)
        #expect(await h.engine.useReset(creditId: "c1") == .busy)
        #expect(h.consumes().isEmpty)
    }

    @Test func manualSpendWithAPendingLedgerEntryIsBusy() async throws {
        let h = try Harness()
        h.limits(limitsJSON(allowed: false, credits: [("c1", nil)]))
        h.account.script(consumeMethod, result: #"{"outcome":"reset"}"#)
        // After the launch resume, so the entry stays pending (another copy of the app, say).
        await h.engine.bootstrap()
        try JSONStore<LedgerFile>(url: h.dir.url.appending(path: "reset-ledger.json"), schemaVersion: 1).save(LedgerFile(entries: [
            LedgerEntry(idempotencyKey: UUID(), creditId: "c-other", reason: .manual, createdAt: t0, attempts: 1),
        ]))
        #expect(await h.engine.useReset(creditId: "c1") == .busy)
        #expect(h.consumes().isEmpty)
    }

    /// A manual spend that waited behind an automatic one for the same credit sends nothing: the credit
    /// is checked again against a fresh read once it is its turn.
    @Test func manualSpendQueuedBehindAnAutoSpendIsNotSentTwice() async throws {
        let h = try Harness(settings: acceptedSettings { $0.autoSpendEnabled = true })
        h.standardWaitingSetup()
        h.account.scriptQueue(limitsMethod, [.result(limitsJSON(allowed: false, five: 40, weekly: 98, reached: "weekly", credits: [("c1", nil)]))])
        h.limits(limitsJSON(allowed: true, five: 0, weekly: 0))
        h.account.script(consumeMethod, result: #"{"outcome":"reset"}"#, delay: .milliseconds(200))
        let tick = Task { await h.engine.tick() }
        try await waitUntil { h.consumes().count == 1 }
        let manual = await h.engine.useReset(creditId: "c1")
        await tick.value
        #expect(manual == .busy)
        #expect(h.consumes().count == 1)
    }

    @Test func pauseIsSavedAndRestoredAtLaunch() async throws {
        let h = try Harness()
        h.engine.pause(true)
        #expect(try h.storedState().paused)
        h.engine.pause(false)
        #expect(try h.storedState().paused == false)

        let relaunched = try Harness { dir in
            var state = AppState()
            state.paused = true
            try JSONStore<AppState>(url: dir.appending(path: "state.json"), schemaVersion: 1).save(state)
        }
        #expect(relaunched.engine.isPaused)
        relaunched.standardWaitingSetup()
        relaunched.limits(limitsJSON(allowed: true, five: 0))
        await relaunched.engine.tick()
        await relaunched.run(for: 600)
        #expect(relaunched.turnStarts().isEmpty)
        relaunched.engine.pause(false)
        await relaunched.run(for: 60, step: 10)
        #expect(relaunched.turnStarts().count == 1)
    }

    @Test func guardNewTabsAutomatically() async throws {
        let h = try Harness(settings: acceptedSettings { $0.guardNewTabsAutomatically = true })
        h.standardWaitingSetup(guarded: false)
        h.limits(limitsJSON(allowed: false))
        await h.engine.tick()
        #expect(try h.storedState().guardedTabs.map(\.ref) == [ref()])
        // Unticked by the owner: not added back while the tab lives.
        h.engine.setGuarded(ref(), false)
        await h.run(for: 120)
        #expect(try h.storedState().guardedTabs.isEmpty)
        // A closed guarded tab drops out.
        h.engine.setGuarded(ref(), true)
        h.env.tabs.value = []
        await h.run(for: 30)
        #expect(try h.storedState().guardedTabs.isEmpty)
    }

    // MARK: Guards across a relaunch (bound to the Codex process)

    /// A Harness whose `state.json` already holds a guard (and untick) from an earlier run.
    private func relaunched(guarded: [TabRef], unticked: [TabRef] = []) throws -> Harness {
        try Harness { dir in
            var state = AppState()
            state.guardedTabs = guarded.map { GuardedTab(ref: $0, addedAt: t0.addingTimeInterval(-86_400)) }
            state.untickedTabs = unticked
            try JSONStore<AppState>(url: dir.appending(path: "state.json"), schemaVersion: 1).save(state)
        }
    }

    private func waitAndAllow(_ h: Harness, tabs: [TerminalTab]) async {
        h.sessions.current.value = [waiting()]
        h.env.tabs.value = tabs
        h.loaded(["th1"])
        h.limits(limitsJSON(allowed: true, five: 0))
        await h.engine.tick()
        await h.run(for: 300, step: 10)
    }

    @Test func relaunchWithAnotherProcessOnTheSameTtyIsNotGuarded() async throws {
        let h = try relaunched(guarded: [ref(pid: 100)])
        await waitAndAllow(h, tabs: [tab(pid: 200)])
        #expect(h.turnStarts().isEmpty)
        #expect(h.engine.tabs.map(\.isGuarded) == [false])
        #expect(try h.storedState().guardedTabs.isEmpty)
    }

    @Test func reusedPidWithAnotherStartTimeIsNotGuarded() async throws {
        let h = try relaunched(guarded: [ref(pid: 100, started: "Mon Oct 27 09:00:00 2026")])
        await waitAndAllow(h, tabs: [tab(pid: 100, started: "Wed Oct 29 10:00:00 2026")])
        #expect(h.turnStarts().isEmpty)
        #expect(h.engine.tabs.map(\.isGuarded) == [false])
        #expect(try h.storedState().guardedTabs.isEmpty)
    }

    @Test func relaunchWithTheSameProcessKeepsTheGuard() async throws {
        let h = try relaunched(guarded: [ref()])
        await waitAndAllow(h, tabs: [tab()])
        #expect(h.turnStarts().count == 1)
        #expect(h.engine.tabs.map(\.isGuarded) == [true])
        #expect(try h.storedState().guardedTabs.map(\.ref) == [ref()])
    }

    @Test func untickDoesNotCarryOverToAnotherProcess() async throws {
        let h = try relaunched(guarded: [], unticked: [ref(pid: 100)])
        h.settings.value = acceptedSettings { $0.guardNewTabsAutomatically = true }
        await waitAndAllow(h, tabs: [tab(pid: 200)])
        #expect(try h.storedState().untickedTabs.isEmpty)
        #expect(try h.storedState().guardedTabs.map(\.ref) == [ref(pid: 200)])
    }

    @Test func legacyGuardWithoutPidIsDropped() async throws {
        let legacy = TabRef(windowId: 0, tabIndex: 0, tty: tty1)
        let h = try relaunched(guarded: [legacy], unticked: [legacy])
        h.env.tabs.value = []
        await h.engine.bootstrap()
        #expect(try h.storedState().guardedTabs.isEmpty)
        #expect(try h.storedState().untickedTabs.isEmpty)
        await waitAndAllow(h, tabs: [tab()])
        #expect(h.turnStarts().isEmpty)
        #expect(h.engine.tabs.map(\.isGuarded) == [false])
    }

    @Test func guardOfAProcessGoneAtLaunchIsDropped() async throws {
        let h = try relaunched(guarded: [ref()])
        h.env.tabs.value = []
        await h.engine.bootstrap()
        #expect(try h.storedState().guardedTabs.isEmpty)
    }

    @Test func failedListingAtLaunchKeepsTheGuard() async throws {
        let h = try relaunched(guarded: [ref()])
        h.env.tabs.value = nil
        await h.engine.bootstrap()
        #expect(try h.storedState().guardedTabs.map(\.ref) == [ref()])
    }
}

// MARK: - Polling cadence (spec §5)

@Suite("PollSchedule")
struct PollScheduleTests {
    private func snapshot(five: Double, weekly: Double) -> AccountSnapshot {
        AccountSnapshot(
            ordinaryUsageAllowed: true,
            fiveHour: RateLimitWindow(usedPercent: five, windowMinutes: 300, resetsAt: nil),
            weekly: RateLimitWindow(usedPercent: weekly, windowMinutes: 10_080, resetsAt: nil),
            planType: nil, reachedType: nil, accountId: nil, credits: [], availableCreditCount: 0, readAt: t0)
    }

    @Test func normalIsFiveMinutes() {
        #expect(PollSchedule.nextLimitsRead(after: t0, snapshot: snapshot(five: 10, weekly: 10), stopResets: [], continuePending: false)
            == t0.addingTimeInterval(300))
    }

    @Test func nearLimitOrPendingIsOneMinute() {
        #expect(PollSchedule.nextLimitsRead(after: t0, snapshot: snapshot(five: 90, weekly: 10), stopResets: [], continuePending: false)
            == t0.addingTimeInterval(60))
        #expect(PollSchedule.nextLimitsRead(after: t0, snapshot: snapshot(five: 10, weekly: 10), stopResets: [], continuePending: true)
            == t0.addingTimeInterval(60))
        #expect(PollSchedule.nextLimitsRead(after: t0, snapshot: nil, stopResets: [], continuePending: false)
            == t0.addingTimeInterval(300))
    }

    @Test func readsExactlyAtResetsAt() {
        let reset = t0.addingTimeInterval(20)
        #expect(PollSchedule.nextLimitsRead(after: t0, snapshot: snapshot(five: 100, weekly: 10), stopResets: [reset], continuePending: true)
            == reset)
    }

    @Test func afterResetThirtySecondsThenBackOff() {
        let reset = t0
        let s = snapshot(five: 100, weekly: 10)
        func next(_ elapsed: TimeInterval) -> TimeInterval {
            PollSchedule.nextLimitsRead(after: reset.addingTimeInterval(elapsed), snapshot: s, stopResets: [reset], continuePending: true)
                .timeIntervalSince(reset) - elapsed
        }
        #expect(next(0) == 30)
        #expect(next(290) == 30)
        #expect(next(300) == 60)
        #expect(next(400) == 120)
        #expect(next(600) == 300)
        #expect(next(3000) == 300)
        // An hour after the reset the normal cadence applies again.
        #expect(next(3600) == 60)
    }
}

// MARK: - ChatGPT desktop chats

private final class DesktopEnvironment: EngineEnvironment, @unchecked Sendable {
    let tabs = Box<[TerminalTab]?>([])
    let app = Box(DesktopAppStatus.running)
    let notes = Box<[EngineNote]>([])
    let keepAwake = Box<[Bool]>([])

    /// Runs while a notification is handed over.
    let duringNotify = Box<(@MainActor @Sendable () async -> Void)?>(nil)

    func terminalTabs() async -> [TerminalTab]? { tabs.value }
    func notify(_ note: EngineNote) async {
        notes.value.append(note)
        if let during = duringNotify.value { await during() }
    }
    func setKeepAwake(_ on: Bool) async { keepAwake.value.append(on) }
    func desktopApp() async -> DesktopAppStatus { app.value }

    let woken = Box<[String]>([])
    let missingFolders = Box<Set<String>>([])
    func wakeDesktopThread(_ threadId: String) async { woken.value.append(threadId) }
    /// Runs while the folder is looked at, the last thing before a send.
    let duringFolderCheck = Box<(@MainActor @Sendable () async -> Void)?>(nil)
    func projectFolderExists(_ path: String) async -> Bool {
        if let during = duringFolderCheck.value { await during() }
        return !missingFolders.value.contains(path)
    }
}

/// The chats' queues in memory, with the rules of `DesktopQueueDelivery`: an add needs an empty queue, and
/// the same message is never added twice while it waits.
private final class FakeDesktopDelivery: DesktopDelivery, @unchecked Sendable {
    struct Item: Equatable {
        var id: String
        /// Nil for a message of the owner's.
        var clientId: UUID?
    }

    /// What becomes of an add whose answer never arrives.
    enum LostAdd { case added, notAdded }

    let queues = Box<[String: [Item]]>([:])
    /// Every message that was really added, in order.
    let added = Box<[ContinueRequest]>([])
    let enqueueCalls = Box(0)
    let looks = Box(0)
    let withdrawals = Box<[String]>([])
    let lostAdd = Box<LostAdd?>(nil)
    /// Thrown by an add before it changes anything.
    let enqueueError = Box<Error?>(nil)
    let queueError = Box<Error?>(nil)
    let withdrawError = Box<Error?>(nil)
    /// Runs while the add is in flight.
    let duringEnqueue = Box<(@MainActor @Sendable () async -> Void)?>(nil)
    let duringWithdraw = Box<(@Sendable () async -> Void)?>(nil)

    func enqueue(_ request: ContinueRequest) async throws -> String {
        enqueueCalls.value += 1
        if let during = duringEnqueue.value { await during() }
        if let error = enqueueError.value { throw error }
        switch state(request.threadId, request.clientMessageId) {
        case let .queued(id): return id
        case let .busy(ownId): throw DesktopQueueError.busy(ownId: ownId)
        case .notQueued: break
        }
        if lostAdd.value == .notAdded { throw DesktopQueueError.outcomeUnknown("lost") }
        let id = "item-\(added.value.count + 1)"
        added.value.append(request)
        queues.value[request.threadId, default: []].append(Item(id: id, clientId: request.clientMessageId))
        if lostAdd.value == .added { throw DesktopQueueError.outcomeUnknown("lost") }
        return id
    }

    func queueState(threadId: String, clientMessageId: UUID) async throws -> DesktopQueueState {
        looks.value += 1
        if let error = queueError.value { throw error }
        return state(threadId, clientMessageId)
    }

    func withdraw(threadId: String, queuedSubmissionId: String) async throws -> Bool {
        withdrawals.value.append(queuedSubmissionId)
        if let during = duringWithdraw.value {
            await during()
            try Task.checkCancellation()
        }
        if let error = withdrawError.value { throw error }
        let before = queues.value[threadId]?.count ?? 0
        queues.value[threadId]?.removeAll { $0.id == queuedSubmissionId }
        return before != queues.value[threadId]?.count ?? 0
    }

    private func state(_ threadId: String, _ clientId: UUID) -> DesktopQueueState {
        let items = queues.value[threadId] ?? []
        let own = items.first { $0.clientId == clientId }?.id
        if items.contains(where: { $0.clientId != clientId }) { return .busy(ownId: own) }
        return own.map { .queued(id: $0) } ?? .notQueued
    }
}

/// An Engine over the real scanner, a made-up thread index and made-up rollouts. The shared daemon would
/// accept a message for every thread in `/p`, so a test that expects no delivery would see one.
@MainActor
private final class DesktopHarness {
    struct Thread {
        var id: String
        /// When the last turn hit the usage limit; nil: it finished.
        var stoppedAt: Date? = t0
        var turn = "turn-1"
        var name: String? = "Payment page"
        var cwd = "/p"
        var originator: String? = "codex_work_desktop"
        var source: String? = "user"
        var createdAt = t0.addingTimeInterval(-3600)
        var updatedAt = t0
        var archived = false
        /// Only the `.zst` is left.
        var compressed = false
    }

    let dir: TemporaryDirectory
    let index: URL
    let clock = TestClock(t0)
    let account = FakeAppServer()
    let daemon = FakeAppServer()
    let env = DesktopEnvironment()
    /// Nil: the Engine has no way to reach the chats, so they only notify.
    let desktop: FakeDesktopDelivery?
    let settings: Box<Settings>
    private(set) var engine: Engine!

    init(settings: Settings = acceptedSettings(), desktop: FakeDesktopDelivery? = nil) throws {
        self.desktop = desktop
        dir = try TemporaryDirectory()
        index = dir.url.appending(path: "state_5.sqlite")
        self.settings = Box(settings)
        try sql("""
            CREATE TABLE threads (id TEXT PRIMARY KEY, rollout_path TEXT, cwd TEXT, originator TEXT, updated_at INTEGER,
                updated_at_ms INTEGER, archived INTEGER, title TEXT, source TEXT, name TEXT, thread_source TEXT, created_at INTEGER);
            """)
        relaunch()
    }

    deinit { dir.remove() }

    /// A new Engine over the same data directory, as after a relaunch of the app.
    func relaunch() {
        let clock = clock, account = account, daemon = daemon, settings = settings
        engine = Engine(Engine.Dependencies(
            clock: clock, environment: env,
            account: CodexAccountService(
                client: AppServerClient(transportFactory: { account }, clientName: "test", clientVersion: "0", backoff: [.zero]),
                now: { clock.now }),
            sessions: SessionScanner(index: ThreadIndex(databaseURL: index), reader: RolloutReader()),
            delivery: AppServerDelivery(
                client: AppServerClient(transportFactory: { daemon }, clientName: "test", clientVersion: "0", backoff: [.zero])),
            desktopDelivery: desktop,
            dataDirectory: dir.url.appending(path: "data"), settings: { settings.value }, resetSleeper: { _ in }))
    }

    func sql(_ text: String) throws {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        try #require(sqlite3_open_v2(index.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK)
        try #require(sqlite3_exec(db, text, nil, nil, nil) == SQLITE_OK, "\(String(cString: sqlite3_errmsg(db)))")
    }

    /// Adds or replaces the thread and its rollout.
    func put(_ thread: Thread) throws {
        let end = thread.stoppedAt ?? thread.updatedAt
        func stamp(_ offset: TimeInterval) -> String {
            end.addingTimeInterval(offset).ISO8601Format(.iso8601.year().month().day().time(includingFractionalSeconds: true))
                + "Z"
        }
        let error = thread.stoppedAt == nil ? "" : #","error":{"codex_error_info":"usage_limit_exceeded"}"#
        let lines = [
            #"{"timestamp":"\#(stamp(-310))","type":"session_meta","payload":{"id":"\#(thread.id)","cwd":"\#(thread.cwd)","originator":"\#(thread.originator ?? "codex_work_desktop")"}}"#,
            #"{"timestamp":"\#(stamp(-300))","type":"event_msg","payload":{"type":"task_started","turn_id":"\#(thread.turn)"}}"#,
            #"{"timestamp":"\#(stamp(-299))","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"\#(turkishSample)"}]}}"#,
            #"{"timestamp":"\#(stamp(0))","type":"event_msg","payload":{"type":"task_complete","turn_id":"\#(thread.turn)"\#(error)}}"#,
        ]
        let rollout = dir.url.appending(path: "\(thread.id).jsonl")
        try? FileManager.default.removeItem(at: rollout)
        try Data((lines.joined(separator: "\n") + "\n").utf8)
            .write(to: thread.compressed ? URL(fileURLWithPath: rollout.path + ".zst") : rollout)
        func quoted(_ value: String?) -> String { value.map { "'\($0)'" } ?? "NULL" }
        let updated = Int(max(thread.updatedAt, end).timeIntervalSince1970)
        try sql("""
            INSERT OR REPLACE INTO threads VALUES (\(quoted(thread.id)), \(quoted(rollout.path)), \(quoted(thread.cwd)),
                \(quoted(thread.originator)), \(updated), \(updated * 1000), \(thread.archived ? 1 : 0), 'first message', 'vscode',
                \(quoted(thread.name)), \(quoted(thread.source)), \(Int(thread.createdAt.timeIntervalSince1970)));
            """)
    }

    /// Writes what Codex writes when a turn starts in `id`: our message with its client id, or the owner's.
    func startTurn(_ id: String, turn: String = "turn-new", clientId: UUID? = nil) throws {
        let stamp = clock.now.ISO8601Format()
        var lines = [
            #"{"timestamp":"\#(stamp)","type":"event_msg","payload":{"type":"task_started","turn_id":"\#(turn)"}}"#,
            #"{"timestamp":"\#(stamp)","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"go"}]}}"#,
        ]
        if let clientId {
            lines.append(#"{"timestamp":"\#(stamp)","type":"event_msg","payload":{"type":"item_completed","item":{"type":"UserMessage","client_id":"\#(clientId.uuidString.lowercased())","content":[{"type":"text","text":"go"}]}}}"#)
        }
        try write(lines, to: id)
    }

    /// Ends the running turn, on the usage limit or normally.
    func endTurn(_ id: String, turn: String = "turn-new", limit: Bool) throws {
        let error = limit ? #","error":{"codex_error_info":"usage_limit_exceeded"}"# : ""
        try write([
            #"{"timestamp":"\#(clock.now.ISO8601Format())","type":"event_msg","payload":{"type":"task_complete","turn_id":"\#(turn)"\#(error)}}"#,
        ], to: id)
    }

    /// Output of the running turn, by default more than the part of a rollout that is read.
    func writeOutput(_ id: String, bytes: Int = 700_000) throws {
        let line = #"{"timestamp":"\#(clock.now.ISO8601Format())","type":"response_item","payload":{"type":"function_call_output","output":"\#(String(repeating: "x", count: 2_000))"}}"#
        try write(Array(repeating: line, count: bytes / line.utf8.count + 1), to: id)
    }

    private func write(_ lines: [String], to id: String) throws {
        let handle = try FileHandle(forWritingTo: dir.url.appending(path: "\(id).jsonl"))
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((lines.joined(separator: "\n") + "\n").utf8))
    }

    /// ChatGPT takes the first message out of the chat's queue and starts its turn.
    func pickUp(_ id: String, turn: String = "turn-new") throws {
        let queue = try #require(desktop).queues
        let item = try #require(queue.value[id]?.first)
        queue.value[id]?.removeFirst()
        try startTurn(id, turn: turn, clientId: item.clientId)
    }

    func limits(_ json: String) { account.script(limitsMethod, result: json) }

    /// The daemon has `threads` loaded in `/p` and would start their turns.
    func loaded(_ threads: [String]) {
        let ids = threads.map { "\"\($0)\"" }.joined(separator: ",")
        daemon.script("thread/loaded/list", result: #"{"data":[\#(ids)],"nextCursor":null}"#)
        daemon.script("thread/read", result: #"{"thread":{"cwd":"/p","status":{"type":"idle"},"ephemeral":false}}"#)
        daemon.script("turn/start", result: #"{"turn":{"id":"t-new","status":"inProgress"}}"#)
    }

    func run(for total: TimeInterval, step: TimeInterval = 30) async {
        var elapsed: TimeInterval = 0
        while elapsed < total {
            clock.advance(by: step)
            elapsed += step
            await engine.tick()
        }
    }

    /// Every request, to either server, that is not one of the plain reads.
    var writes: [String] {
        let reads: Set = ["initialize", limitsMethod, "account/usage/read", "thread/loaded/list", "thread/read"]
        return (account.requests + daemon.requests).map(\.method).filter { !reads.contains($0) }
    }

    var limitReads: Int { account.requests.filter { $0.method == limitsMethod }.count }
    var notes: [EngineNote] { env.notes.value }
    var sent: [String] { desktop?.added.value.map(\.threadId) ?? [] }
    var countdowns: Int { notes.filter { if case .continueCountdown = $0 { return true } else { return false } }.count }
    func skips(_ id: String = "chat") -> [String] {
        notes.compactMap { if case let .continueSkipped(thread, reason) = $0, thread == id { return reason } else { return nil } }
    }

    func desktop(_ id: String) -> EngineDesktopThread? { engine.desktopThreads.first { $0.threadId == id } }

    func state() throws -> AppState {
        try #require(try JSONStore<AppState>(url: dir.url.appending(path: "data/state.json"), schemaVersion: 1).load())
    }

    func guards() throws -> [String] { try state().guardedDesktopThreads.map(\.threadId) }

    func activity() throws -> [ActivityEntry] {
        try ActivityLog(url: dir.url.appending(path: "data/activity.json")).entries()
    }
}

@Suite("Engine desktop chats")
@MainActor
struct EngineDesktopTests {
    private let closed = limitsJSON(allowed: false, five: 100, fiveResets: t0.addingTimeInterval(3600))
    private let open = limitsJSON(allowed: true, five: 0, fiveResets: t0.addingTimeInterval(6 * 3600))

    // MARK: Selection

    @Test func desktopThreadIsNotGuardedByDefault() async throws {
        let h = try DesktopHarness()
        try h.put(.init(id: "chat"))
        try h.put(.init(id: "done", stoppedAt: nil, name: nil, cwd: "", updatedAt: t0.addingTimeInterval(-60)))
        h.limits(closed)
        await h.engine.tick()
        #expect(h.engine.desktopThreads == [
            EngineDesktopThread(
                threadId: "chat", name: "Payment page", cwd: "/p", lastActivityAt: t0, isGuarded: false, status: .waiting),
            EngineDesktopThread(
                threadId: "done", name: "Codex", cwd: nil, lastActivityAt: t0.addingTimeInterval(-60), isGuarded: false, status: .idle),
        ])
        #expect(h.engine.tabs.isEmpty)

        h.engine.setDesktopGuarded("chat", true)
        #expect(h.engine.desktopThreads.map(\.isGuarded) == [true, false])
        #expect(try h.guards() == ["chat"])
        h.engine.setDesktopGuarded("chat", false)
        #expect(h.engine.desktopThreads.map(\.isGuarded) == [false, false])
        #expect(try h.guards().isEmpty)
        #expect(try h.state().untickedDesktopThreads == ["chat"])
        h.engine.setDesktopGuarded("chat", true)
        #expect(try h.state().untickedDesktopThreads.isEmpty)
    }

    @Test func desktopGuardSurvivesRelaunch() async throws {
        let h = try DesktopHarness()
        try h.put(.init(id: "chat"))
        h.limits(closed)
        await h.engine.tick()
        h.engine.setDesktopGuarded("chat", true)
        h.relaunch()
        await h.engine.tick()
        #expect(h.desktop("chat")?.isGuarded == true)
        #expect(try h.guards() == ["chat"])
    }

    @Test func failedIndexReadPrunesNoGuards() async throws {
        let h = try DesktopHarness()
        try h.put(.init(id: "chat"))
        h.limits(closed)
        await h.engine.tick()
        h.engine.setDesktopGuarded("chat", true)
        let good = try Data(contentsOf: h.index)

        try Data(String(repeating: "not a database ", count: 100).utf8).write(to: h.index)
        await h.run(for: 120)
        #expect(try h.guards() == ["chat"])
        #expect(h.desktop("chat")?.isGuarded == true)
        h.relaunch()
        await h.engine.tick()
        #expect(try h.guards() == ["chat"])

        // The same Engine drops it as soon as a read succeeds without the chat.
        try good.write(to: h.index)
        await h.run(for: 30)
        #expect(try h.guards() == ["chat"])
        try h.sql("DELETE FROM threads")
        await h.run(for: 30)
        #expect(try h.guards().isEmpty)
    }

    @Test(arguments: ["UPDATE threads SET archived = 1 WHERE id = 'gone'", "DELETE FROM threads WHERE id = 'gone'"])
    func archivedThreadDropsGuard(change: String) async throws {
        let h = try DesktopHarness()
        try h.put(.init(id: "gone"))
        try h.put(.init(id: "kept"))
        h.limits(closed)
        await h.engine.tick()
        h.engine.setDesktopGuarded("gone", true)
        h.engine.setDesktopGuarded("kept", true)
        try h.sql(change)
        await h.run(for: 30)
        #expect(try h.guards() == ["kept"])
        #expect(h.engine.desktopThreads.map(\.threadId) == ["kept"])
    }

    /// A guarded chat leaves the 8-day scan window long before its guard ends, and is still listed.
    @Test func guardEndsAfterThirtyIdleDays() async throws {
        let h = try DesktopHarness()
        try h.put(.init(id: "guarded", stoppedAt: nil))
        try h.put(.init(id: "other", stoppedAt: nil))
        h.limits(open)
        await h.engine.tick()
        h.engine.setDesktopGuarded("guarded", true)
        await h.run(for: 29 * 86_400, step: 86_400)
        #expect(try h.guards() == ["guarded"])
        #expect(h.engine.desktopThreads.map(\.threadId) == ["guarded"])
        await h.run(for: 2 * 86_400, step: 86_400)
        #expect(try h.guards().isEmpty)
        #expect(h.engine.desktopThreads.isEmpty)
    }

    /// Codex compresses old rollouts: the chat stays guarded and says that its state isn't known.
    @Test(arguments: ["codex_work_desktop", nil])
    func compressedGuardedChatIsUnknownNotDropped(originator: String?) async throws {
        let h = try DesktopHarness()
        try h.put(.init(id: "chat", originator: originator))
        h.limits(closed)
        await h.engine.tick()
        h.engine.setDesktopGuarded("chat", true)
        await h.run(for: 30)
        #expect(h.desktop("chat")?.status == .waiting)
        let recorded = try h.state().stops["chat"]
        #expect(recorded?.turnId == "turn-1")

        try h.put(.init(id: "chat", originator: originator, compressed: true))
        h.limits(open)
        await h.run(for: 600)
        #expect(h.desktop("chat")?.status == .unknown)
        #expect(h.desktop("chat")?.isGuarded == true)
        #expect(try h.guards() == ["chat"])
        // Unknown is not "finished": nothing learned about the stop is forgotten, and nobody is called.
        #expect(try h.state().stops["chat"] == recorded)
        #expect(!h.notes.contains(.desktopReady(threadId: "chat")))
    }

    // MARK: Guarding new chats

    @Test func autoGuardOnlyCoversThreadsCreatedAfterEnabling() async throws {
        let h = try DesktopHarness(settings: acceptedSettings { $0.guardNewDesktopThreadsAutomatically = true })
        try h.put(.init(id: "before", createdAt: t0.addingTimeInterval(-1)))
        try h.put(.init(id: "after", createdAt: t0.addingTimeInterval(1)))
        try h.put(.init(id: "automation", source: "automation", createdAt: t0.addingTimeInterval(1)))
        try h.put(.init(id: "unknown-source", source: nil, createdAt: t0.addingTimeInterval(1)))
        try h.put(.init(id: "tui", originator: "codex-tui", createdAt: t0.addingTimeInterval(1)))
        h.limits(closed)
        // On without a start date: nothing qualifies.
        await h.engine.tick()
        #expect(h.engine.desktopThreads.allSatisfy { !$0.isGuarded })

        h.settings.value.guardNewDesktopThreadsSince = t0
        await h.run(for: 30)
        #expect(try h.guards() == ["after"])

        h.settings.value.guardNewDesktopThreadsAutomatically = false
        try h.put(.init(id: "later", createdAt: t0.addingTimeInterval(20)))
        await h.run(for: 30)
        #expect(try h.guards() == ["after"])
    }

    @Test func untickBeatsAutoGuard() async throws {
        let h = try DesktopHarness(settings: acceptedSettings {
            $0.guardNewDesktopThreadsAutomatically = true
            $0.guardNewDesktopThreadsSince = t0
        })
        try h.put(.init(id: "chat", createdAt: t0.addingTimeInterval(1)))
        h.limits(closed)
        await h.engine.tick()
        #expect(try h.guards() == ["chat"])

        h.engine.setDesktopGuarded("chat", false)
        await h.run(for: 60)
        h.relaunch()
        await h.engine.tick()
        #expect(try h.guards().isEmpty)
        // The untick outlives the chat's time in the archive.
        try h.sql("UPDATE threads SET archived = 1")
        await h.run(for: 30)
        try h.sql("UPDATE threads SET archived = 0")
        await h.run(for: 30)
        #expect(try h.guards().isEmpty)
        #expect(h.desktop("chat")?.isGuarded == false)
    }

    // MARK: Consumers of `Engine.sessions`

    @Test func desktopActivityNeverTriggersAutoSpend() async throws {
        let h = try DesktopHarness(settings: acceptedSettings { $0.autoSpendEnabled = true })
        try h.put(.init(id: "chat"))
        h.limits(limitsJSON(allowed: false, five: 40, weekly: 98, reached: "weekly", credits: [("c1", nil)]))
        h.account.script(consumeMethod, result: #"{"outcome":"reset"}"#)
        await h.engine.tick()
        h.engine.setDesktopGuarded("chat", true)
        await h.run(for: 600)
        #expect(h.desktop("chat")?.status == .waiting)
        #expect(h.writes.isEmpty)

        // The same stop in a Terminal session does spend.
        try h.put(.init(id: "tui", stoppedAt: h.clock.now, originator: "codex-tui"))
        await h.run(for: 60)
        #expect(h.writes == [consumeMethod])
    }

    @Test func unguardedDesktopStopSendsNoNotification() async throws {
        let h = try DesktopHarness()
        try h.put(.init(id: "chat", stoppedAt: nil))
        h.limits(closed)
        await h.engine.tick()
        let reads = h.limitReads

        // The stop is listed but costs no extra read, no notification and no keep-awake.
        h.clock.advance(by: 30)
        try h.put(.init(id: "chat", stoppedAt: h.clock.now))
        await h.engine.tick()
        #expect(h.desktop("chat")?.status == .waiting)
        #expect(h.limitReads == reads)
        await h.run(for: 600)
        h.limits(open)
        await h.run(for: 600)
        #expect(h.notes == [.limitIsBack])
        #expect(h.env.keepAwake.value.isEmpty)
    }

    @Test func guardedDesktopStopNotifiesAndKeepsAwakeUntilTheLimitIsBack() async throws {
        let h = try DesktopHarness()
        try h.put(.init(id: "chat", stoppedAt: nil))
        h.limits(closed)
        await h.engine.tick()
        h.engine.setDesktopGuarded("chat", true)
        let reads = h.limitReads

        h.clock.advance(by: 30)
        try h.put(.init(id: "chat", stoppedAt: h.clock.now))
        await h.engine.tick()
        #expect(h.limitReads == reads + 1)
        await h.run(for: 300)
        #expect(h.notes == [.limitReached])
        #expect(try h.activity().filter { $0.kind == .limitReached }.map(\.tab) == ["ChatGPT"])
        #expect(h.env.keepAwake.value == [true])
        // Nothing is going to be sent, so no next action is announced.
        #expect(h.engine.nextAction == nil)

        h.limits(open)
        await h.run(for: 300)
        #expect(h.env.keepAwake.value == [true, false])
    }

    /// Desktop chats never take part in the tab matching, also when the daemon has one loaded in the
    /// tab's folder, and never explain a tab.
    @Test func desktopChatsStayOutOfTheTabs() async throws {
        let h = try DesktopHarness(settings: acceptedSettings { $0.countdownSeconds = 0 })
        try h.put(.init(id: "chat"))
        h.env.tabs.value = [tab()]
        h.loaded(["tui", "chat"])
        h.engine.setGuarded(ref(), true)
        h.engine.setDesktopGuarded("chat", true)
        h.limits(open)
        await h.engine.tick()
        func rows() -> [SessionRow.State] {
            SessionsPresentation.rows(
                tabs: h.engine.tabs, sessions: h.engine.sessions, snapshot: h.engine.snapshot, now: h.clock.now).map(\.state)
        }
        #expect(h.engine.sessions.map(\.threadId) == ["chat"])
        #expect(h.engine.tabs.map(\.threadId) == [nil])
        #expect(rows() == [.idle])
        #expect(!h.notes.contains { if case .continueSkipped = $0 { return true } else { return false } })
        #expect(h.writes.isEmpty)

        // The Terminal session in the same folder is still matched and continued, alone.
        try h.put(.init(id: "tui", stoppedAt: h.clock.now, originator: "codex-tui"))
        await h.run(for: 30)
        #expect(h.engine.tabs.map(\.threadId) == ["tui"])
        #expect(h.writes == ["turn/start"])
        #expect(h.daemon.requests.first { $0.method == "turn/start" }?.params["threadId"] == "tui")
    }

    // MARK: Modes

    /// Without a delivery for the chats `.automatic` only notifies too.
    @Test(arguments: [DesktopContinueMode.notifyOnly, .automatic, .off])
    func notifyOnlyModeNeverDelivers(mode: DesktopContinueMode) async throws {
        let h = try DesktopHarness(settings: acceptedSettings { $0.desktopMode = mode; $0.countdownSeconds = 0 })
        try h.put(.init(id: "chat"))
        h.env.tabs.value = [tab()]
        h.loaded(["chat"])
        h.engine.setGuarded(ref(), true)
        h.engine.setDesktopGuarded("chat", true)
        h.limits(closed)
        await h.engine.tick()
        h.limits(open)
        await h.run(for: 900)
        await h.engine.continueNow(threadId: "chat")
        await h.run(for: 300)
        #expect(h.writes.isEmpty)
        #expect(try h.state().pendingDeliveries.isEmpty)
        #expect(!h.notes.contains { if case .continueCountdown = $0 { return true } else { return false } })
        #expect(h.notes.contains(.desktopReady(threadId: "chat")) == (mode != .off))
    }

    @Test func limitBackNotifiesGuardedDesktopOnce() async throws {
        let h = try DesktopHarness()
        try h.put(.init(id: "chat"))
        try h.put(.init(id: "unguarded"))
        h.limits(closed)
        await h.engine.tick()
        h.engine.setDesktopGuarded("chat", true)
        func ready() -> [EngineNote] {
            h.notes.filter { if case .desktopReady = $0 { return true } else { return false } }
        }
        await h.run(for: 600)
        #expect(ready().isEmpty)

        h.limits(open)
        await h.run(for: 900)
        #expect(ready() == [.desktopReady(threadId: "chat")])
        #expect(try h.activity().contains { $0.kind == .limitIsBack && $0.threadId == "chat" && $0.tab == "ChatGPT" })
        // Neither a relaunch nor the limit closing and opening again repeats it for the same stop.
        h.relaunch()
        await h.run(for: 300)
        h.limits(closed)
        await h.run(for: 600)
        h.limits(open)
        await h.run(for: 600)
        #expect(ready().count == 1)

        // The owner went on, and the chat hit the limit again.
        h.limits(closed)
        try h.put(.init(id: "chat", stoppedAt: h.clock.now, turn: "turn-2"))
        await h.run(for: 600)
        #expect(ready().count == 1)
        h.limits(open)
        await h.run(for: 600)
        #expect(ready().count == 2)
        #expect(try h.state().desktopReadyNotified == ["chat": "turn-2"])
        try h.put(.init(id: "chat", stoppedAt: nil, turn: "turn-3", updatedAt: h.clock.now))
        await h.run(for: 30)
        #expect(try h.state().desktopReadyNotified.isEmpty)
    }

    /// "Send again" applies to an unconfirmed continue of a desktop chat as to one in a tab. It keeps the
    /// message id, so the first one can still confirm it.
    @Test func sendAgainCoversDesktopChats() async throws {
        let delivery = FakeDesktopDelivery()
        let h = try DesktopHarness(desktop: delivery)
        try h.put(.init(id: "chat"))
        try h.put(.init(id: "other"))
        h.limits(closed)
        h.clock.advance(by: 10)
        var state = AppState()
        var first = PendingDelivery(threadId: "chat", clientMessageId: UUID(), text: "go on", sentAt: h.clock.now, host: .desktop)
        first.queuedSubmissionId = "item-0"
        first.leftQueueAt = h.clock.now
        state.pendingDeliveries = [first]
        try JSONStore<AppState>(url: h.dir.url.appending(path: "data/state.json"), schemaVersion: 1).save(state)
        h.relaunch()

        await h.engine.tick()
        #expect(h.desktop("chat")?.continueStatus == .confirming)
        #expect(!h.engine.canSendAgain(threadId: "chat"))
        await h.run(for: 150)
        #expect(h.desktop("chat")?.continueStatus == .unconfirmed)
        #expect(h.engine.canSendAgain(threadId: "chat"))
        #expect(!h.engine.canSendAgain(threadId: "other"))
        #expect(!h.engine.canSendAgain(threadId: "missing"))
        h.settings.value.desktopMode = .notifyOnly
        await h.run(for: 30)
        #expect(!h.engine.canSendAgain(threadId: "chat"))
        h.settings.value.desktopMode = .automatic

        // An add that is refused leaves the first message as it was.
        h.limits(open)
        delivery.queues.value["chat"] = [.init(id: "owner", clientId: nil)]
        await h.engine.continueNow(threadId: "chat")
        #expect(delivery.added.value.isEmpty)
        #expect(try h.state().pendingDeliveries == [first])

        delivery.queues.value = [:]
        await h.engine.continueNow(threadId: "chat")
        #expect(delivery.added.value.map(\.clientMessageId) == [first.clientMessageId])
        #expect(delivery.added.value.map(\.text) == ["go on"])
        #expect(h.desktop("chat")?.continueStatus == .queued)
        #expect(h.writes.isEmpty)
    }

    /// One notification when the limit is back: the chat's own, or the general one when no chat gives one.
    @Test func limitBackIsToldOnceWithAWaitingDesktopChat() async throws {
        let h = try DesktopHarness()
        try h.put(.init(id: "chat"))
        try h.put(.init(id: "tui", originator: "codex-tui"))
        h.limits(closed)
        await h.engine.tick()
        h.engine.setDesktopGuarded("chat", true)
        let before = h.notes.count
        h.limits(open)
        await h.run(for: 600)
        #expect(Array(h.notes.dropFirst(before)) == [.desktopReady(threadId: "chat")])

        // The chat was told about this stop already, so the next time the general one is back.
        h.limits(closed)
        await h.run(for: 600)
        h.limits(open)
        await h.run(for: 600)
        #expect(Array(h.notes.dropFirst(before)) == [.desktopReady(threadId: "chat"), .limitIsBack])
    }

    @Test func limitBackIsGeneralWithoutAGuardedDesktopChat() async throws {
        let h = try DesktopHarness()
        try h.put(.init(id: "unguarded"))
        try h.put(.init(id: "tui", originator: "codex-tui"))
        try h.put(.init(id: "finished", stoppedAt: nil))
        h.limits(closed)
        await h.engine.tick()
        h.engine.setDesktopGuarded("finished", true)
        let before = h.notes.count
        h.limits(open)
        await h.run(for: 600)
        #expect(Array(h.notes.dropFirst(before)) == [.limitIsBack])
    }

    /// The read that sees the limit back can come before the tick that tells the chat. If the chat is
    /// unticked in between, the general notification is given after all.
    @Test(arguments: [true, false])
    func heldLimitBackIsNeverLost(unticked: Bool) async throws {
        let h = try DesktopHarness()
        try h.put(.init(id: "chat"))
        h.limits(closed)
        await h.engine.tick()
        h.engine.setDesktopGuarded("chat", true)
        let before = h.notes.count
        h.limits(open)
        _ = await h.engine.useReset(creditId: "none") // only reads: there is no such credit
        #expect(h.engine.snapshot?.ordinaryUsageAllowed == true)
        #expect(h.notes.count == before)

        if unticked { h.engine.setDesktopGuarded("chat", false) }
        await h.run(for: 600)
        #expect(Array(h.notes.dropFirst(before)) == [unticked ? .limitIsBack : .desktopReady(threadId: "chat")])
        #expect(h.writes.isEmpty)
    }

    /// The gate must be a fresh answer: a failing read after an open one tells nothing.
    @Test func staleOpenGateDoesNotNotify() async throws {
        let h = try DesktopHarness()
        try h.put(.init(id: "chat", stoppedAt: nil))
        h.limits(open)
        await h.engine.tick()
        h.engine.setDesktopGuarded("chat", true)
        h.account.scriptError(limitsMethod, code: -32000, message: "boom")
        h.clock.advance(by: 60)
        try h.put(.init(id: "chat", stoppedAt: h.clock.now))
        await h.run(for: 600)
        #expect(h.engine.snapshot?.ordinaryUsageAllowed == true)
        #expect(h.desktop("chat")?.status == .waiting)
        #expect(!h.notes.contains(.desktopReady(threadId: "chat")))
    }

    /// Off (or no ChatGPT): no list and no effect, but the guards wait for the day it is on again.
    @Test(arguments: [true, false])
    func offModeOrMissingAppIgnoresDesktopButKeepsGuards(byMode: Bool) async throws {
        let h = try DesktopHarness()
        try h.put(.init(id: "chat"))
        try h.put(.init(id: "tui", stoppedAt: nil, originator: "codex-tui"))
        h.limits(closed)
        await h.engine.tick()
        #expect(h.engine.watchesDesktop)
        h.engine.setDesktopGuarded("chat", true)
        await h.run(for: 30)
        #expect(h.env.keepAwake.value == [true])

        #expect(h.engine.desktopAppIsRunning)

        if byMode { h.settings.value.desktopMode = .off } else { h.env.app.value = .notInstalled }
        await h.run(for: 60)
        #expect(!h.engine.watchesDesktop)
        #expect(!h.engine.desktopAppIsRunning)
        #expect(h.engine.desktopThreads.isEmpty)
        #expect(h.engine.sessions.map(\.threadId) == ["tui"])
        #expect(h.env.keepAwake.value == [true, false])
        #expect(try h.guards() == ["chat"])

        if byMode { h.settings.value.desktopMode = .notifyOnly } else { h.env.app.value = .notRunning }
        await h.run(for: 30)
        #expect(h.desktop("chat")?.isGuarded == true)
        #expect(h.engine.watchesDesktop)
        #expect(h.engine.desktopAppIsRunning == byMode)
    }
}

// MARK: - Continuing ChatGPT desktop chats

@Suite("Engine desktop delivery")
@MainActor
struct EngineDesktopDeliveryTests {
    private let closed = limitsJSON(allowed: false, five: 100, fiveResets: t0.addingTimeInterval(3600))
    private let open = limitsJSON(allowed: true, five: 0, fiveResets: t0.addingTimeInterval(6 * 3600))
    private static let notPickedUp = "ChatGPT didn't pick up the message, so it was withdrawn."
    private static let queueBusy = "This chat already has queued messages, so nothing was sent."
    private static let unsupported = "This ChatGPT version can't be continued automatically."
    private static let expired = "This chat waited too long to continue automatically."

    /// The chats, all waiting on the limit and guarded, with the limit back and the first tick done.
    private func harness(
        _ threads: [DesktopHarness.Thread] = [.init(id: "chat")], countdown: Int = 0, limits: String? = nil,
        change: (inout Settings) -> Void = { _ in }
    ) async throws -> (DesktopHarness, FakeDesktopDelivery) {
        let delivery = FakeDesktopDelivery()
        let h = try DesktopHarness(settings: acceptedSettings { $0.countdownSeconds = countdown; change(&$0) }, desktop: delivery)
        for thread in threads {
            try h.put(thread)
            h.engine.setDesktopGuarded(thread.id, true)
        }
        h.limits(limits ?? open)
        await h.engine.tick()
        return (h, delivery)
    }

    private func pending(_ h: DesktopHarness) throws -> PendingDelivery { try #require(try h.state().pendingDeliveries.first) }

    /// One tick `seconds` later.
    private func step(_ h: DesktopHarness, _ seconds: TimeInterval) async {
        h.clock.advance(by: seconds)
        await h.engine.tick()
    }

    // MARK: The gate

    @Test func closedGateNeverEnqueues() async throws {
        let (h, delivery) = try await harness(limits: closed)
        #expect(h.engine.nextAction == NextAction(kind: .continueAt(t0.addingTimeInterval(3600), threadId: "chat", text: "devam et")))
        // Well past the announced reset, too: only the server's word opens the gate.
        await h.run(for: 7200)
        #expect(delivery.enqueueCalls.value == 0)
        #expect(h.countdowns == 0)

        h.limits(open)
        await h.run(for: 600)
        #expect(h.sent == ["chat"])
    }

    /// The gate counts only as answered right before the send, also when the last open answer is seconds old.
    @Test(arguments: ["fails", "closes"])
    func staleGateReadNeverEnqueues(read: String) async throws {
        let (h, delivery) = try await harness(countdown: 10)
        #expect(h.countdowns == 1)
        if read == "fails" { h.account.scriptError(limitsMethod, code: -32000, message: "boom") } else { h.limits(closed) }
        await step(h, 10)
        await h.run(for: 600)
        #expect(delivery.enqueueCalls.value == 0)
        // The stop is not given up: it continues once the gate is open again.
        h.limits(open)
        await h.run(for: 600)
        #expect(h.sent == ["chat"])
    }

    /// The limit is reached again before ChatGPT takes the message: it would only fail. It is sent again
    /// when the limit is back.
    @Test func gateClosingWhileQueuedWithdraws() async throws {
        let (h, delivery) = try await harness()
        h.limits(closed)
        await h.run(for: 90, step: 10)
        #expect(delivery.queues.value["chat"]?.isEmpty == true)
        #expect(h.skips().isEmpty)
        await h.run(for: 900)
        #expect(h.sent == ["chat"])
        h.limits(open)
        await h.run(for: 600)
        #expect(h.sent.count == 2)
    }

    /// The Terminal continue of the same tick used up what was left.
    @Test func gateIsReadAgainAfterATerminalContinue() async throws {
        let delivery = FakeDesktopDelivery()
        let h = try DesktopHarness(settings: acceptedSettings { $0.countdownSeconds = 0 }, desktop: delivery)
        try h.put(.init(id: "tui", originator: "codex-tui"))
        try h.put(.init(id: "chat", stoppedAt: t0.addingTimeInterval(-60), cwd: "/q", updatedAt: t0.addingTimeInterval(-60)))
        h.env.tabs.value = [tab()]
        h.loaded(["tui"])
        h.engine.setGuarded(ref(), true)
        h.engine.setDesktopGuarded("chat", true)
        h.limits(open)
        let account = h.account, closed = closed
        h.daemon.onRequest = { if $0.method == "turn/start" { account.script(limitsMethod, result: closed) } }
        await h.engine.tick()
        #expect(h.writes == ["turn/start"])
        #expect(delivery.enqueueCalls.value == 0)
    }

    /// Only the Codex queue is used, never the Terminal daemon, and it doesn't matter that it is down.
    @Test func desktopWorksWithDaemonDown() async throws {
        let delivery = FakeDesktopDelivery()
        let h = try DesktopHarness(desktop: delivery)
        try h.put(.init(id: "chat"))
        h.daemon.scriptError("thread/loaded/list", code: -32000, message: "no daemon")
        h.engine.setDesktopGuarded("chat", true)
        h.limits(open)
        await h.engine.tick()
        await step(h, 10)
        #expect(h.sent == ["chat"])
        #expect(h.skips().isEmpty)
        #expect(h.writes.isEmpty)
    }

    // MARK: Following the message

    @Test func confirmedByClientId() async throws {
        let (h, delivery) = try await harness(countdown: 10)
        #expect(h.engine.nextAction == NextAction(kind: .countdown(until: t0.addingTimeInterval(10), threadId: "chat", text: "devam et")))
        #expect(h.sent.isEmpty)
        // The state is on disk before the message leaves (D24).
        let stored = Box<AppState?>(nil)
        delivery.duringEnqueue.value = { stored.value = try? h.state() }
        await step(h, 10)
        #expect(delivery.added.value.map(\.text) == ["devam et"])
        let written = try #require(stored.value?.pendingDeliveries.first)
        #expect(written.host == .desktop && written.queuedSubmissionId == nil)
        #expect(written.clientMessageId == delivery.added.value.first?.clientMessageId)
        #expect(try pending(h).queuedSubmissionId == "item-1")
        #expect(h.desktop("chat")?.continueStatus == .queued)
        // Queued is not sent.
        #expect(!h.notes.contains(.continueSent(threadId: "chat")))

        try h.pickUp("chat")
        await step(h, 10)
        #expect(h.notes.filter { $0 == .continueSent(threadId: "chat") }.count == 1)
        #expect(try h.state().pendingDeliveries.isEmpty)
        #expect(try h.activity().contains { $0.kind == .continueSent && $0.tab == "ChatGPT" && $0.text == "devam et" })
        await h.run(for: 900)
        #expect(h.sent == ["chat"])
        #expect(h.env.woken.value.isEmpty && delivery.withdrawals.value.isEmpty)
        #expect(!h.notes.contains(.unconfirmed(threadId: "chat")))
        #expect(h.skips().isEmpty)
    }

    @Test func wakesOnceAfterTwentySeconds() async throws {
        let (h, _) = try await harness()
        #expect(h.sent == ["chat"])
        #expect(h.engine.nextWake() == t0.addingTimeInterval(10))
        await step(h, 10)
        #expect(h.env.woken.value.isEmpty)
        #expect(h.engine.nextWake() == t0.addingTimeInterval(20))
        await step(h, 10)
        #expect(h.env.woken.value == ["chat"])
        #expect(try pending(h).wokenAt == t0.addingTimeInterval(20))
        // Neither later looks nor a relaunch open the link again.
        await step(h, 10)
        h.relaunch()
        await h.run(for: 60, step: 10)
        #expect(h.env.woken.value == ["chat"])
        #expect(h.sent == ["chat"])
    }

    @Test func pickedUpMessageIsNotWoken() async throws {
        let (h, delivery) = try await harness()
        // Taken from the queue; the rollout doesn't show it yet.
        delivery.queues.value = [:]
        await step(h, 20)
        await h.run(for: 90)
        #expect(h.env.woken.value.isEmpty)
        #expect(delivery.withdrawals.value.isEmpty)
        // Never confirmed: reported once, not sent again.
        await h.run(for: 900)
        #expect(h.notes.filter { $0 == .unconfirmed(threadId: "chat") }.count == 1)
        #expect(h.sent == ["chat"])
        #expect(h.engine.canSendAgain(threadId: "chat"))
    }

    @Test func withdrawsAfterTwoMinutes() async throws {
        let (h, delivery) = try await harness()
        await h.run(for: 110, step: 10)
        #expect(delivery.withdrawals.value.isEmpty)
        await step(h, 10)
        #expect(delivery.withdrawals.value == ["item-1"])
        // Not final before a later scan.
        #expect(h.skips().isEmpty)
        #expect(try pending(h).withdrawnAt == h.clock.now)
        #expect(h.engine.nextWake() == h.clock.now.addingTimeInterval(10))
        await step(h, 10)
        #expect(h.skips() == [Self.notPickedUp])
        #expect(try h.state().pendingDeliveries.isEmpty)
        #expect(try h.state().loop["chat"]?.consecutive == 1)
        #expect(h.desktop("chat")?.continueStatus == .settled)

        await h.run(for: 1800)
        #expect(h.sent == ["chat"])
        #expect(h.skips().count == 1)
        #expect(!h.notes.contains(.continueSent(threadId: "chat")))
    }

    /// ChatGPT may start the turn while the item is being removed, whatever the removal answers.
    @Test(arguments: [true, false])
    func withdrawRaceCountsAsSentWhenClientIdAppears(deleted: Bool) async throws {
        let (h, delivery) = try await harness()
        await h.run(for: 110, step: 10)
        if !deleted { delivery.queues.value = [:] }
        await step(h, 10)
        #expect(delivery.withdrawals.value == ["item-1"])
        // A scan too soon after the removal decides nothing.
        await step(h, 5)
        #expect(try h.state().pendingDeliveries.count == 1)
        #expect(h.skips().isEmpty)
        try h.startTurn("chat", clientId: delivery.added.value[0].clientMessageId)
        await step(h, 5)
        #expect(h.notes.contains(.continueSent(threadId: "chat")))
        await h.run(for: 600)
        #expect(h.skips().isEmpty)
        #expect(!h.notes.contains(.unconfirmed(threadId: "chat")))
        #expect(h.sent == ["chat"])
    }

    /// A removal without an answer is asked for again, and its later "not there" doesn't mean "sent".
    @Test func withdrawalWithoutAnAnswerIsRepeated() async throws {
        let (h, delivery) = try await harness()
        await h.run(for: 110, step: 10)
        delivery.withdrawError.value = DesktopQueueError.outcomeUnknown("lost")
        await step(h, 10)
        await step(h, 30)
        #expect(delivery.withdrawals.value.count == 2)
        #expect(delivery.queues.value["chat"]?.count == 1)
        delivery.withdrawError.value = nil
        await step(h, 30)
        await step(h, 10)
        #expect(delivery.queues.value["chat"]?.isEmpty == true)
        #expect(h.skips() == [Self.notPickedUp])
        #expect(!h.notes.contains(.continueSent(threadId: "chat")))
    }

    @Test func ownerActivityWithdrawsQueuedItem() async throws {
        let (h, delivery) = try await harness()
        try h.startTurn("chat")
        await step(h, 10)
        #expect(delivery.withdrawals.value == ["item-1"])
        #expect(h.env.woken.value.isEmpty)
        // The turn could still turn out to be ours.
        await h.run(for: 110, step: 10)
        #expect(h.skips().isEmpty)
        await step(h, 10)
        #expect(h.skips() == ["You typed in the session after the stop."])
        await step(h, 10)
        // The owner is back, so the loop guard starts over.
        #expect(try h.state().loop["chat"]?.consecutive == 0)
        #expect(try h.state().settledStops.isEmpty)
        await h.run(for: 600)
        #expect(h.sent == ["chat"])
    }

    /// The owner queued a message of their own between our look and our add (D38).
    @Test func ownersQueuedMessageWithdrawsOurs() async throws {
        let (h, delivery) = try await harness()
        delivery.queues.value["chat"]?.append(.init(id: "owner", clientId: nil))
        await step(h, 20)
        #expect(delivery.queues.value["chat"] == [.init(id: "owner", clientId: nil)])
        #expect(h.env.woken.value.isEmpty)
        await step(h, 10)
        #expect(h.skips() == [Self.queueBusy])
    }

    // MARK: Nothing is ever added twice

    /// The answer to the add was lost. The message may be in the queue, or taken already, or never have
    /// arrived; none of them makes the Engine add it again.
    @Test(arguments: ["waiting", "taken", "never arrived"])
    func outcomeUnknownNeverEnqueuesTwice(case outcome: String) async throws {
        let delivery = FakeDesktopDelivery()
        delivery.lostAdd.value = outcome == "never arrived" ? .notAdded : .added
        let h = try DesktopHarness(settings: acceptedSettings { $0.countdownSeconds = 0 }, desktop: delivery)
        try h.put(.init(id: "chat"))
        h.engine.setDesktopGuarded("chat", true)
        h.limits(open)
        await h.engine.tick()
        #expect(delivery.enqueueCalls.value == 1)
        let first = try pending(h)
        #expect(first.queuedSubmissionId == nil)
        #expect(try h.activity().contains { $0.kind == .error && $0.detail?.hasPrefix("delivery outcome unknown") == true })
        #expect(try h.state().loop["chat"]?.consecutive == 1)

        if outcome == "taken" { delivery.queues.value = [:] }
        await step(h, 10)
        // One empty queue proves nothing.
        #expect(try pending(h).leftQueueAt == nil)
        #expect(try pending(h).queuedSubmissionId == (outcome == "waiting" ? "item-1" : nil))
        if outcome == "taken" { try h.startTurn("chat", clientId: first.clientMessageId) }
        await h.run(for: 1800)
        #expect(delivery.enqueueCalls.value == 1)
        switch outcome {
        case "waiting": #expect(h.skips() == [Self.notPickedUp])
        case "taken": #expect(h.notes.contains(.continueSent(threadId: "chat")))
        default: #expect(h.notes.filter { $0 == .unconfirmed(threadId: "chat") }.count == 1)
        }
        // Once it is clear that it doesn't wait there, the queue is left alone.
        let looks = delivery.looks.value
        await h.run(for: 600)
        #expect(delivery.looks.value == looks)
    }

    @Test func busyQueueSendsNothing() async throws {
        let delivery = FakeDesktopDelivery()
        delivery.queues.value["chat"] = [.init(id: "owner", clientId: nil)]
        let h = try DesktopHarness(settings: acceptedSettings { $0.countdownSeconds = 0 }, desktop: delivery)
        try h.put(.init(id: "chat"))
        h.engine.setDesktopGuarded("chat", true)
        h.limits(open)
        await h.engine.tick()
        await h.run(for: 900)
        #expect(h.sent.isEmpty)
        #expect(delivery.enqueueCalls.value == 1)
        #expect(h.skips() == [Self.queueBusy])
        #expect(try h.state().pendingDeliveries.isEmpty)
        #expect(try h.state().loop["chat"] == nil)
        #expect(delivery.queues.value["chat"] == [.init(id: "owner", clientId: nil)])
    }

    /// Without a saved state nothing is sent (D24).
    @Test func unsavedStateSendsNothing() async throws {
        let (h, delivery) = try await harness(countdown: 10)
        let data = h.dir.url.appending(path: "data").path
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: data)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: data) }
        await step(h, 10)
        #expect(delivery.enqueueCalls.value == 0)
        #expect(h.skips().contains("The app's state couldn't be saved, so nothing was sent."))
    }

    // MARK: Relaunch

    /// The app was away for days. The launch takes the message back before anything else, also when its id
    /// was never learned.
    @Test(arguments: [true, false])
    func relaunchWithdrawsLeftoverItem(idKnown: Bool) async throws {
        let (h, delivery) = try await harness()
        if !idKnown {
            var state = try h.state()
            state.pendingDeliveries[0].queuedSubmissionId = nil
            try JSONStore<AppState>(url: h.dir.url.appending(path: "data/state.json"), schemaVersion: 1).save(state)
        }
        h.clock.advance(by: 3 * 86_400)
        h.relaunch()
        await h.engine.bootstrap()
        #expect(delivery.withdrawals.value == ["item-1"])
        #expect(delivery.queues.value["chat"]?.isEmpty == true)
        await h.engine.tick()
        await h.run(for: 600)
        #expect(h.sent == ["chat"])
        #expect(h.skips() == [Self.notPickedUp])
        #expect(try h.state().pendingDeliveries.isEmpty)
    }

    /// Too old to be confirmed, but still in the queue: it is never forgotten.
    @Test func leftoverThatCannotBeWithdrawnIsKept() async throws {
        let (h, delivery) = try await harness()
        delivery.withdrawError.value = DesktopQueueError.failed("no")
        await h.run(for: 2 * 86_400, step: 1800)
        #expect(try h.state().pendingDeliveries.count == 1)
        // Asked ever less often: at most every half hour on the first day, hourly after it.
        #expect(delivery.withdrawals.value.count < 80)
        delivery.withdrawError.value = nil
        await h.run(for: 7200, step: 1800)
        #expect(delivery.queues.value["chat"]?.isEmpty == true)
        #expect(try h.state().pendingDeliveries.isEmpty)
    }

    /// Nor when the owner goes on in the chat, which settles everything else about the stop.
    @Test func leftoverIsKeptWhenTheOwnerGoesOn() async throws {
        let (h, delivery) = try await harness()
        delivery.withdrawError.value = DesktopQueueError.failed("no")
        try h.startTurn("chat")
        await h.run(for: 600)
        #expect(try h.state().pendingDeliveries.count == 1)
        delivery.withdrawError.value = nil
        await h.run(for: 600)
        #expect(delivery.queues.value["chat"]?.isEmpty == true)
        #expect(try h.state().pendingDeliveries.isEmpty)
        #expect(h.sent == ["chat"])
    }

    // MARK: Cancel, pause, untick, mode

    @Test func cancelDuringDesktopCountdown() async throws {
        let (h, delivery) = try await harness(countdown: 10)
        h.engine.cancelNextAction()
        #expect(h.engine.nextAction == nil)
        await h.run(for: 900)
        #expect(delivery.enqueueCalls.value == 0)
        #expect(h.desktop("chat")?.continueStatus == .settled)
    }

    /// Whether it waits in the queue already or is just being added.
    @Test(arguments: [true, false])
    func cancelWhileQueuedWithdraws(inFlight: Bool) async throws {
        let (h, delivery) = try await harness(countdown: 10)
        // Twice in flight: the second one isn't "too late" either.
        if inFlight { delivery.duringEnqueue.value = { h.engine.cancelNextAction(); h.engine.cancelNextAction() } }
        await step(h, 10)
        if !inFlight {
            h.engine.cancelNextAction()
            #expect(h.desktop("chat")?.continueStatus == .confirming)
            await h.engine.tick()
        }
        #expect(h.sent == ["chat"])
        #expect(delivery.withdrawals.value == ["item-1"])
        await step(h, 10)
        let cancels = try h.activity().filter { $0.kind == .continueCancelled }
        #expect(cancels.map(\.detail) == [nil] && cancels.map(\.text) == ["devam et"])
        await h.run(for: 900)
        #expect(h.sent == ["chat"])
        #expect(h.skips().isEmpty)
        #expect(!h.notes.contains(.continueSent(threadId: "chat")))
    }

    @Test func cancelAfterPickUpIsTooLate() async throws {
        let (h, delivery) = try await harness()
        try h.pickUp("chat")
        h.engine.cancelContinue(threadId: "chat")
        await step(h, 10)
        #expect(delivery.withdrawals.value.isEmpty)
        #expect(h.notes.contains(.continueSent(threadId: "chat")))
        #expect(try h.activity().filter { $0.kind == .continueCancelled }.map(\.detail)
            == ["Too late to cancel: the continue was already sent."])
    }

    /// The Cancel of one chat's countdown never touches what another session waits for.
    @Test func cancelOfAnotherChatChangesNothing() async throws {
        let (h, _) = try await harness(countdown: 10)
        h.engine.cancelContinue(threadId: "other")
        #expect(h.engine.nextAction != nil)
        await step(h, 10)
        #expect(h.sent == ["chat"])
    }

    @Test func pauseStopsDesktopContinue() async throws {
        let (h, delivery) = try await harness(countdown: 10)
        h.engine.pause(true)
        #expect(h.engine.nextAction == nil)
        await h.run(for: 600)
        #expect(delivery.enqueueCalls.value == 0)

        h.engine.pause(false)
        h.settings.value.countdownSeconds = 0
        await h.run(for: 60)
        #expect(h.sent == ["chat"])
        // A pause also takes back what is still in the queue; the stop then waits for Resume.
        h.engine.pause(true)
        await h.engine.tick()
        #expect(delivery.queues.value["chat"]?.isEmpty == true)
        await h.run(for: 600)
        #expect(h.sent == ["chat"])
        #expect(h.desktop("chat")?.continueStatus == nil)
        h.engine.pause(false)
        await h.run(for: 60)
        #expect(h.sent == ["chat", "chat"])
        #expect(Set(delivery.added.value.map(\.clientMessageId)).count == 2)
        #expect(try h.state().loop["chat"]?.consecutive == 2)
    }

    /// The last look before the send is not too late for the owner either.
    @Test(arguments: ["cancel", "pause", "untick"])
    func ownerStopsTheSendAtTheLastMoment(how: String) async throws {
        let (h, delivery) = try await harness(countdown: 10)
        h.env.duringFolderCheck.value = {
            switch how {
            case "cancel": h.engine.cancelNextAction()
            case "pause": h.engine.pause(true)
            default: h.engine.setDesktopGuarded("chat", false)
            }
        }
        await step(h, 10)
        await h.run(for: 60)
        #expect(delivery.enqueueCalls.value == 0)
        #expect(h.engine.nextAction == nil)
        #expect(h.skips().isEmpty)
    }

    /// Paused while the limits are read right before the send.
    @Test func pauseBetweenCountdownAndSendSendsNothing() async throws {
        let (h, delivery) = try await harness(countdown: 10)
        h.account.script(limitsMethod, result: open, delay: .milliseconds(100))
        h.clock.advance(by: 10)
        let firing = Task { await h.engine.tick() }
        try await Task.sleep(for: .milliseconds(30))
        h.engine.pause(true)
        await firing.value
        await h.run(for: 60)
        #expect(delivery.enqueueCalls.value == 0)
    }

    @Test func untickStopsTheContinue() async throws {
        let (h, delivery) = try await harness(countdown: 10)
        h.engine.setDesktopGuarded("chat", false)
        #expect(h.engine.nextAction == nil)
        await h.run(for: 60)
        #expect(delivery.enqueueCalls.value == 0)

        h.settings.value.countdownSeconds = 0
        h.engine.setDesktopGuarded("chat", true)
        await h.run(for: 90)
        #expect(h.sent == ["chat"])
        h.engine.setDesktopGuarded("chat", false)
        await h.engine.tick()
        #expect(delivery.queues.value["chat"]?.isEmpty == true)
    }

    @Test(arguments: [DesktopContinueMode.notifyOnly, .off])
    func notifyOnlySendsNothingDesktop(mode: DesktopContinueMode) async throws {
        let (h, delivery) = try await harness { $0.desktopMode = mode }
        await h.run(for: 900)
        await h.engine.continueNow(threadId: "chat")
        await h.run(for: 300)
        #expect(delivery.enqueueCalls.value == 0 && delivery.looks.value == 0)
        #expect(h.countdowns == 0)
        #expect(h.notes.contains(.desktopReady(threadId: "chat")) == (mode == .notifyOnly))
    }

    /// Turned off while the message waits: it is still taken back, although the chats are no longer read.
    @Test(arguments: [DesktopContinueMode.notifyOnly, .off])
    func modeChangeWithdrawsQueuedItem(mode: DesktopContinueMode) async throws {
        let (h, delivery) = try await harness()
        h.settings.value.desktopMode = mode
        await step(h, 10)
        #expect(delivery.queues.value["chat"]?.isEmpty == true)
        await step(h, 10)
        #expect(try h.state().pendingDeliveries.isEmpty)
        #expect(h.engine.watchesDesktop == (mode == .notifyOnly))
        #expect(h.engine.sessions.isEmpty == (mode == .off))
    }

    /// ChatGPT took it just before the chats were turned off: that is still found out.
    @Test func messageTakenBeforeTurningOffIsConfirmed() async throws {
        let (h, delivery) = try await harness()
        let item = try #require(delivery.queues.value["chat"]?.first)
        delivery.queues.value = [:]
        h.settings.value.desktopMode = .off
        await step(h, 10)
        #expect(try pending(h).leftQueueAt != nil)
        try h.startTurn("chat", clientId: item.clientId)
        await step(h, 30)
        #expect(h.notes.contains(.continueSent(threadId: "chat")))
        #expect(try h.state().pendingDeliveries.isEmpty)
        #expect(h.engine.desktopThreads.isEmpty)
    }

    // MARK: ChatGPT closed, unsupported, folder gone

    @Test func chatGPTClosedWaitsWithoutCountdown() async throws {
        let delivery = FakeDesktopDelivery()
        let h = try DesktopHarness(desktop: delivery)
        try h.put(.init(id: "chat"))
        h.env.app.value = .notRunning
        h.engine.setDesktopGuarded("chat", true)
        h.limits(closed)
        await h.engine.tick()
        #expect(h.engine.nextAction == nil)
        #expect(!h.notes.contains(.desktopClosed(threadId: "chat")))
        h.limits(open)
        await h.run(for: 900)
        #expect(h.countdowns == 0 && delivery.enqueueCalls.value == 0)
        #expect(h.env.woken.value.isEmpty)
        #expect(h.desktop("chat")?.continueStatus == nil)
        // Nothing is going to happen by itself, so the Mac may sleep.
        #expect(h.env.keepAwake.value.last != true)

        h.env.app.value = .running
        await h.run(for: 90)
        #expect(h.countdowns == 1)
        #expect(h.sent == ["chat"])
    }

    /// Once per stop, instead of the general "limit is back", also over a relaunch.
    @Test func desktopClosedNotifiesOnce() async throws {
        let (h, _) = try await harness(limits: closed)
        h.env.app.value = .notRunning
        let before = h.notes.count
        h.limits(open)
        await h.run(for: 900)
        h.relaunch()
        await h.run(for: 900)
        #expect(Array(h.notes.dropFirst(before)) == [.desktopClosed(threadId: "chat")])
        #expect(try h.activity().contains { $0.threadId == "chat" && $0.detail == "ChatGPT is closed" && $0.tab == "ChatGPT" })

        // A new stop is told again.
        try h.put(.init(id: "chat", stoppedAt: h.clock.now, turn: "turn-2"))
        await h.run(for: 300)
        #expect(h.notes.filter { $0 == .desktopClosed(threadId: "chat") }.count == 2)
    }

    /// A chat that says nothing itself doesn't swallow the general notification: paused, it tells neither
    /// "ready" nor "closed".
    @Test func limitBackIsStillToldWhilePausedAndClosed() async throws {
        let (h, _) = try await harness(limits: closed)
        h.env.app.value = .notRunning
        h.engine.pause(true)
        let before = h.notes.count
        h.limits(open)
        await h.run(for: 900)
        #expect(Array(h.notes.dropFirst(before)) == [.limitIsBack])
    }

    /// ChatGPT quits during the countdown, or while the message waits in its queue.
    @Test(arguments: [true, false])
    func closingChatGPTTakesTheContinueBack(queued: Bool) async throws {
        let (h, delivery) = try await harness(countdown: 10)
        if queued { await step(h, 10) }
        h.env.app.value = .notRunning
        await h.run(for: 300, step: 10)
        #expect(delivery.queues.value["chat"]?.isEmpty ?? true)
        #expect(h.sent.count == (queued ? 1 : 0))
        #expect(h.notes.filter { $0 == .desktopClosed(threadId: "chat") }.count == 1)
        #expect(h.env.woken.value.isEmpty)
        // It goes on once ChatGPT is open again.
        h.env.app.value = .running
        await h.run(for: 200, step: 10)
        #expect(h.sent.count == (queued ? 2 : 1))
    }

    @Test func missingFolderSendsNothing() async throws {
        let (h, delivery) = try await harness(countdown: 10)
        h.env.missingFolders.value = ["/p"]
        await step(h, 10)
        await h.run(for: 600)
        #expect(delivery.enqueueCalls.value == 0)
        #expect(h.skips() == ["The chat's project folder no longer exists."])
        // By hand neither.
        await h.engine.continueNow(threadId: "chat")
        #expect(delivery.enqueueCalls.value == 0)
        // A chat without a project has no folder to miss.
        try h.put(.init(id: "plain", stoppedAt: h.clock.now, cwd: ""))
        h.engine.setDesktopGuarded("plain", true)
        await h.run(for: 60)
        #expect(h.sent == ["plain"])
    }

    /// Found out by looking at the queue before anything is promised, or by the add itself.
    @Test(arguments: [true, false])
    func unsupportedFallsBackToNotifyOnly(onAdd: Bool) async throws {
        let delivery = FakeDesktopDelivery()
        if onAdd { delivery.enqueueError.value = DesktopQueueError.unsupported } else { delivery.queueError.value = DesktopQueueError.unsupported }
        let h = try DesktopHarness(settings: acceptedSettings { $0.countdownSeconds = 0 }, desktop: delivery)
        try h.put(.init(id: "chat"))
        h.engine.setDesktopGuarded("chat", true)
        h.limits(closed)
        await h.engine.tick()
        #expect(h.engine.desktopQueueSupport == (onAdd ? true : false))
        let before = h.notes.count
        h.limits(open)
        await h.run(for: 1800)
        #expect(h.sent.isEmpty && delivery.enqueueCalls.value == (onAdd ? 1 : 0))
        #expect(h.engine.desktopQueueSupport == false)
        // One notification, with the button that opens the chat; the reason is in Activity.
        #expect(h.notes.dropFirst(before).filter { $0 != .limitIsBack } == [.desktopReady(threadId: "chat")])
        #expect(try h.activity().filter { $0.detail == Self.unsupported }.count == 1)
        #expect(try h.state().pendingDeliveries.isEmpty)
        #expect(delivery.looks.value <= 2)
        #expect(h.engine.nextAction == nil)

        // ChatGPT was updated and opened again.
        delivery.queueError.value = nil
        delivery.enqueueError.value = nil
        h.env.app.value = .notRunning
        await h.run(for: 30)
        h.env.app.value = .running
        await h.run(for: 90)
        #expect(h.engine.desktopQueueSupport == true)
        #expect(h.sent == ["chat"])
    }

    // MARK: Quitting

    /// Nobody would take the message back once the app is gone. It isn't sent again either, now or after a
    /// relaunch.
    @Test(arguments: [true, false])
    func quitWithdrawsQueuedItem(idKnown: Bool) async throws {
        let delivery = FakeDesktopDelivery()
        if !idKnown { delivery.lostAdd.value = .added }
        let h = try DesktopHarness(settings: acceptedSettings { $0.countdownSeconds = 0 }, desktop: delivery)
        try h.put(.init(id: "chat"))
        h.engine.setDesktopGuarded("chat", true)
        h.limits(open)
        await h.engine.tick()
        #expect(h.engine.hasQueuedMessages)
        h.clock.advance(by: 1)
        #expect(await h.engine.prepareForTermination(timeout: .seconds(10)))
        #expect(delivery.queues.value["chat"]?.isEmpty == true)
        #expect(delivery.withdrawals.value == ["item-1"])
        #expect(try pending(h).withdrawnAt != nil && pending(h).withdrawal == .quit)
        #expect(!h.engine.hasQueuedMessages)
        // A tick or a click that comes late sends nothing.
        await h.run(for: 300)
        await h.engine.continueNow(threadId: "chat")
        #expect(delivery.enqueueCalls.value == 1)

        h.relaunch()
        await h.run(for: 1800)
        #expect(delivery.enqueueCalls.value == 1)
        #expect(try h.state().pendingDeliveries.isEmpty)
        #expect(try h.activity().contains { $0.kind == .continueCancelled && $0.detail == "Limit Guard was quit" })
        #expect(h.desktop("chat")?.continueStatus == .settled)
    }

    /// Quitting never waits for longer than it says, and the next launch finishes the job.
    @Test(arguments: ["fails", "hangs"])
    func quitDoesNotHangOnTheQueue(how: String) async throws {
        let (h, delivery) = try await harness()
        // Doesn't even listen to being cancelled.
        let release = Box(false)
        defer { release.value = true }
        if how == "fails" {
            delivery.withdrawError.value = DesktopQueueError.outcomeUnknown("lost")
        } else {
            delivery.duringWithdraw.value = { while !release.value { await Task.detached { try? await Task.sleep(for: .milliseconds(10)) }.value } }
        }
        let start = ContinuousClock.now
        #expect(await !h.engine.prepareForTermination(timeout: .milliseconds(300)))
        #expect(ContinuousClock.now - start < .seconds(5))
        #expect(try pending(h).withdrawal == .quit)

        delivery.withdrawError.value = nil
        delivery.duringWithdraw.value = nil
        #expect(delivery.queues.value["chat"]?.count == 1)
        h.clock.advance(by: 30)
        h.relaunch()
        await h.engine.bootstrap()
        #expect(delivery.queues.value["chat"]?.isEmpty == true)
        #expect(h.env.woken.value.isEmpty)
    }

    /// The add's answer is still on its way, or a tick waits for a slow server: neither keeps the message.
    @Test func quitDuringTheAddWithdraws() async throws {
        let (h, delivery) = try await harness(countdown: 10)
        let quit = Box<Task<Bool, Never>?>(nil)
        delivery.duringEnqueue.value = {
            let engine = h.engine!
            quit.value = Task { await engine.prepareForTermination(timeout: .seconds(10)) }
            try? await Task.sleep(for: .milliseconds(100))
        }
        await step(h, 10)
        #expect(await quit.value?.value == true)
        #expect(h.sent == ["chat"])
        #expect(delivery.queues.value["chat"]?.isEmpty == true)
        #expect(try pending(h).withdrawnAt != nil && pending(h).leftQueueAt == nil)
    }

    @Test func quitDoesNotWaitForASlowTick() async throws {
        let (h, delivery) = try await harness()
        h.account.script(limitsMethod, result: open, delay: .seconds(3))
        h.clock.advance(by: 90)
        let slow = Task { await h.engine.tick() }
        try await Task.sleep(for: .milliseconds(50))
        let start = ContinuousClock.now
        #expect(await h.engine.prepareForTermination(timeout: .seconds(2)))
        #expect(ContinuousClock.now - start < .seconds(2))
        #expect(delivery.queues.value["chat"]?.isEmpty == true)
        await slow.value
    }

    /// A withdrawal that has just failed is tried once more, without the usual pause.
    @Test func quitAsksAgainAtOnce() async throws {
        let (h, delivery) = try await harness()
        delivery.withdrawError.value = DesktopQueueError.outcomeUnknown("lost")
        h.limits(closed)
        await step(h, 40)
        #expect(delivery.withdrawals.value.count == 1)
        delivery.withdrawError.value = nil
        #expect(await h.engine.prepareForTermination(timeout: .seconds(10)))
        #expect(delivery.queues.value["chat"]?.isEmpty == true)
    }

    /// The tick that was about to send when the app quit sends nothing.
    @Test func quitRightBeforeTheAddSendsNothing() async throws {
        let (h, delivery) = try await harness(countdown: 10)
        h.env.duringFolderCheck.value = { _ = await h.engine.prepareForTermination(timeout: .seconds(10)) }
        await step(h, 10)
        #expect(delivery.enqueueCalls.value == 0)
        #expect(try h.state().pendingDeliveries.isEmpty && h.state().settledStops.isEmpty)
    }

    /// All that needs no waiting is on disk when `beginTermination` returns, for a process that ends there.
    @Test func quittingIsSavedAtOnce() async throws {
        let (h, delivery) = try await harness()
        h.engine.beginTermination()
        #expect(try pending(h).withdrawal == .quit)
        #expect(delivery.withdrawals.value.isEmpty)
        h.clock.advance(by: 5)
        h.relaunch()
        await h.engine.bootstrap()
        #expect(delivery.queues.value["chat"]?.isEmpty == true)
        await h.run(for: 600)
        #expect(h.sent == ["chat"])
    }

    @Test func quitWithNothingQueuedIsImmediate() async throws {
        let (h, delivery) = try await harness(countdown: 10)
        #expect(!h.engine.hasQueuedMessages)
        #expect(await h.engine.prepareForTermination(timeout: .seconds(10)))
        let reads = h.limitReads
        await step(h, 10)
        #expect(h.limitReads == reads)
        #expect(delivery.enqueueCalls.value == 0 && delivery.withdrawals.value.isEmpty)
        // The stop itself is untouched: the next launch continues it.
        h.relaunch()
        await h.run(for: 60)
        #expect(h.sent == ["chat"])
    }

    // MARK: One session per folder

    /// A Codex in a Terminal tab works in the folder: the chat waits for it, also when asked by hand.
    @Test(arguments: [false, true])
    func terminalInTheSameFolderHoldsTheChatBack(byHand: Bool) async throws {
        let delivery = FakeDesktopDelivery()
        let h = try DesktopHarness(settings: acceptedSettings { $0.countdownSeconds = 0 }, desktop: delivery)
        try h.put(.init(id: "chat", stoppedAt: t0.addingTimeInterval(-60), updatedAt: t0.addingTimeInterval(-60)))
        try h.put(.init(id: "tui", stoppedAt: nil, originator: "codex-tui"))
        try h.startTurn("tui")
        if !byHand { h.engine.setDesktopGuarded("chat", true) }
        h.limits(open)
        await h.engine.tick()
        if byHand {
            await h.engine.continueNow(threadId: "chat")
            #expect(h.desktop("chat")?.continueStatus == .waitingForFolder)
            #expect(h.skips().isEmpty)
        }
        await h.run(for: 600)
        #expect(delivery.enqueueCalls.value == 0)
        try h.endTurn("tui", limit: false)
        await step(h, 30)
        #expect(h.sent == ["chat"])
        #expect(try pending(h).isManual == (byHand ? true : nil))
        // Asked for once, sent once.
        try h.pickUp("chat")
        await h.run(for: 600)
        #expect(h.sent == ["chat"])
        #expect(h.writes.isEmpty)
    }

    @Test(arguments: ["cancel", "pause", "untick", "owner"])
    func requestThatWaitsForTheFolderCanBeTakenBack(how: String) async throws {
        let delivery = FakeDesktopDelivery()
        let h = try DesktopHarness(settings: acceptedSettings { $0.countdownSeconds = 0 }, desktop: delivery)
        try h.put(.init(id: "chat", stoppedAt: t0.addingTimeInterval(-60), updatedAt: t0.addingTimeInterval(-60)))
        try h.put(.init(id: "busy", stoppedAt: nil))
        try h.startTurn("busy")
        h.limits(open)
        await h.engine.tick()
        await h.engine.continueNow(threadId: "chat")
        #expect(h.desktop("chat")?.continueStatus == .waitingForFolder)
        switch how {
        case "cancel": h.engine.cancelContinue(threadId: "chat")
        case "pause": h.engine.pause(true)
        case "untick": h.engine.setDesktopGuarded("chat", false)
        default: try h.startTurn("chat")
        }
        await step(h, 30)
        // A cancel or an untick is about the whole stop.
        #expect(h.desktop("chat")?.continueStatus == (["cancel", "untick"].contains(how) ? .settled : nil))
        try h.endTurn("busy", limit: false)
        await h.run(for: 300)
        #expect(delivery.enqueueCalls.value == 0)
        #expect(h.skips().isEmpty)
    }

    /// The limit may be gone again by the time the folder is free.
    @Test func requestThatWaitedForTheFolderStillNeedsTheGate() async throws {
        let delivery = FakeDesktopDelivery()
        let h = try DesktopHarness(desktop: delivery)
        try h.put(.init(id: "chat", stoppedAt: t0.addingTimeInterval(-60), updatedAt: t0.addingTimeInterval(-60)))
        try h.put(.init(id: "busy", stoppedAt: nil))
        try h.startTurn("busy")
        h.limits(open)
        await h.engine.tick()
        await h.engine.continueNow(threadId: "chat")
        h.limits(closed)
        try h.endTurn("busy", limit: false)
        await step(h, 10)
        #expect(delivery.enqueueCalls.value == 0)
        #expect(h.skips() == ["Codex still reports the limit as reached."])
    }

    /// A chat that is not ticked counts as well.
    @Test func unguardedChatHoldsTheFolder() async throws {
        let (h, _) = try await harness([.init(id: "guarded")], limits: closed)
        try h.put(.init(id: "manual"))
        h.limits(open)
        await h.engine.continueNow(threadId: "manual")
        #expect(h.sent == ["manual"])
        await step(h, 10)
        try h.pickUp("manual")
        await h.run(for: 600)
        #expect(h.sent == ["manual"])
        #expect(h.countdowns == 0)
        try h.endTurn("manual", limit: false)
        await step(h, 30)
        #expect(h.sent == ["manual", "guarded"])
    }

    /// It could still start at any time, so nobody else gets the folder, by hand neither. The Mac may sleep.
    @Test func messageThatCannotBeWithdrawnHoldsTheFolder() async throws {
        let (h, delivery) = try await harness([
            .init(id: "first"), .init(id: "second", stoppedAt: t0.addingTimeInterval(-60), updatedAt: t0.addingTimeInterval(-60)),
            .init(id: "elsewhere", stoppedAt: t0.addingTimeInterval(-120), cwd: "/q", updatedAt: t0.addingTimeInterval(-120)),
        ])
        #expect(h.sent == ["first"])
        delivery.withdrawError.value = DesktopQueueError.outcomeUnknown("lost")
        await h.run(for: 900)
        #expect(h.sent == ["first", "elsewhere"])
        await h.engine.continueNow(threadId: "second")
        #expect(h.sent == ["first", "elsewhere"])
        try h.pickUp("elsewhere")
        await h.run(for: 60)
        try h.endTurn("elsewhere", limit: false)
        await h.run(for: 60)
        #expect(h.env.keepAwake.value.last == false)

        delivery.withdrawError.value = nil
        await h.run(for: 600)
        #expect(h.sent == ["first", "elsewhere", "second"])
    }

    // MARK: Waking takes what a send takes

    /// The app was away while the message waited. ChatGPT isn't woken before the limits and the chat were
    /// looked at again.
    @Test(arguments: ["gate closed", "read fails", "owner typed", "all well"])
    func relaunchLooksBeforeItWakes(case what: String) async throws {
        let (h, delivery) = try await harness()
        switch what {
        case "gate closed": h.limits(closed)
        case "read fails": h.account.scriptError(limitsMethod, code: -32000, message: "boom")
        case "owner typed": try h.startTurn("chat")
        default: break
        }
        h.clock.advance(by: 60)
        h.relaunch()
        await h.engine.bootstrap()
        #expect(h.env.woken.value.isEmpty)
        #expect(delivery.withdrawals.value.isEmpty)
        await h.engine.tick()
        await h.run(for: 30, step: 10)
        #expect(h.env.woken.value == (what == "all well" ? ["chat"] : []))
        let isWithdrawn = what == "gate closed" || what == "owner typed"
        #expect(delivery.withdrawals.value == (isWithdrawn ? ["item-1"] : []))
        #expect(h.sent == ["chat"])
    }

    /// The last answer is too old when the time to wake comes: it is asked for again.
    @Test func wakingReadsTheLimitsAgain() async throws {
        let (h, delivery) = try await harness()
        h.limits(closed)
        await step(h, 40)
        #expect(h.env.woken.value.isEmpty)
        #expect(delivery.queues.value["chat"]?.isEmpty == true)
    }

    // MARK: Turned off, read-only, cancelled while it is taken back

    @Test func turningAutoContinueOffWithdraws() async throws {
        let (h, delivery) = try await harness()
        h.settings.value.autoContinue = false
        await step(h, 10)
        #expect(delivery.queues.value["chat"]?.isEmpty == true)
        await h.run(for: 60, step: 10)
        #expect(h.env.woken.value.isEmpty)
        #expect(try h.activity().contains { $0.kind == .continueSkipped && $0.detail == "Auto-continue is off." })
    }

    @Test func turningAutoContinueOffKeepsAContinueByHand() async throws {
        let delivery = FakeDesktopDelivery()
        let h = try DesktopHarness(desktop: delivery)
        try h.put(.init(id: "chat"))
        h.limits(open)
        await h.engine.tick()
        await h.engine.continueNow(threadId: "chat")
        #expect(try pending(h).isManual == true)
        h.settings.value.autoContinue = false
        await h.run(for: 40, step: 10)
        #expect(delivery.withdrawals.value.isEmpty)
        #expect(h.env.woken.value == ["chat"])
    }

    /// Codex changed how it reports usage: the gate can't be trusted any more.
    @Test(arguments: [false, true])
    func readOnlyModeWithdraws(manual: Bool) async throws {
        let (h, delivery) = try await harness(limits: manual ? closed : open)
        if manual {
            h.engine.setDesktopGuarded("chat", false)
            h.limits(open)
            await h.engine.continueNow(threadId: "chat")
        }
        #expect(delivery.queues.value["chat"]?.count == 1)
        h.limits(#"{"accountId":"acct-1","rateLimits":{"primary":{"usedPercent":"x"}}}"#)
        // The next read, which the wake forces at the latest.
        await step(h, 10)
        await step(h, 25)
        #expect(h.engine.health != .full)
        #expect(delivery.queues.value["chat"]?.isEmpty == true)
        #expect(h.env.woken.value.isEmpty)
    }

    /// It is being taken back only until the limit is back; the owner's cancel makes that final.
    @Test(arguments: ["cancel", "untick"], [false, true])
    func cancelDuringATemporaryWithdrawalIsFinal(how: String, alreadyRemoved: Bool) async throws {
        let (h, delivery) = try await harness()
        if !alreadyRemoved { delivery.withdrawError.value = DesktopQueueError.outcomeUnknown("lost") }
        h.limits(closed)
        await step(h, 40)
        #expect(try pending(h).withdrawal == .limitClosed)
        #expect(try (pending(h).withdrawnAt != nil) == alreadyRemoved)
        #expect(h.desktop("chat")?.continueStatus == .queued)
        if how == "cancel" { h.engine.cancelContinue(threadId: "chat") } else { h.engine.setDesktopGuarded("chat", false) }
        #expect(try pending(h).withdrawal == .cancelled)
        delivery.withdrawError.value = nil
        await h.run(for: 300)
        #expect(delivery.queues.value["chat"]?.isEmpty == true)
        #expect(try h.activity().filter { $0.kind == .continueCancelled }.count == 1)
        if how == "untick" { h.engine.setDesktopGuarded("chat", true) }
        h.limits(open)
        await h.run(for: 900)
        #expect(h.sent == ["chat"])
    }

    // MARK: Adds that fail and change nothing

    @Test func failedAddIsTriedAgain() async throws {
        let (h, delivery) = try await harness(limits: closed)
        delivery.enqueueError.value = DesktopQueueError.failed("thread/queue/list: timeout")
        h.limits(open)
        await step(h, 3600)
        #expect(delivery.enqueueCalls.value == 1)
        #expect(h.skips().isEmpty)
        #expect(try h.state().pendingDeliveries.isEmpty && h.state().settledStops.isEmpty)
        delivery.enqueueError.value = nil
        await step(h, 10)
        #expect(delivery.enqueueCalls.value == 1)
        await step(h, 20)
        #expect(h.sent == ["chat"])
        #expect(try h.state().loop["chat"]?.consecutive == 1)
    }

    /// 0, 30 and 150 s; then the owner is told.
    @Test func failedAddIsGivenUpAfterThreeTries() async throws {
        let (h, delivery) = try await harness(countdown: 10)
        delivery.enqueueError.value = DesktopQueueError.failed("no")
        await h.run(for: 3600, step: 10)
        #expect(delivery.enqueueCalls.value == 3)
        #expect(h.skips() == ["no"])
        #expect(h.countdowns == 1)
        #expect(h.desktop("chat")?.continueStatus == .settled)
        // By hand it still works.
        delivery.enqueueError.value = nil
        await h.engine.continueNow(threadId: "chat")
        #expect(h.sent == ["chat"])
    }

    @Test func retryLooksAtTheGateAgain() async throws {
        let (h, delivery) = try await harness(limits: closed)
        delivery.enqueueError.value = DesktopQueueError.failed("no")
        h.limits(open)
        await step(h, 3600)
        #expect(delivery.enqueueCalls.value == 1)
        delivery.enqueueError.value = nil
        h.limits(closed)
        await h.run(for: 600)
        #expect(delivery.enqueueCalls.value == 1)
        h.limits(open)
        await h.run(for: 600)
        #expect(h.sent == ["chat"])
    }

    /// Cancelled while the failing add was on its way: not tried again.
    @Test func cancelledFailedAddIsNotTriedAgain() async throws {
        let (h, delivery) = try await harness(countdown: 10)
        delivery.enqueueError.value = DesktopQueueError.failed("no")
        delivery.duringEnqueue.value = { h.engine.cancelNextAction() }
        await step(h, 10)
        await h.run(for: 900)
        #expect(delivery.enqueueCalls.value == 1)
        #expect(h.skips().isEmpty)
        #expect(try h.activity().filter { $0.kind == .continueCancelled }.count == 1)
    }

    /// A failed "Continue now" doesn't cost a ticked chat its automatic continue.
    @Test func failedContinueByHandKeepsTheAutomaticOne() async throws {
        let (h, delivery) = try await harness(countdown: 10)
        delivery.enqueueError.value = DesktopQueueError.failed("no")
        await h.engine.continueNow(threadId: "chat")
        #expect(h.skips() == ["no"])
        delivery.enqueueError.value = nil
        await h.run(for: 60)
        #expect(h.sent == ["chat"])
    }

    /// The limits can't be read when the countdown ends: it starts over, but is told once.
    @Test func repeatedCountdownIsToldOnce() async throws {
        let (h, delivery) = try await harness(countdown: 10)
        h.account.scriptError(limitsMethod, code: -32000, message: "boom")
        await h.run(for: 60, step: 10)
        #expect(h.countdowns == 1)
        #expect(delivery.enqueueCalls.value == 0)
        // The limit was reached again in between: a new countdown is news.
        h.limits(closed)
        await h.run(for: 120)
        h.limits(open)
        await h.run(for: 600)
        #expect(h.countdowns == 2)
        #expect(h.sent == ["chat"])
    }

    // MARK: Too old

    /// "Open ChatGPT and the guarded chat continues", but the owner opened it too late.
    @Test(arguments: [false, true])
    func expiredStopIsToldOnce(weekly: Bool) async throws {
        let reset = t0.addingTimeInterval(3600)
        let (h, delivery) = try await harness(
            limits: weekly ? limitsJSON(allowed: false, five: 10, weekly: 100, weeklyResets: reset) : closed)
        h.env.app.value = .notRunning
        h.limits(open)
        await h.run(for: weekly ? 7200 : 86_400, step: 600)
        #expect(h.notes.filter { $0 == .desktopClosed(threadId: "chat") }.count == 1)
        #expect(h.skips().isEmpty)
        await h.run(for: 1200, step: 600)
        #expect(h.skips() == [Self.expired])
        h.env.app.value = .running
        await h.run(for: 1800)
        h.relaunch()
        await h.run(for: 1800)
        #expect(h.skips() == [Self.expired])
        #expect(delivery.enqueueCalls.value == 0)
    }

    /// The same when the Mac slept through it, but not for a stop that nobody waited for.
    @Test func onlyAwaitedStopsExpire() async throws {
        let (h, _) = try await harness(limits: closed)
        try h.put(.init(id: "old", stoppedAt: t0.addingTimeInterval(-3 * 86_400)))
        h.engine.setDesktopGuarded("old", true)
        await h.engine.tick()
        h.clock.advance(by: 2 * 86_400)
        h.relaunch()
        h.limits(open)
        await h.run(for: 600)
        #expect(h.skips() == [Self.expired])
        #expect(h.skips("old").isEmpty)
        #expect(h.sent.isEmpty)
    }

    // MARK: Late or missing answers

    /// ChatGPT had started the turn when the message was removed; its client id is written later.
    @Test func startedTurnGetsTimeToShowItsClientId() async throws {
        let (h, delivery) = try await harness()
        await h.run(for: 120, step: 10)
        #expect(try pending(h).withdrawnAt != nil)
        try h.startTurn("chat")
        await h.run(for: 100, step: 10)
        #expect(h.skips().isEmpty)
        #expect(try h.state().loop["chat"]?.consecutive == 1)
        try h.startTurn("chat", clientId: delivery.added.value[0].clientMessageId)
        await h.run(for: 30, step: 10)
        #expect(h.notes.contains(.continueSent(threadId: "chat")))
        #expect(h.skips().isEmpty)
        #expect(try h.state().loop["chat"]?.consecutive == 1)
    }

    /// With ChatGPT gone nothing can send the message or take it back. An update that replaces the app
    /// takes minutes and forgets nothing.
    @Test func uninstalledChatGPTIsNotAskedForever() async throws {
        let (h, delivery) = try await harness()
        h.env.app.value = .notInstalled
        delivery.withdrawError.value = DesktopQueueError.appNotFound
        delivery.queueError.value = DesktopQueueError.appNotFound
        await h.run(for: 1800)
        #expect(try h.state().pendingDeliveries.count == 1)
        await h.run(for: 3600)
        #expect(try h.state().pendingDeliveries.isEmpty)
        #expect(h.skips() == ["ChatGPT app is not installed"])
        let attempts = delivery.withdrawals.value.count
        await h.run(for: 86_400, step: 1800)
        #expect(delivery.withdrawals.value.count == attempts)
    }

    /// The Terminal session and the reset credit of a tick that was still waiting for the limits when the app
    /// began to quit. The withdrawal is slow, so the process lives on for a while.
    @Test(arguments: ["terminal", "credit"])
    func quitStopsARunningTick(what: String) async throws {
        let delivery = FakeDesktopDelivery()
        let h = try DesktopHarness(settings: acceptedSettings { $0.countdownSeconds = 10 }, desktop: delivery)
        try h.put(.init(id: "chat", cwd: "/q"))
        try h.put(.init(id: "tui", stoppedAt: t0.addingTimeInterval(-60), originator: "codex-tui", updatedAt: t0.addingTimeInterval(-60)))
        h.limits(open)
        if what == "terminal" {
            h.env.tabs.value = [tab()]
            h.loaded(["tui"])
            h.engine.setGuarded(ref(), true)
        }
        await h.engine.tick()
        await h.engine.continueNow(threadId: "chat")
        var answer = open
        if what == "credit" {
            h.settings.value.autoSpendEnabled = true
            answer = limitsJSON(allowed: true, five: 40, weekly: 98, credits: [("c1", nil)])
            h.account.script(consumeMethod, result: #"{"outcome":"reset"}"#)
        }
        h.account.script(limitsMethod, result: answer, delay: .milliseconds(300))
        delivery.duringWithdraw.value = { try? await Task.sleep(for: .milliseconds(700)) }
        h.clock.advance(by: what == "terminal" ? 10 : 70)
        let running = Task { await h.engine.tick() }
        try await Task.sleep(for: .milliseconds(100))
        #expect(h.writes.isEmpty)
        #expect(await h.engine.prepareForTermination(timeout: .seconds(10)))
        await running.value
        #expect(h.writes.isEmpty)
        #expect(try h.state().autoSpend == nil)
        #expect(try h.state().pendingDeliveries.map(\.threadId) == ["chat"])

        // Without the quit both happen, so this test looks at the right moment.
        h.relaunch()
        h.limits(answer)
        await h.run(for: 60, step: 10)
        #expect(h.writes == [what == "terminal" ? "turn/start" : consumeMethod])
    }

    // MARK: Every countdown can be cancelled

    /// What ended the countdown lasted an hour: the next one is news, as its Cancel is all the owner gets.
    @Test(arguments: ["folder", "untick", "auto-continue", "mode", "read fails"])
    func laterCountdownIsToldAgain(ended: String) async throws {
        let (h, delivery) = try await harness(countdown: 10)
        #expect(h.countdowns == 1)
        switch ended {
        case "folder":
            try h.put(.init(id: "busy", stoppedAt: nil, updatedAt: h.clock.now))
            try h.startTurn("busy")
        case "untick": h.engine.setDesktopGuarded("chat", false)
        case "auto-continue": h.settings.value.autoContinue = false
        case "mode": h.settings.value.desktopMode = .notifyOnly
        default: h.account.scriptError(limitsMethod, code: -32000, message: "boom")
        }
        await step(h, 10)
        for _ in 0..<6 {
            h.clock.advance(by: 600)
            if ended == "folder" { try h.startTurn("busy", turn: "b") }
            await h.engine.tick()
        }
        #expect(h.countdowns == 1)
        #expect(delivery.enqueueCalls.value == 0)
        switch ended {
        case "folder": try h.endTurn("busy", turn: "b", limit: false)
        case "untick": h.engine.setDesktopGuarded("chat", true)
        case "auto-continue": h.settings.value.autoContinue = true
        case "mode": h.settings.value.desktopMode = .automatic
        default: h.limits(open)
        }
        await h.run(for: 90, step: 10)
        #expect(h.countdowns == 2)
        #expect(h.sent == ["chat"])
    }

    /// Every other read fails for a while: the owner isn't told every time, but not only an hour ago either.
    @Test func flakyReadsTellTheCountdownNowAndThen() async throws {
        let (h, delivery) = try await harness(countdown: 10)
        for _ in 0..<60 {
            h.account.scriptError(limitsMethod, code: -32000, message: "boom")
            await step(h, 10)
            h.limits(open)
            await step(h, 60)
        }
        #expect(delivery.enqueueCalls.value == 0)
        #expect((4...12).contains(h.countdowns))
    }

    // MARK: Send again while the folder is in use

    /// The unconfirmed message must not make its own "Send again" disappear. It goes out once, with the same
    /// id (D24), whether the folder is in use or not.
    @Test(arguments: [true, false])
    func sendAgainWaitsForTheFolder(busy: Bool) async throws {
        let (h, delivery) = try await harness()
        let id = delivery.added.value[0].clientMessageId
        // Taken and never confirmed.
        delivery.queues.value = [:]
        await h.run(for: 300)
        #expect(h.desktop("chat")?.continueStatus == .unconfirmed)
        if busy {
            try h.put(.init(id: "busy", stoppedAt: nil, updatedAt: h.clock.now))
            try h.startTurn("busy")
        }
        await step(h, 10)
        await h.engine.continueNow(threadId: "chat")
        if busy {
            #expect(h.desktop("chat")?.continueStatus == .waitingForFolder)
            await h.run(for: 120)
            #expect(h.desktop("chat")?.continueStatus == .waitingForFolder)
            #expect(h.sent.count == 1)
            try h.endTurn("busy", limit: false)
            await step(h, 30)
        }
        #expect(delivery.added.value.map(\.clientMessageId) == [id, id])
        #expect(try h.state().pendingDeliveries.map(\.clientMessageId) == [id])
        try h.pickUp("chat")
        await h.run(for: 900)
        #expect(h.sent.count == 2)
        #expect(h.notes.filter { $0 == .continueSent(threadId: "chat") }.count == 1)
    }

    /// The first message turns up after all while its "Send again" waits: nothing is sent twice.
    @Test func waitingSendAgainEndsWhenTheFirstOneIsConfirmed() async throws {
        let (h, delivery) = try await harness()
        delivery.queues.value = [:]
        await h.run(for: 300)
        try h.put(.init(id: "busy", stoppedAt: nil, updatedAt: h.clock.now))
        try h.startTurn("busy")
        await step(h, 10)
        await h.engine.continueNow(threadId: "chat")
        try h.startTurn("chat", clientId: delivery.added.value[0].clientMessageId)
        await step(h, 30)
        try h.endTurn("busy", limit: false)
        await h.run(for: 600)
        #expect(h.sent.count == 1)
        #expect(h.notes.contains(.continueSent(threadId: "chat")))
    }

    /// The owner has queued something of their own meanwhile: ours isn't added again, and one that still
    /// waits among them is taken back (D38).
    @Test(arguments: [true, false])
    func sendAgainNextToTheOwnersMessage(oursStillWaits: Bool) async throws {
        let (h, delivery) = try await harness()
        let ours = try #require(delivery.queues.value["chat"]?.first)
        delivery.queues.value = [:]
        await h.run(for: 300)
        delivery.queues.value["chat"] = (oursStillWaits ? [ours] : []) + [.init(id: "owner", clientId: nil)]
        await h.engine.continueNow(threadId: "chat")
        // At once: ChatGPT would send it after the owner's.
        #expect(delivery.queues.value["chat"] == [.init(id: "owner", clientId: nil)])
        await h.run(for: 60, step: 10)
        #expect(h.sent.count == 1)
        #expect(delivery.queues.value["chat"] == [.init(id: "owner", clientId: nil)])
        #expect(h.skips() == [Self.queueBusy])
    }

    // MARK: Requests that wait end with what they wait for

    /// Turned off while the request waits for the folder: it is gone, also when the chats are on again.
    @Test(arguments: [DesktopContinueMode.off, .notifyOnly])
    func turningChatsOffDropsWaitingRequests(mode: DesktopContinueMode) async throws {
        let delivery = FakeDesktopDelivery()
        let h = try DesktopHarness(settings: acceptedSettings { $0.countdownSeconds = 0 }, desktop: delivery)
        try h.put(.init(id: "chat", stoppedAt: t0.addingTimeInterval(-60), updatedAt: t0.addingTimeInterval(-60)))
        try h.put(.init(id: "busy", stoppedAt: nil))
        try h.startTurn("busy")
        h.limits(open)
        await h.engine.tick()
        await h.engine.continueNow(threadId: "chat")
        h.settings.value.desktopMode = mode
        await h.run(for: 60)
        try h.endTurn("busy", limit: false)
        h.settings.value.desktopMode = .automatic
        await h.run(for: 600)
        #expect(delivery.enqueueCalls.value == 0)
        #expect(h.desktop("chat")?.continueStatus == nil)
    }

    /// Cancel means this stop, not only the request: a ticked chat isn't continued on its own afterwards.
    @Test(arguments: ["cancel", "untick"])
    func cancelledRequestEndsTheAutomaticContinueToo(how: String) async throws {
        let (h, delivery) = try await harness(limits: closed)
        try h.put(.init(id: "busy", stoppedAt: nil))
        try h.startTurn("busy")
        h.limits(open)
        await h.engine.continueNow(threadId: "chat")
        #expect(h.desktop("chat")?.continueStatus == .waitingForFolder)
        if how == "cancel" {
            h.engine.cancelContinue(threadId: "chat")
        } else {
            h.engine.setDesktopGuarded("chat", false)
            h.engine.setDesktopGuarded("chat", true)
        }
        #expect(h.desktop("chat")?.continueStatus == .settled)
        try h.endTurn("busy", limit: false)
        await h.run(for: 600)
        #expect(delivery.enqueueCalls.value == 0)
        // The next stop is another matter.
        try h.put(.init(id: "chat", stoppedAt: h.clock.now, turn: "turn-2"))
        await h.run(for: 60)
        #expect(h.sent == ["chat"])
    }

    // MARK: The last look before the add

    /// The chat can't be read when the countdown ends: nothing is sent on what was known before, and the stop
    /// isn't given up.
    @Test(arguments: ["rollout", "index"])
    func unreadableChatIsNotSentTo(what: String) async throws {
        let (h, delivery) = try await harness(countdown: 10)
        let good = try Data(contentsOf: h.index)
        if what == "rollout" {
            try h.put(.init(id: "chat", compressed: true))
        } else {
            try Data(String(repeating: "not a database ", count: 100).utf8).write(to: h.index)
        }
        await step(h, 10)
        await h.run(for: 60)
        #expect(delivery.enqueueCalls.value == 0)
        #expect(h.skips().isEmpty)
        if what == "rollout" { try h.put(.init(id: "chat")) } else { try good.write(to: h.index) }
        await h.run(for: 90, step: 10)
        #expect(h.sent == ["chat"])
    }

    /// The chat ran into the limit once more during the countdown: that one gets its own countdown.
    @Test func newerStopIsNotContinuedByAnOldCountdown() async throws {
        let (h, delivery) = try await harness(countdown: 10)
        h.clock.advance(by: 10)
        try h.put(.init(id: "chat", stoppedAt: h.clock.now, turn: "turn-2"))
        await h.engine.tick()
        #expect(delivery.enqueueCalls.value == 0)
        #expect(h.skips() == ["The session changed during the countdown."])
        #expect(h.countdowns == 2)
        await step(h, 10)
        #expect(h.sent == ["chat"])
    }

    /// ChatGPT is missing while it is updated, again and again, or lies where the delivery doesn't look. Only
    /// one that stays uninstalled is given up.
    @Test func updatedOrMovedChatGPTIsNotForgotten() async throws {
        let (h, delivery) = try await harness()
        for _ in 0..<3 {
            h.env.app.value = .notInstalled
            delivery.withdrawError.value = DesktopQueueError.appNotFound
            await h.run(for: 2400)
            h.env.app.value = .running
            delivery.withdrawError.value = DesktopQueueError.outcomeUnknown("lost")
            await h.run(for: 900)
        }
        h.env.app.value = .notRunning
        delivery.withdrawError.value = DesktopQueueError.appNotFound
        await h.run(for: 7200)
        #expect(try h.state().pendingDeliveries.count == 1)
        #expect(h.skips().isEmpty)
        delivery.withdrawError.value = nil
        await h.run(for: 600)
        #expect(delivery.queues.value["chat"]?.isEmpty == true)
    }

    // MARK: Cancel always counts

    /// The countdown was told, but it ended without a send and starts over later, maybe without being told
    /// again. A Cancel in between, on the notification or in the menu, is about the stop: nothing is sent.
    @Test(arguments: ["notification", "menu"], [0, 10, 25, 55])
    func cancelAfterAFailedReadCounts(from: String, gap: Int) async throws {
        let (h, delivery) = try await harness(countdown: 10)
        h.account.scriptError(limitsMethod, code: -32000, message: "boom")
        await step(h, 10)
        if gap > 0 { await step(h, TimeInterval(gap)) }
        if from == "menu" {
            // What is cancelled there has to be shown.
            guard case .continueAt(_, threadId: "chat", _) = h.engine.nextAction?.kind else {
                Issue.record("nothing to cancel: \(String(describing: h.engine.nextAction))")
                return
            }
            h.engine.cancelNextAction()
        } else {
            h.engine.cancelContinue(threadId: "chat")
        }
        #expect(h.engine.nextAction == nil)
        #expect(h.desktop("chat")?.continueStatus == .settled)
        #expect(try h.activity().filter { $0.kind == .continueCancelled }.map(\.text) == ["devam et"])
        // Pressed twice, logged once.
        h.engine.cancelContinue(threadId: "chat")
        h.limits(open)
        await h.run(for: 300, step: 10)
        h.relaunch()
        await h.run(for: 300)
        #expect(h.countdowns == 1)
        #expect(delivery.enqueueCalls.value == 0)
        #expect(try h.activity().filter { $0.kind == .continueCancelled }.count == 1)
        // The next stop is continued.
        try h.put(.init(id: "chat", stoppedAt: h.clock.now, turn: "turn-2"))
        await h.run(for: 60, step: 10)
        #expect(h.sent == ["chat"])
    }

    /// The same while the chat waits for its folder, for ChatGPT or until it can be read again.
    @Test(arguments: ["folder", "closed", "index", "rollout"])
    func cancelWhileSomethingIsInTheWayCounts(what: String) async throws {
        let (h, delivery) = try await harness(countdown: 10)
        let good = try Data(contentsOf: h.index)
        switch what {
        case "folder":
            try h.put(.init(id: "busy", stoppedAt: nil, updatedAt: h.clock.now))
            try h.startTurn("busy")
        case "closed": h.env.app.value = .notRunning
        case "rollout": try h.put(.init(id: "chat", compressed: true))
        default: try Data(String(repeating: "not a database ", count: 100).utf8).write(to: h.index)
        }
        await step(h, 10)
        h.engine.cancelContinue(threadId: "chat")
        #expect(try h.state().settledStops == ["chat": "turn-1"])
        await step(h, 30)
        switch what {
        case "folder": try h.endTurn("busy", limit: false)
        case "closed": h.env.app.value = .running
        case "rollout": try h.put(.init(id: "chat"))
        default: try good.write(to: h.index)
        }
        await h.run(for: 300, step: 10)
        #expect(h.countdowns == 1)
        #expect(delivery.enqueueCalls.value == 0)
        #expect(try h.activity().filter { $0.kind == .continueCancelled }.count == 1)
    }

    /// The add failed, and the next chat's countdown runs meanwhile. Each Cancel ends its own chat only.
    @Test func cancelBetweenTriesLeavesTheOtherChatAlone() async throws {
        let (h, delivery) = try await harness([
            .init(id: "chat"),
            .init(id: "other", stoppedAt: t0.addingTimeInterval(-60), cwd: "/q", updatedAt: t0.addingTimeInterval(-60)),
        ], countdown: 10)
        #expect(h.notes.contains(.continueCountdown(threadId: "chat", turnId: "turn-1", seconds: 10)))
        delivery.enqueueError.value = DesktopQueueError.failed("no")
        await step(h, 10)
        delivery.enqueueError.value = nil
        guard case .countdown(_, threadId: "other", _) = h.engine.nextAction?.kind else {
            Issue.record("unexpected \(String(describing: h.engine.nextAction))")
            return
        }
        let shown = h.engine.nextAction
        h.engine.cancelContinue(threadId: "chat")
        #expect(h.engine.nextAction == shown)
        await h.run(for: 30, step: 10)
        #expect(h.sent == ["other"])
        try h.pickUp("other")
        await h.run(for: 600)
        #expect(h.sent == ["other"])
        #expect(h.countdowns == 2)
    }

    /// Nothing to end: the chat isn't on a stop, or this one is over already.
    @Test func cancelWithoutAStopChangesNothing() async throws {
        let (h, _) = try await harness(countdown: 10)
        try h.put(.init(id: "done", stoppedAt: nil))
        await step(h, 5)
        h.engine.cancelContinue(threadId: "done")
        h.engine.cancelContinue(threadId: "unknown")
        #expect(try h.state().settledStops.isEmpty)
        #expect(try !h.activity().contains { $0.kind == .continueCancelled })
        await step(h, 5)
        #expect(h.sent == ["chat"])
    }

    // MARK: When a countdown is told again

    /// It ended at 10 s in a failed read. Up to two minutes later it is still the same one to the owner.
    @Test(arguments: [(70, 1), (130, 1), (190, 2), (310, 2)])
    func countdownIsToldAgainAfterTwoMinutes(readsAgainAt: Int, told: Int) async throws {
        let (h, _) = try await harness(countdown: 10)
        h.account.scriptError(limitsMethod, code: -32000, message: "boom")
        await step(h, 10)
        for second in stride(from: 70, through: readsAgainAt, by: 60) {
            #expect(h.countdowns == 1)
            if second == readsAgainAt { h.limits(open) }
            await step(h, 60)
        }
        #expect(h.countdowns == told)
        await step(h, 10)
        #expect(h.sent == ["chat"])
    }

    /// Something else than a failed read ended it, if only for a moment: the next one is news at once.
    @Test(arguments: ["folder", "closed", "untick", "auto-continue", "mode", "pause", "gate", "skip"])
    func interruptedCountdownIsToldAgainAtOnce(by: String) async throws {
        let (h, _) = try await harness(countdown: 10)
        switch by {
        case "folder":
            try h.put(.init(id: "busy", stoppedAt: nil, updatedAt: h.clock.now))
            try h.startTurn("busy")
        case "closed": h.env.app.value = .notRunning
        case "untick": h.engine.setDesktopGuarded("chat", false)
        case "auto-continue": h.settings.value.autoContinue = false
        case "mode": h.settings.value.desktopMode = .notifyOnly
        case "pause": h.engine.pause(true)
        case "gate": h.limits(closed)
        default: h.account.scriptError(limitsMethod, code: -32000, message: "boom")
        }
        await step(h, 10)
        // Its notification takes the countdown's place, so that has to come back.
        if by == "skip" { await h.engine.continueNow(threadId: "chat") }
        #expect(h.countdowns == 1)
        switch by {
        case "folder": try h.endTurn("busy", limit: false)
        case "closed": h.env.app.value = .running
        case "untick": h.engine.setDesktopGuarded("chat", true)
        case "auto-continue": h.settings.value.autoContinue = true
        case "mode": h.settings.value.desktopMode = .automatic
        case "pause": h.engine.pause(false)
        default: h.limits(open)
        }
        await h.run(for: 80, step: 10)
        #expect(h.countdowns == 2)
        #expect(h.sent == ["chat"])
    }

    // MARK: Odd moments

    /// The folder is free, but the limits can't be read just then: the request goes on waiting.
    @Test func requestSurvivesAFailedReadWhenTheFolderIsFree() async throws {
        let delivery = FakeDesktopDelivery()
        let h = try DesktopHarness(desktop: delivery)
        try h.put(.init(id: "chat", stoppedAt: t0.addingTimeInterval(-60), updatedAt: t0.addingTimeInterval(-60)))
        try h.put(.init(id: "busy", stoppedAt: nil))
        try h.startTurn("busy")
        h.limits(open)
        await h.engine.tick()
        await h.engine.continueNow(threadId: "chat")
        h.account.scriptError(limitsMethod, code: -32000, message: "boom")
        try h.endTurn("busy", limit: false)
        await h.run(for: 60)
        #expect(delivery.enqueueCalls.value == 0)
        #expect(h.skips().isEmpty)
        #expect(h.desktop("chat")?.continueStatus == .waitingForFolder)
        h.limits(open)
        await step(h, 30)
        #expect(h.sent == ["chat"])
    }

    /// The folder stays in use for more than a day, which a weekly stop can last. The unconfirmed message is
    /// kept for that long, or its "Send again" would go out with another id (D24).
    @Test func sendAgainKeepsItsIdForAsLongAsItWaits() async throws {
        let (h, delivery) = try await harness(
            limits: limitsJSON(allowed: false, five: 10, weekly: 100, weeklyResets: t0.addingTimeInterval(4 * 86_400)))
        h.limits(open)
        await h.run(for: 60, step: 10)
        let id = try #require(delivery.added.value.first?.clientMessageId)
        delivery.queues.value = [:]
        await h.run(for: 300)
        try h.put(.init(id: "busy", stoppedAt: nil, updatedAt: h.clock.now))
        try h.startTurn("busy")
        await step(h, 10)
        #expect(h.desktop("chat")?.continueStatus == .unconfirmed)
        await h.engine.continueNow(threadId: "chat")
        for index in 0..<150 {
            h.clock.advance(by: 600)
            try h.startTurn("busy", turn: "b\(index)")
            await h.engine.tick()
        }
        try h.endTurn("busy", turn: "b149", limit: false)
        await step(h, 30)
        #expect(delivery.added.value.map(\.clientMessageId) == [id, id])
    }

    /// The tick and the quit ask for the same removal. The second answer, "no longer there", doesn't mean
    /// that ChatGPT took the message.
    @Test func quitWhileATickWithdraws() async throws {
        let (h, delivery) = try await harness()
        h.limits(closed)
        // Neither is answered before both have asked; the limit is only for a test that fails.
        let withdrawals = delivery.withdrawals
        delivery.duringWithdraw.value = {
            for _ in 0..<2000 where withdrawals.value.count < 2 { try? await Task.sleep(for: .milliseconds(5)) }
        }
        h.clock.advance(by: 40)
        let running = Task { await h.engine.tick() }
        while withdrawals.value.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        _ = await h.engine.prepareForTermination(timeout: .seconds(10))
        await running.value
        #expect(withdrawals.value.count == 2)
        #expect(try pending(h).withdrawnAt != nil && pending(h).leftQueueAt == nil)
    }

    // MARK: Cancel during "Continue now"

    /// A Terminal session and a chat, both on a stop, not guarded.
    private func manualHarness() async throws -> (DesktopHarness, FakeDesktopDelivery) {
        let delivery = FakeDesktopDelivery()
        let h = try DesktopHarness(desktop: delivery)
        try h.put(.init(id: "tui", originator: "codex-tui"))
        try h.put(.init(id: "chat", cwd: "/q"))
        h.env.tabs.value = [tab()]
        h.loaded(["tui"])
        h.limits(open)
        await h.engine.tick()
        return (h, delivery)
    }

    private func cancels(_ h: DesktopHarness) throws -> [String?] {
        try h.activity().filter { $0.kind == .continueCancelled }.map(\.detail)
    }

    private static let tooLate = "Too late to cancel: the continue was already sent."

    /// "Continue now", with `body` at the moment the limits are being read.
    private func continueNow(_ id: String, in h: DesktopHarness, whileReading body: () async throws -> Void) async throws {
        let reads = h.limitReads
        h.account.hold(limitsMethod)
        let sending = Task { await h.engine.continueNow(threadId: id) }
        try await waitUntil { h.limitReads > reads }
        try await body()
        h.account.release()
        await sending.value
    }

    /// Nothing has been sent yet, so the Cancel counts, wherever the request is: behind a tick that reads the
    /// limits, reading them itself, or at its last look before the send.
    @Test(arguments: ["tui", "chat"], ["row", "menu", "behind a tick", "last look"])
    func cancelDuringContinueNowSendsNothing(id: String, when: String) async throws {
        let (h, delivery) = try await manualHarness()
        let press = {
            // Pressed twice, logged once.
            for _ in 0..<2 { if when == "menu" { h.engine.cancelNextAction() } else { h.engine.cancelContinue(threadId: id) } }
        }
        switch when {
        case "behind a tick":
            let reads = h.limitReads
            h.account.hold(limitsMethod)
            h.clock.advance(by: 600)
            let ticking = Task { await h.engine.tick() }
            try await waitUntil { h.limitReads > reads }
            let sending = Task { await h.engine.continueNow(threadId: id) }
            try await Task.sleep(for: .milliseconds(20))
            press()
            h.account.release()
            await ticking.value
            await sending.value
        case "last look" where id == "chat":
            h.env.duringFolderCheck.value = press
            await h.engine.continueNow(threadId: id)
            h.env.duringFolderCheck.value = nil
        case "last look":
            let list = "thread/loaded/list"
            var lists = 0
            let count = { h.daemon.requests.filter { $0.method == list }.count }
            let sending = Task {
                try await continueNow(id, in: h) {
                    lists = count()
                    h.daemon.hold(list)
                }
            }
            try await waitUntil { lists > 0 && count() > lists }
            press()
            h.daemon.release()
            try await sending.value
        default:
            try await continueNow(id, in: h, whileReading: press)
        }
        #expect(h.writes.isEmpty && delivery.enqueueCalls.value == 0)
        #expect(h.skips(id).isEmpty)
        #expect(try cancels(h) == [nil])

        // Another press is another request, and the other session never noticed.
        await h.engine.continueNow(threadId: id)
        await h.engine.continueNow(threadId: id == "tui" ? "chat" : "tui")
        #expect(h.writes == ["turn/start"] && h.sent == ["chat"])
        #expect(try cancels(h) == [nil])
    }

    /// The owner cancels and goes on by hand: there is nothing more to say about the request.
    @Test func cancelledRequestEndsWithoutANote() async throws {
        let (h, _) = try await manualHarness()
        h.limits(closed)
        try await continueNow("tui", in: h) { h.engine.cancelContinue(threadId: "tui") }
        try h.startTurn("tui")
        try await continueNow("tui", in: h) { h.engine.cancelContinue(threadId: "tui") }
        #expect(h.skips("tui").isEmpty)
        #expect(try cancels(h) == [nil, nil])
    }

    /// One Cancel is for one session: the "Continue now" of the other one that waits at the same time is sent.
    @Test(arguments: ["tui", "chat"])
    func cancelDuringContinueNowLeavesTheOtherOne(cancelled: String) async throws {
        let (h, delivery) = try await manualHarness()
        var other: Task<Void, Never>?
        try await continueNow("tui", in: h) {
            other = Task { await h.engine.continueNow(threadId: "chat") }
            // It has asked by then, and waits for its turn.
            try await Task.sleep(for: .milliseconds(20))
            h.engine.cancelContinue(threadId: cancelled)
        }
        await other?.value
        #expect(h.writes == (cancelled == "tui" ? [] : ["turn/start"]))
        #expect(delivery.enqueueCalls.value == (cancelled == "chat" ? 0 : 1))
        #expect(try cancels(h) == [nil])
    }

    /// The countdown runs and the owner doesn't want to wait for it, then changes their mind: that ends both.
    @Test func cancelEndsTheCountdownAndContinueNow() async throws {
        let (h, delivery) = try await harness(countdown: 10)
        try await continueNow("chat", in: h) { h.engine.cancelContinue(threadId: "chat", turnId: "turn-1") }
        await h.run(for: 300, step: 10)
        #expect(delivery.enqueueCalls.value == 0)
        #expect(try cancels(h) == [nil])
        #expect(h.desktop("chat")?.continueStatus == .settled)
    }

    /// "Send again" for a message whose first try nobody confirmed. What is cancelled is the second one.
    @Test func cancelDuringSendAgain() async throws {
        let (h, delivery) = try await harness()
        delivery.queues.value = [:]
        await h.run(for: 300)
        #expect(h.desktop("chat")?.continueStatus == .unconfirmed)
        #expect(try pending(h).leftQueueAt != nil)
        try await continueNow("chat", in: h) { h.engine.cancelContinue(threadId: "chat") }
        #expect(h.sent == ["chat"])
        #expect(try cancels(h) == [nil])
    }

    /// Codex has the message, and the owner is just being told.
    @Test func cancelRightAfterTheSendIsTooLate() async throws {
        let (h, _) = try await manualHarness()
        h.env.duringNotify.value = { h.engine.cancelContinue(threadId: "tui") }
        await h.engine.continueNow(threadId: "tui")
        #expect(h.writes == ["turn/start"])
        #expect(try cancels(h) == [Self.tooLate])
    }

    /// The request waits for the folder on a stop that is over; the Cancel is about the chat's new one, too.
    @Test func cancelEndsTheWaitAndANewerStop() async throws {
        let (h, delivery) = try await harness(limits: closed)
        try h.put(.init(id: "busy", stoppedAt: nil))
        try h.startTurn("busy")
        h.limits(open)
        await h.engine.continueNow(threadId: "chat")
        #expect(h.desktop("chat")?.continueStatus == .waitingForFolder)
        h.clock.advance(by: 600)
        try h.put(.init(id: "chat", stoppedAt: h.clock.now, turn: "turn-2"))
        try h.startTurn("busy", turn: "b")
        let reads = h.limitReads
        h.account.hold(limitsMethod)
        let ticking = Task { await h.engine.tick() }
        try await waitUntil { h.limitReads > reads }
        h.engine.cancelContinue(threadId: "chat")
        h.account.release()
        await ticking.value
        try h.endTurn("busy", turn: "b", limit: false)
        await h.run(for: 300)
        #expect(try h.state().settledStops == ["chat": "turn-2"])
        #expect(try cancels(h) == [nil])
        #expect(delivery.enqueueCalls.value == 0)
    }

    /// The folder is free again and the request that waited for it is about to be sent.
    @Test func cancelWhenTheWaitForTheFolderEnds() async throws {
        let (h, delivery) = try await harness(limits: closed)
        try h.put(.init(id: "busy", stoppedAt: nil))
        try h.startTurn("busy")
        h.limits(open)
        await h.engine.continueNow(threadId: "chat")
        #expect(h.desktop("chat")?.continueStatus == .waitingForFolder)
        try h.endTurn("busy", limit: false)
        h.env.duringFolderCheck.value = { h.engine.cancelContinue(threadId: "chat") }
        await h.run(for: 300)
        #expect(delivery.enqueueCalls.value == 0)
        #expect(try cancels(h) == [nil])
    }

    // MARK: Cancel on an old notification

    private func press(_ note: EngineNote, _ h: DesktopHarness) throws {
        let target = try #require(NotificationTarget(note).flatMap { NotificationTarget(userInfo: $0.userInfo) })
        h.engine.cancelContinue(threadId: target.threadId, turnId: target.turnId)
    }

    private func countdownNotes(_ h: DesktopHarness) -> [EngineNote] {
        h.notes.filter { if case .continueCountdown = $0 { return true } else { return false } }
    }

    /// The countdown's notification stayed on the screen, the session went on and hit the limit again. Its
    /// Cancel is about the first stop; the one on the new notification is about the second.
    @Test(arguments: ["chat", "tui"], [false, true])
    func oldCancelLeavesALaterStopAlone(id: String, currentToo: Bool) async throws {
        let (h, delivery) = try await manualHarness()
        h.settings.value.countdownSeconds = 10
        if id == "chat" { h.engine.setDesktopGuarded(id, true) } else { h.engine.setGuarded(ref(), true) }
        await step(h, 10)
        let old = try #require(countdownNotes(h).last)
        h.limits(closed)
        await step(h, 10)
        // The owner went on by hand.
        try h.startTurn(id, turn: "turn-2")
        await step(h, 60)
        try press(old, h)
        try h.endTurn(id, turn: "turn-2", limit: true)
        await step(h, 30)
        // While it waits for the limit, and during its countdown.
        try press(old, h)
        h.limits(open)
        await step(h, 60)
        #expect(countdownNotes(h).count == 2)
        let shown = h.engine.nextAction
        try press(old, h)
        #expect(h.engine.nextAction == shown && shown != nil)
        #expect(try h.state().settledStops.isEmpty && cancels(h).isEmpty)
        if currentToo {
            try press(try #require(countdownNotes(h).last), h)
            #expect(try h.state().settledStops == [id: "turn-2"])
            #expect(try cancels(h) == [nil])
        }
        await step(h, 10)
        #expect(h.writes.count + delivery.enqueueCalls.value == (currentToo ? 0 : 1))
        // Nor does it take back the message of the later stop.
        try press(old, h)
        await step(h, 10)
        #expect(delivery.withdrawals.value.isEmpty)
        #expect(try cancels(h).count == (currentToo ? 1 : 0))
    }

    /// The session hit the limit again during the countdown, and the new one starts in the same tick. Its
    /// notification is on the screen before the tick is over; the first one's may still be pressed, too.
    @Test(arguments: ["chat", "tui"], ["new", "old", "menu"])
    func cancelAsTheNextCountdownStarts(id: String, pressed: String) async throws {
        let (h, delivery) = try await manualHarness()
        h.settings.value.countdownSeconds = 10
        if id == "chat" { h.engine.setDesktopGuarded(id, true) } else { h.engine.setGuarded(ref(), true) }
        await step(h, 10)
        let old = try #require(countdownNotes(h).last)
        h.clock.advance(by: 10)
        try h.put(.init(
            id: id, stoppedAt: h.clock.now, turn: "turn-2", cwd: id == "chat" ? "/q" : "/p",
            originator: id == "chat" ? "codex_work_desktop" : "codex-tui"))
        h.env.duringNotify.value = {
            guard case .continueCountdown(id, "turn-2", _) = h.notes.last, let new = h.notes.last else { return }
            if pressed == "menu" { h.engine.cancelNextAction() } else { try? press(pressed == "new" ? new : old, h) }
        }
        await h.engine.tick()
        h.env.duringNotify.value = nil
        #expect(countdownNotes(h).count == 2)
        #expect(try cancels(h) == (pressed == "old" ? [] : [nil]))
        #expect((h.engine.nextAction == nil) == (pressed != "old"))
        if pressed != "old" { #expect(try h.state().settledStops == [id: "turn-2"]) }
        await h.run(for: 60, step: 10)
        #expect(h.writes.count + delivery.enqueueCalls.value == (pressed == "old" ? 1 : 0))
        #expect(try cancels(h).count == (pressed == "old" ? 0 : 1))
    }

    /// Neither "Continue now" for the later stop nor its wait for the folder.
    @Test(arguments: [true, false])
    func oldCancelLeavesALaterRequestAlone(waitsForFolder: Bool) async throws {
        let (h, _) = try await harness([.init(id: "chat", turn: "turn-2")], limits: closed)
        h.engine.setDesktopGuarded("chat", false)
        let old = EngineNote.continueCountdown(threadId: "chat", turnId: "turn-1", seconds: 10)
        try h.put(.init(id: "busy", stoppedAt: nil, cwd: waitsForFolder ? "/p" : "/q"))
        try h.startTurn("busy")
        h.limits(open)
        try await continueNow("chat", in: h) { try press(old, h) }
        try press(old, h)
        try h.endTurn("busy", limit: false)
        await step(h, 30)
        #expect(h.sent == ["chat"])
        #expect(try cancels(h).isEmpty)
    }

    // MARK: Every Cancel is answered once

    /// The limit closed again and the message was to be taken back, but it had left the queue already.
    @Test func cancelAfterTheMessageLeftTheQueueIsTooLate() async throws {
        let (h, delivery) = try await harness()
        h.limits(closed)
        delivery.queues.value = [:]
        await step(h, 40)
        #expect(try pending(h).leftQueueAt != nil && pending(h).withdrawal == .limitClosed)
        h.engine.cancelContinue(threadId: "chat")
        h.engine.cancelContinue(threadId: "chat")
        #expect(try cancels(h) == [Self.tooLate])
        try h.startTurn("chat", clientId: delivery.added.value[0].clientMessageId)
        await step(h, 10)
        #expect(h.notes.contains(.continueSent(threadId: "chat")))
        #expect(try cancels(h) == [Self.tooLate])
    }

    /// A turn has started that must be ours, but its message isn't in the rollout yet. The countdown's
    /// notification is about exactly that stop.
    @Test func cancelWhileTheTurnStartsIsTooLate() async throws {
        let (h, delivery) = try await harness(countdown: 10)
        let note = try #require(countdownNotes(h).last)
        await step(h, 10)
        delivery.queues.value = [:]
        try h.startTurn("chat")
        await step(h, 5)
        try press(note, h)
        await step(h, 10)
        #expect(try cancels(h) == [Self.tooLate])
    }

    /// The Cancel comes while the queue is asked to give the message back.
    @Test(arguments: [true, false])
    func cancelDuringTheWithdrawalIsAnsweredOnce(isStillThere: Bool) async throws {
        let (h, delivery) = try await harness()
        h.limits(closed)
        if !isStillThere { delivery.queues.value = [:] }
        delivery.duringWithdraw.value = { @MainActor in
            h.engine.cancelContinue(threadId: "chat")
            h.engine.cancelContinue(threadId: "chat")
        }
        await step(h, 40)
        #expect(delivery.withdrawals.value.count == 1)
        h.limits(open)
        await h.run(for: 60, step: 10)
        #expect(try cancels(h) == [isStillThere ? nil : Self.tooLate])
        h.engine.cancelContinue(threadId: "chat")
        await h.run(for: 600)
        #expect(h.sent == ["chat"])
        #expect(try cancels(h).count == 1)
    }

    /// It is taken back for a reason of its own already: the owner's word is the one that is written down.
    @Test func cancelDuringAFinalWithdrawalIsAnswered() async throws {
        let (h, delivery) = try await harness()
        delivery.withdrawError.value = DesktopQueueError.outcomeUnknown("lost")
        await h.run(for: 130, step: 10)
        #expect(try pending(h).withdrawal == .notPickedUp)
        h.engine.cancelContinue(threadId: "chat")
        delivery.withdrawError.value = nil
        await h.run(for: 60, step: 10)
        #expect(try cancels(h) == [nil])
        #expect(h.skips().isEmpty)
        #expect(h.sent == ["chat"])
    }

    /// The answer to the add was lost and no queue has the message.
    @Test func cancelOfAMessageThatNeverArrivedIsAnswered() async throws {
        let (h, delivery) = try await harness(countdown: 10)
        delivery.lostAdd.value = .notAdded
        await step(h, 10)
        h.engine.cancelContinue(threadId: "chat")
        await h.run(for: 600)
        #expect(try cancels(h) == [nil])
        #expect(delivery.enqueueCalls.value == 1)
    }

    enum FailedAdd: String, CaseIterable {
        case busy, unsupported, appNotFound, quitting

        var error: Error {
            switch self {
            case .busy: return DesktopQueueError.busy(ownId: nil)
            case .unsupported: return DesktopQueueError.unsupported
            case .appNotFound: return DesktopQueueError.appNotFound
            case .quitting: return CancellationError()
            }
        }
    }

    /// The Cancel comes while the message is being added, and then nothing was added. That it was cancelled is
    /// all there is to say; without a Cancel the reason is told as ever.
    @Test(arguments: FailedAdd.allCases, [(manual: false, cancelled: true), (true, true), (false, false), (true, false)])
    func cancelDuringAFailedAddIsAnswered(add: FailedAdd, how: (manual: Bool, cancelled: Bool)) async throws {
        let (h, delivery) = try await harness(limits: closed)
        if how.manual { h.engine.setDesktopGuarded("chat", false) }
        h.limits(open)
        delivery.enqueueError.value = add.error
        if how.cancelled {
            delivery.duringEnqueue.value = { for _ in 0..<2 { h.engine.cancelContinue(threadId: "chat") } }
        }
        if how.manual { await h.engine.continueNow(threadId: "chat") } else { await step(h, 3600) }
        #expect(delivery.enqueueCalls.value == 1)
        let skipped = try h.activity().filter { $0.kind == .continueSkipped }.map(\.detail)
        let isUnsupported = add == .unsupported || add == .appNotFound
        #expect(h.engine.desktopQueueSupport == !isUnsupported)
        if how.cancelled {
            #expect(try cancels(h) == [nil])
            #expect(skipped.isEmpty && h.skips().isEmpty)
            #expect(h.desktop("chat")?.continueStatus == .settled)
            delivery.duringEnqueue.value = nil
            delivery.enqueueError.value = nil
            await h.run(for: 7200)
            #expect(delivery.enqueueCalls.value == 1)
            #expect(try cancels(h) == [nil])
        } else {
            #expect(try cancels(h).isEmpty)
            #expect(skipped == (add == .busy ? [Self.queueBusy] : isUnsupported ? [Self.unsupported] : []))
            #expect(h.skips() == (add == .busy ? [Self.queueBusy] : isUnsupported && how.manual ? [Self.unsupported] : []))
        }
    }

    @Test func cancelOfASentTerminalContinueIsTooLate() async throws {
        let (h, _) = try await manualHarness()
        await h.engine.continueNow(threadId: "tui")
        #expect(h.writes == ["turn/start"])
        h.engine.cancelContinue(threadId: "tui")
        h.engine.cancelContinue(threadId: "tui")
        #expect(try cancels(h) == [Self.tooLate])
    }

    // MARK: Nested project folders

    /// Two sessions in a folder and one inside it change the same files. A name that only starts alike is another folder.
    @Test(arguments: [("/p", "/p/sub", true), ("/p/sub/deep", "/p", true), ("/p/", "/p/sub/", true), ("/Users/x", "/Users/x/a", true),
                      ("/p", "/p2", false), ("/p2", "/p", false), ("/p/a", "/p/b", false), ("/p/sub", "/p/sub2", false)])
    func nestedFoldersAreShared(busy: String, chat: String, isShared: Bool) async throws {
        let (h, _) = try await harness([.init(id: "chat", cwd: chat)], limits: closed)
        try h.put(.init(id: "busy", stoppedAt: nil, cwd: busy, originator: "codex-tui"))
        try h.startTurn("busy")
        h.limits(open)
        await h.run(for: 60)
        #expect(h.sent == (isShared ? [] : ["chat"]))
        if isShared {
            await h.engine.continueNow(threadId: "chat")
            #expect(h.sent.isEmpty)
            #expect(h.desktop("chat")?.continueStatus == .waitingForFolder)
            try h.endTurn("busy", limit: false)
            await h.run(for: 60)
            #expect(h.sent == ["chat"])
        }
    }

    /// ChatGPT's chats without a project are in `/`. That is no folder they share with anyone, or with each other.
    @Test(arguments: [("/", "/p"), ("/p", "/"), ("//", "/p"), ("/p", "//"), ("/", "/"), ("", "/p"), ("/p", "")], ["codex-tui", "codex_work_desktop"])
    func chatWithoutAProjectSharesNothing(folders: (busy: String, chat: String), originator: String) async throws {
        let (h, _) = try await harness([.init(id: "chat", cwd: folders.chat)], limits: closed)
        try h.put(.init(id: "busy", stoppedAt: nil, cwd: folders.busy, originator: originator))
        try h.startTurn("busy")
        h.limits(open)
        await h.run(for: 60)
        #expect(h.sent == ["chat"])
        try h.pickUp("chat")
        await step(h, 10)
        try h.endTurn("chat", limit: true)
        // By hand neither.
        await step(h, 10)
        h.engine.setDesktopGuarded("chat", false)
        await h.engine.continueNow(threadId: "chat")
        #expect(h.sent == ["chat", "chat"])
    }

    /// The chat inside the Terminal session's folder gives way, and the Terminal session never waits for it.
    @Test func terminalInTheParentFolderGoesFirst() async throws {
        let delivery = FakeDesktopDelivery()
        let h = try DesktopHarness(settings: acceptedSettings { $0.countdownSeconds = 0 }, desktop: delivery)
        try h.put(.init(id: "tui", originator: "codex-tui"))
        // The later stop comes first, unless it has to give way.
        try h.put(.init(id: "chat", stoppedAt: t0.addingTimeInterval(5), cwd: "/p/sub", updatedAt: t0.addingTimeInterval(5)))
        h.env.tabs.value = [tab()]
        h.loaded(["tui"])
        h.engine.setGuarded(ref(), true)
        h.engine.setDesktopGuarded("chat", true)
        h.limits(open)
        await h.engine.tick()
        #expect(h.writes == ["turn/start"] && h.sent.isEmpty)
        try h.startTurn("tui", clientId: try pending(h).clientMessageId)
        await h.run(for: 60)
        #expect(h.sent.isEmpty)
        try h.endTurn("tui", limit: false)
        await h.run(for: 60)
        #expect(h.sent == ["chat"])
    }

    /// A message that can't be taken back could still start: its folder and what is inside stay reserved.
    @Test func stuckMessageHoldsNestedFolders() async throws {
        let (h, delivery) = try await harness([
            .init(id: "first"),
            .init(id: "inside", stoppedAt: t0.addingTimeInterval(-60), cwd: "/p/sub", updatedAt: t0.addingTimeInterval(-60)),
        ])
        delivery.withdrawError.value = DesktopQueueError.outcomeUnknown("lost")
        await h.run(for: 900)
        #expect(h.sent == ["first"])
        delivery.withdrawError.value = nil
        await h.run(for: 600)
        #expect(h.sent == ["first", "inside"])
    }

    // MARK: Several chats

    @Test func sameFolderChatsContinueOneAtATime() async throws {
        let (h, delivery) = try await harness([
            .init(id: "first", stoppedAt: t0),
            .init(id: "second", stoppedAt: t0.addingTimeInterval(-60), updatedAt: t0.addingTimeInterval(-60)),
            .init(id: "elsewhere", stoppedAt: t0.addingTimeInterval(-120), cwd: "/q", updatedAt: t0.addingTimeInterval(-120)),
        ])
        // One message in a queue at a time, whatever the folder.
        #expect(h.sent == ["first"])
        await step(h, 10)
        #expect(h.sent == ["first"])

        let reads = h.limitReads
        try h.pickUp("first")
        await step(h, 10)
        // The first one works in /p now, so only the chat in /q goes on, after another look at the gate.
        #expect(h.sent == ["first", "elsewhere"])
        #expect(h.limitReads > reads)
        try h.pickUp("elsewhere")
        await h.run(for: 600)
        #expect(h.sent == ["first", "elsewhere"])
        #expect(h.countdowns == 0)

        h.clock.advance(by: 10)
        try h.endTurn("first", limit: false)
        await h.engine.tick()
        #expect(h.sent == ["first", "elsewhere", "second"])
        #expect(Set(delivery.added.value.map(\.clientMessageId)).count == 3)
    }

    /// Killed in the middle of a turn, a chat doesn't hold up its folder forever; an interrupted one not at all.
    @Test func deadTurnFreesTheFolder() async throws {
        let (h, _) = try await harness([.init(id: "chat"), .init(id: "dead", stoppedAt: nil, updatedAt: t0.addingTimeInterval(-60))], limits: closed)
        h.clock.advance(by: 30)
        try h.startTurn("dead")
        h.limits(open)
        await h.run(for: 1500)
        #expect(h.sent.isEmpty)
        await h.run(for: 600)
        #expect(h.sent == ["chat"])
    }

    /// One countdown at a time over both hosts, and each gets its turn through its own delivery. In the same
    /// folder the Terminal session goes first and the chat waits until it is done.
    @Test(arguments: [true, false])
    func terminalAndDesktopTakeTurns(sameFolder: Bool) async throws {
        let delivery = FakeDesktopDelivery()
        let h = try DesktopHarness(desktop: delivery)
        try h.put(.init(id: "tui", originator: "codex-tui"))
        // The later stop comes first, unless it has to give way.
        let stop = t0.addingTimeInterval(sameFolder ? 5 : -60)
        try h.put(.init(id: "chat", stoppedAt: stop, cwd: sameFolder ? "/p" : "/q", updatedAt: stop))
        h.env.tabs.value = [tab()]
        h.loaded(["tui"])
        h.engine.setGuarded(ref(), true)
        h.engine.setDesktopGuarded("chat", true)
        h.limits(open)
        await h.engine.tick()
        #expect(h.notes.contains(.continueCountdown(threadId: "tui", turnId: "turn-1", seconds: 10)))
        #expect(h.countdowns == 1)
        await step(h, 10)
        #expect(h.writes == ["turn/start"])
        #expect(h.sent.isEmpty)
        if sameFolder {
            await h.run(for: 60)
            #expect(h.countdowns == 1)
            try h.startTurn("tui", clientId: try pending(h).clientMessageId)
            await h.run(for: 600)
            #expect(h.countdowns == 1)
            try h.endTurn("tui", limit: false)
            await step(h, 30)
        }
        #expect(h.countdowns == 2)
        await step(h, 10)
        #expect(h.sent == ["chat"])
        #expect(h.writes == ["turn/start"])
    }

    // MARK: Loop guard

    /// Three tries, whether ChatGPT took them or not; then the chat is left alone until the owner acts.
    @Test func loopGuardAppliesToDesktop() async throws {
        let (h, _) = try await harness()
        for round in 1...3 {
            #expect(h.sent.count == round)
            if round == 2 {
                // Not picked up: withdrawn, and it still counts.
                await h.run(for: 140, step: 10)
                #expect(h.skips() == [Self.notPickedUp])
                // Its stop stays settled, so another one is needed.
                try h.put(.init(id: "chat", stoppedAt: h.clock.now, turn: "turn-\(round)"))
            } else {
                try h.pickUp("chat", turn: "turn-\(round)")
                await step(h, 10)
                h.clock.advance(by: 100)
                try h.endTurn("chat", turn: "turn-\(round)", limit: true)
                await h.engine.tick()
                // The minimum gap holds.
                #expect(h.sent.count == round)
            }
            #expect(try h.state().loop["chat"]?.consecutive == round)
            await step(h, 20)
        }
        await h.run(for: 900)
        #expect(h.sent.count == 3)
        #expect(h.notes.filter { $0 == .loopStopped(threadId: "chat") }.count == 1)

        // The owner's own turn starts the count over.
        try h.startTurn("chat", turn: "owner")
        await step(h, 30)
        #expect(try h.state().loop["chat"]?.consecutive == 0)
        h.clock.advance(by: 100)
        try h.endTurn("chat", turn: "owner", limit: true)
        await h.run(for: 60)
        #expect(h.sent.count == 4)
    }

    /// One guarded session on a stop, in a Terminal tab or in ChatGPT, continued at once.
    private func loopHarness(_ id: String) async throws -> DesktopHarness {
        let h = try DesktopHarness(
            settings: acceptedSettings { $0.countdownSeconds = 0; $0.maxContinues = 10 }, desktop: FakeDesktopDelivery())
        try h.put(.init(id: id, originator: id == "tui" ? "codex-tui" : "codex_work_desktop"))
        if id == "tui" {
            h.env.tabs.value = [tab()]
            h.loaded(["tui"])
            h.engine.setGuarded(ref(), true)
        } else {
            h.engine.setDesktopGuarded(id, true)
        }
        h.limits(open)
        await h.engine.tick()
        return h
    }

    private func sends(_ h: DesktopHarness) -> Int { h.sent.count + h.writes.count }

    /// Codex starts the turn of the continue that was just sent.
    private func startContinue(_ id: String, turn: String, in h: DesktopHarness) throws {
        if id == "tui" { try h.startTurn(id, turn: turn, clientId: try pending(h).clientMessageId) } else { try h.pickUp(id, turn: turn) }
    }

    /// The turn writes more than the part of its rollout that is read, so neither its start nor the stop before
    /// it is seen any more. That is not a turn that finished.
    @Test(arguments: ["tui", "chat"])
    func longTurnDoesNotResetTheRunawayCounter(id: String) async throws {
        let h = try await loopHarness(id)
        try startContinue(id, turn: "turn-2", in: h)
        h.clock.advance(by: 5)
        try h.endTurn(id, turn: "turn-2", limit: true)
        await h.engine.tick()
        #expect(try h.state().loop[id]?.shortTurnsInARow == 1)
        await step(h, 125)
        #expect(sends(h) == 2)
        try startContinue(id, turn: "turn-3", in: h)
        await step(h, 10)
        for _ in 0..<3 {
            try h.writeOutput(id)
            await step(h, 30)
            #expect(try h.state().loop[id]?.consecutive == 2)
            #expect(try h.state().loop[id]?.shortTurnsInARow == 1)
        }
        // Nor does a relaunch, which knows only what is saved.
        h.relaunch()
        await h.engine.tick()
        #expect(try h.state().loop[id]?.consecutive == 2)

        try h.endTurn(id, turn: "turn-3", limit: false)
        await step(h, 30)
        #expect(try h.state().loop[id]?.consecutive == 0)
        #expect(try h.state().loop[id]?.shortTurnsInARow == 0)
        #expect(sends(h) == 2)
    }

    /// Turns that write a lot and still end within a minute are a loop as well.
    @Test(arguments: ["tui", "chat"], [0, 700_000])
    func runawayBrakeHoldsWithHugeOutput(id: String, output: Int) async throws {
        let h = try await loopHarness(id)
        for round in 1...3 {
            #expect(sends(h) == round)
            try startContinue(id, turn: "turn-\(round + 1)", in: h)
            await step(h, 5)
            if output > 0 { try h.writeOutput(id, bytes: output) }
            await step(h, 5)
            try h.endTurn(id, turn: "turn-\(round + 1)", limit: true)
            await h.engine.tick()
            #expect(try h.state().loop[id] == LoopRecord(
                consecutive: round, lastSentAt: h.clock.now.addingTimeInterval(-10), shortTurnsInARow: round))
            await step(h, 125)
        }
        await h.run(for: 900)
        #expect(sends(h) == 3)
        #expect(h.notes.filter { $0 == .runawayStopped(threadId: id) }.count == 1)
    }

    /// A long turn that ends on the limit is continued, and isn't a short one.
    @Test(arguments: ["tui", "chat"])
    func longTurnThatHitsTheLimitIsContinued(id: String) async throws {
        let h = try await loopHarness(id)
        try startContinue(id, turn: "turn-2", in: h)
        await step(h, 10)
        for _ in 0..<4 {
            try h.writeOutput(id)
            await step(h, 30)
        }
        try h.endTurn(id, turn: "turn-2", limit: true)
        await step(h, 30)
        #expect(sends(h) == 2)
        #expect(try h.state().loop[id]?.consecutive == 2)
        #expect(try h.state().loop[id]?.shortTurnsInARow == 0)
    }

    /// So much output before the first look that our message isn't seen either. The turn may still be ours, so it
    /// is not taken for the owner's, however long it stays unconfirmed.
    @Test(arguments: ["tui", "chat"])
    func unconfirmedLongTurnKeepsTheCount(id: String) async throws {
        let h = try await loopHarness(id)
        try startContinue(id, turn: "turn-2", in: h)
        for _ in 0..<20 {
            try h.writeOutput(id)
            await step(h, 30)
            #expect(try h.state().loop[id]?.consecutive == 1)
        }
        try h.endTurn(id, turn: "turn-2", limit: true)
        await h.run(for: 300)
        #expect(sends(h) == 2)
        #expect(try h.state().loop[id]?.consecutive == 2)
    }

    /// The owner goes on after a stop, and by the next look the turn has written so much that only its output
    /// is seen. Nothing of ours is on its way, so it is the owner's.
    @Test(arguments: ["tui", "chat"])
    func ownersLongTurnStartsTheCountOver(id: String) async throws {
        let h = try await loopHarness(id)
        try startContinue(id, turn: "turn-2", in: h)
        h.clock.advance(by: 5)
        try h.endTurn(id, turn: "turn-2", limit: true)
        await h.engine.tick()
        #expect(try h.state().loop[id]?.consecutive == 1)
        try h.startTurn(id, turn: "owner")
        try h.writeOutput(id)
        await step(h, 30)
        #expect(try h.state().loop[id]?.consecutive == 0)
        #expect(sends(h) == 1)
    }

    @Test func runawayBrakeAppliesToDesktop() async throws {
        let (h, _) = try await harness { $0.maxContinues = 10 }
        for round in 1...3 {
            #expect(h.sent.count == round)
            try h.pickUp("chat", turn: "turn-\(round)")
            h.clock.advance(by: 5)
            try h.endTurn("chat", turn: "turn-\(round)", limit: true)
            await h.engine.tick()
            await step(h, 125)
        }
        await h.run(for: 600)
        #expect(h.sent.count == 3)
        #expect(h.notes.contains(.runawayStopped(threadId: "chat")))
    }

    // MARK: By hand

    @Test func continueNowOnUnguardedDesktopStillNeedsGate() async throws {
        let delivery = FakeDesktopDelivery()
        let h = try DesktopHarness(desktop: delivery)
        try h.put(.init(id: "chat"))
        h.limits(closed)
        await h.engine.tick()
        await h.engine.continueNow(threadId: "chat")
        #expect(h.skips() == ["Codex still reports the limit as reached."])

        // A failed read doesn't count as the open gate from before.
        h.limits(open)
        await h.engine.tick()
        await step(h, 400)
        #expect(h.engine.snapshot?.ordinaryUsageAllowed == true)
        h.account.scriptError(limitsMethod, code: -32000, message: "boom")
        await h.engine.continueNow(threadId: "chat")
        h.limits(open)
        h.env.app.value = .notRunning
        await h.engine.continueNow(threadId: "chat")
        #expect(h.skips().last == "ChatGPT is closed")
        #expect(delivery.enqueueCalls.value == 0)

        // Neither the tick, the countdown nor a pause is needed.
        h.env.app.value = .running
        h.engine.pause(true)
        await h.engine.continueNow(threadId: "chat")
        #expect(h.sent == ["chat"])
        #expect(h.countdowns == 0)
        #expect(h.desktop("chat")?.continueStatus == .queued)
        await h.engine.continueNow(threadId: "chat")
        #expect(h.sent == ["chat"])
        #expect(h.skips().last == "The last continue is still being confirmed.")
        // From there it is followed like any other.
        await h.run(for: 140, step: 10)
        #expect(h.env.woken.value == ["chat"])
        #expect(h.skips().last == Self.notPickedUp)
        #expect(h.writes.isEmpty)
    }

    @Test func continueNowTellsWhyItCannot() async throws {
        let (h, delivery) = try await harness(limits: closed)
        h.engine.setDesktopGuarded("chat", false)
        h.limits(open)
        delivery.enqueueError.value = DesktopQueueError.unsupported
        await h.engine.continueNow(threadId: "chat")
        #expect(h.skips() == [Self.unsupported])
        #expect(h.engine.desktopQueueSupport == false)
        #expect(try h.state().pendingDeliveries.isEmpty)
        // Not held against the chat: a later try works.
        delivery.enqueueError.value = nil
        await h.engine.continueNow(threadId: "chat")
        #expect(h.sent == ["chat"])
        #expect(h.engine.desktopQueueSupport == true)
    }
}
