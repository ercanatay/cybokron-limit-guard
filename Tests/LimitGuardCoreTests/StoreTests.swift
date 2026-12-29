import Foundation
import Testing
@testable import LimitGuardCore

@Suite("Store")
struct StoreTests {
    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lg-store-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func settingsIgnoreTheRetiredPermissionMissingToggle() throws {
        let url = try tempDir().appendingPathComponent("settings.json")
        try Data(#"{"schemaVersion":1,"notify":{"permissionMissing":false,"readOnly":false}}"#.utf8).write(to: url)
        let s = try #require(try JSONStore<Settings>(url: url, schemaVersion: 1).load())
        #expect(!s.notify.readOnly && s.notify.limitReached)
    }

    @Test func roundTripsSettingsWithDefaults() throws {
        let dir = try tempDir()
        let url = dir.appendingPathComponent("nested/settings.json")
        let store = JSONStore<Settings>(url: url, schemaVersion: 1)
        #expect(try store.load() == nil)

        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"schemaVersion":1}"#.utf8).write(to: url)
        let s = try #require(try store.load())
        #expect(s == Settings())
        #expect(s.autoContinue && s.countdownSeconds == 10 && s.maxContinues == 3 && s.minGapSeconds == 120)
        #expect(!s.autoSpendEnabled && s.autoSpendThreshold == 97)
        #expect(s.expiryReminders && s.keepAwake && s.showPercentInMenuBar && s.launchAtLogin)
        #expect(!s.guardNewTabsAutomatically)
        #expect(s.noticeAcceptedVersion == nil && s.noticeAcceptedAt == nil && s.codexPathOverride == nil)
        #expect(s.language == .system)
        #expect(s.continueTexts == ["tr": "devam et", "en": "continue"] && s.fallbackText == "continue")
        #expect(s.notify == NotificationToggles())
        #expect(s.notify.limitReached && s.notify.readOnly)

        var changed = s
        changed.countdownSeconds = 25
        changed.language = .turkish
        changed.noticeAcceptedVersion = 1
        changed.noticeAcceptedAt = Date(timeIntervalSince1970: 1_700_000_000)
        changed.notify.resetUsed = false
        try store.save(changed)
        #expect(try store.load() == changed)
        let raw = try String(contentsOf: url, encoding: .utf8)
        #expect(raw.contains(#""schemaVersion" : 1"#))
    }

    @Test func partialAndUnknownValuesDecode() throws {
        let dir = try tempDir()
        let url = dir.appendingPathComponent("settings.json")
        try Data(#"{"schemaVersion":1,"countdownSeconds":30,"language":"klingon","notify":{"resetUsed":false},"future":1}"#.utf8).write(to: url)
        let s = try #require(try JSONStore<Settings>(url: url, schemaVersion: 1).load())
        #expect(s.countdownSeconds == 30 && s.language == .system && !s.notify.resetUsed && s.notify.limitReached)
    }

    @Test func newerSchemaThrows() throws {
        let url = try tempDir().appendingPathComponent("settings.json")
        try Data(#"{"schemaVersion":2}"#.utf8).write(to: url)
        #expect(throws: StoreError.newerSchema(found: 2)) {
            try JSONStore<Settings>(url: url, schemaVersion: 1).load()
        }
    }

    @Test func appStateRoundTripsAndDefaults() throws {
        let url = try tempDir().appendingPathComponent("state.json")
        let store = JSONStore<AppState>(url: url, schemaVersion: 1)
        try Data(#"{"schemaVersion":1}"#.utf8).write(to: url)
        #expect(try store.load() == AppState())
        #expect(try store.load()?.paused == false)

        var state = AppState()
        state.loop["t1"] = LoopRecord(consecutive: 2, lastSentAt: Date(timeIntervalSince1970: 1_700_000_000), shortTurnsInARow: 1)
        state.autoSpend = AutoSpendMarker(accountId: "acct", spentAt: Date(timeIntervalSince1970: 1_700_100_000))
        let ref = TabRef(windowId: 3, tabIndex: 1, tty: "/dev/ttys004")
        state.guardedTabs = [GuardedTab(ref: ref, addedAt: Date(timeIntervalSince1970: 1_700_000_100))]
        state.scheduled = ScheduledContinue(threadId: "t1", text: "continue", fireAt: Date(timeIntervalSince1970: 1_700_000_200))
        state.pendingDeliveries = [PendingDelivery(threadId: "t1", clientMessageId: UUID(), text: "continue", sentAt: Date(timeIntervalSince1970: 1_700_000_300))]
        state.expiryNotified = ["credit-1"]
        state.paused = true
        state.stops["t1"] = StopInfo(turnId: "u1", isWeekly: true, resetsAt: Date(timeIntervalSince1970: 1_700_200_000))
        try store.save(state)
        #expect(try store.load() == state)
    }

    @Test func activityKeeps100() throws {
        let log = ActivityLog(url: try tempDir().appendingPathComponent("activity.json"))
        for i in 0..<130 {
            try log.append(ActivityEntry(date: Date(timeIntervalSince1970: 1_700_000_000 + Double(i)), kind: .continueSent, detail: "\(i)"))
        }
        let all = try log.entries()
        #expect(all.count == 100)
        #expect(all.first?.detail == "30" && all.last?.detail == "129")
        try log.clear()
        #expect(try log.entries().isEmpty)
    }

    @Test func unknownActivityKindDecodesAsError() throws {
        let url = try tempDir().appendingPathComponent("activity.json")
        try Data(#"{"schemaVersion":1,"entries":[{"date":"2026-10-29T10:00:00Z","kind":"somethingNew"}]}"#.utf8).write(to: url)
        let entries = try ActivityLog(url: url).entries()
        #expect(entries.count == 1 && entries[0].kind == .error)
    }

    @Test func usageHistoryThrottlesPerMinuteAndPrunes30Days() throws {
        let history = UsageHistory(url: try tempDir().appendingPathComponent("usage-history.json"))
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        #expect(try history.append(sample: UsageSample(date: t0, fiveHour: 10, weekly: 20)))
        #expect(try !history.append(sample: UsageSample(date: t0.addingTimeInterval(30), fiveHour: 11, weekly: 21)))
        #expect(try history.append(sample: UsageSample(date: t0.addingTimeInterval(60), fiveHour: 12, weekly: 22)))
        #expect(try history.samples().count == 2)
        let later = t0.addingTimeInterval(31 * 24 * 3600)
        #expect(try history.append(sample: UsageSample(date: later, fiveHour: nil, weekly: 30)))
        let kept = try history.samples()
        #expect(kept.count == 1 && kept[0].date == later && kept[0].fiveHour == nil)
    }

    @Test func preDowngradeCopiesEveryJSON() throws {
        let dir = try tempDir()
        try Data("{\"a\":1}".utf8).write(to: dir.appendingPathComponent("settings.json"))
        try Data("{\"b\":2}".utf8).write(to: dir.appendingPathComponent("state.json"))
        try Data("x".utf8).write(to: dir.appendingPathComponent("notes.txt"))
        try makePreDowngradeCopies(in: dir, timestamp: "20261029-1000")
        let names = Set(try FileManager.default.contentsOfDirectory(atPath: dir.path))
        #expect(names.contains("settings.pre-downgrade-20261029-1000.json"))
        #expect(names.contains("state.pre-downgrade-20261029-1000.json"))
        #expect(!names.contains("notes.pre-downgrade-20261029-1000.json"))
        #expect(try Data(contentsOf: dir.appendingPathComponent("state.pre-downgrade-20261029-1000.json")) == Data("{\"b\":2}".utf8))
        // Running again must not copy the copies or fail.
        try makePreDowngradeCopies(in: dir, timestamp: "20261029-1000")
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).count == 5)
    }
}

@Suite("Notice")
struct NoticeTests {
    @Test func noticeShownWhenNeverAccepted() {
        #expect(Notice.mustShow(settings: Settings()))
    }

    @Test func noticeShownAgainOnVersionBump() {
        var s = Settings()
        s.noticeAcceptedVersion = Notice.currentVersion - 1
        #expect(Notice.mustShow(settings: s))
    }

    @Test func noticeHiddenWhenCurrent() {
        var s = Settings()
        s.noticeAcceptedVersion = Notice.currentVersion
        #expect(!Notice.mustShow(settings: s))
    }
}

@Suite("SettingsRecovery")
struct SettingsRecoveryTests {
    private let now = Date(timeIntervalSince1970: 1_790_000_000)

    private func store() throws -> (TemporaryDirectory, JSONStore<Settings>) {
        let dir = try TemporaryDirectory()
        return (dir, JSONStore<Settings>(url: dir.url.appending(path: "settings.json"), schemaVersion: 1))
    }

    @Test func statusTellsUsableNewerAndUnreadableApart() throws {
        let (dir, store) = try store()
        defer { dir.remove() }
        #expect(SettingsRecovery.status(of: store) == .usable)
        try store.save(Settings())
        #expect(SettingsRecovery.status(of: store) == .usable)
        try Data(#"{"schemaVersion":2}"#.utf8).write(to: store.url)
        #expect(SettingsRecovery.status(of: store) == .newerSchema)
        try Data("{not json".utf8).write(to: store.url)
        #expect(SettingsRecovery.status(of: store) == .unreadable)
        try Data(#"{"schemaVersion":1,"countdownSeconds":"ten"}"#.utf8).write(to: store.url)
        #expect(SettingsRecovery.status(of: store) == .unreadable)
    }

    @Test func resetKeepsTheBrokenFileAndWritesDefaults() throws {
        let (dir, store) = try store()
        defer { dir.remove() }
        let broken = Data("{not json".utf8)
        try broken.write(to: store.url)
        let backup = try SettingsRecovery.resetUnreadable(store: store, now: now)
        #expect(backup.lastPathComponent.hasPrefix("settings.corrupt-"))
        #expect(backup.pathExtension == "json")
        #expect(!backup.lastPathComponent.contains(":"))
        #expect(try Data(contentsOf: backup) == broken)
        #expect(try store.load() == Settings())

        // A second reset in the same second gets its own backup name.
        try broken.write(to: store.url)
        let second = try SettingsRecovery.resetUnreadable(store: store, now: now)
        #expect(second != backup)
        #expect(FileManager.default.fileExists(atPath: backup.path))
    }

    @Test func resetLeavesUsableAndNewerFilesAlone() throws {
        let (dir, store) = try store()
        defer { dir.remove() }
        var settings = Settings()
        settings.countdownSeconds = 30
        try store.save(settings)
        #expect(throws: SettingsRecoveryError.notUnreadable(.usable)) {
            try SettingsRecovery.resetUnreadable(store: store, now: now)
        }
        #expect(try store.load()?.countdownSeconds == 30)
        let newer = Data(#"{"schemaVersion":2}"#.utf8)
        try newer.write(to: store.url)
        #expect(throws: SettingsRecoveryError.notUnreadable(.newerSchema)) {
            try SettingsRecovery.resetUnreadable(store: store, now: now)
        }
        #expect(try Data(contentsOf: store.url) == newer)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.url.path) == ["settings.json"])
    }
}

@Suite("Desktop state and settings")
struct DesktopStoreTests {
    private let date = Date(timeIntervalSince1970: 1_700_000_000)

    private func withStore<Value: Codable>(
        _ type: Value.Type, json: String? = nil, _ body: (JSONStore<Value>) throws -> Void
    ) throws {
        let dir = try TemporaryDirectory()
        defer { dir.remove() }
        let store = JSONStore<Value>(url: dir.url.appending(path: "file.json"), schemaVersion: 1)
        if let json { try Data(json.utf8).write(to: store.url) }
        try body(store)
    }

    @Test func stateFromV011DecodesWithoutDesktopFields() throws {
        let json = """
        {"schemaVersion":1,"paused":true,"expiryNotified":["credit-1"],
         "loop":{"t1":{"consecutive":2,"shortTurnsInARow":0}},
         "guardedTabs":[{"addedAt":"2026-10-29T10:00:00Z","ref":{"tabIndex":1,"tty":"/dev/ttys004","windowId":3}}],
         "untickedTabs":[],"pendingDeliveries":[],"stops":{},"settledStops":{"t1":"u1"}}
        """
        try withStore(AppState.self, json: json) { store in
            let state = try #require(try store.load())
            #expect(state.guardedDesktopThreads.isEmpty && state.untickedDesktopThreads.isEmpty)
            #expect(state.paused && state.loop["t1"]?.consecutive == 2)
            #expect(state.guardedTabs.count == 1 && state.settledStops == ["t1": "u1"])
        }
    }

    @Test func desktopGuardsSurviveRoundTrip() throws {
        try withStore(AppState.self) { store in
            var state = AppState()
            state.guardedDesktopThreads = [GuardedDesktopThread(threadId: "d1", addedAt: date)]
            state.untickedDesktopThreads = ["d2", "d3"]
            try store.save(state)
            #expect(try store.load() == state)
        }
    }

    /// A queued desktop message survives a relaunch with all that is known about it; one from an older
    /// version is a Terminal one.
    @Test func pendingDesktopDeliverySurvivesRoundTrip() throws {
        try withStore(AppState.self) { store in
            var state = AppState()
            var pending = PendingDelivery(threadId: "d1", clientMessageId: UUID(), text: "go", sentAt: date, host: .desktop)
            pending.queuedSubmissionId = "item"
            pending.wokenAt = date.addingTimeInterval(20)
            pending.withdrawal = .paused
            pending.isManual = true
            pending.withdrawnAt = date.addingTimeInterval(30)
            pending.leftQueueAt = date.addingTimeInterval(40)
            state.pendingDeliveries = [pending]
            state.desktopClosedNotified = ["d1": "u1"]
            state.desktopAwaited = ["d1": "u1"]
            try store.save(state)
            #expect(try store.load() == state)
        }
        let old = #"{"schemaVersion":1,"pendingDeliveries":[{"threadId":"t1","clientMessageId":"019B6A52-3C1E-7D40-9F2A-5B8C7E61D034","text":"go","sentAt":"2026-12-29T10:00:00Z"}]}"#
        try withStore(AppState.self, json: old) { store in
            let pending = try #require(try store.load()?.pendingDeliveries.first)
            #expect(pending.isManual == nil)
            #expect(pending.host == nil && !pending.isDesktop && !pending.mayBeQueued)
        }
    }

    /// A reason from a newer version must not make the state file unusable.
    @Test func unknownWithdrawReasonStillLoads() throws {
        let json = #"{"schemaVersion":1,"pendingDeliveries":[{"threadId":"d1","clientMessageId":"019B6A52-3C1E-7D40-9F2A-5B8C7E61D034","text":"go","sentAt":"2026-12-29T10:00:00Z","host":"desktop","withdrawal":"future"}]}"#
        try withStore(AppState.self, json: json) { store in
            let state = try #require(try store.load())
            #expect(state.pendingDeliveries.first?.withdrawal == .notPickedUp)
        }
    }

    /// Nor a host from a newer version: the message then counts as a Terminal one, which is never queued.
    @Test func unknownHostStillLoads() throws {
        let json = #"{"schemaVersion":1,"paused":true,"pendingDeliveries":[{"threadId":"d1","clientMessageId":"019B6A52-3C1E-7D40-9F2A-5B8C7E61D034","text":"go","sentAt":"2026-12-29T10:00:00Z","host":"iterm"}]}"#
        try withStore(AppState.self, json: json) { store in
            let state = try #require(try store.load())
            #expect(state.paused)
            #expect(state.pendingDeliveries.map(\.host) == [.terminal])
        }
    }

    @Test func newChatGuardingIsOffByDefault() throws {
        try withStore(Settings.self, json: #"{"schemaVersion":1,"guardNewTabsAutomatically":true}"#) { store in
            for settings in [Settings(), try #require(try store.load())] {
                #expect(!settings.guardNewDesktopThreadsAutomatically)
                #expect(settings.guardNewDesktopThreadsSince == nil)
                #expect(settings.desktopMode == Settings.defaultDesktopMode)
                #expect(settings.desktopMode == .automatic)
            }
        }
    }

    @Test(arguments: [#""sometimes""#, #""""#, "5", "true", "null", "{}", "[]"])
    func unknownDesktopModeDecodesToOff(value: String) throws {
        let json = #"{"schemaVersion":1,"countdownSeconds":30,"desktopMode":\#(value)}"#
        try withStore(Settings.self, json: json) { store in
            let settings = try #require(try store.load())
            #expect(settings.desktopMode == .off)
            #expect(settings.countdownSeconds == 30)
        }
    }

    @Test(arguments: DesktopContinueMode.allCases)
    func desktopSettingsSurviveRoundTrip(mode: DesktopContinueMode) throws {
        try withStore(Settings.self) { store in
            var settings = Settings()
            settings.desktopMode = mode
            settings.guardNewDesktopThreadsAutomatically = true
            settings.guardNewDesktopThreadsSince = date
            try store.save(settings)
            #expect(try store.load() == settings)
        }
    }

    @Test func unknownExtraKeysAreIgnored() throws {
        let settings = #"{"schemaVersion":1,"desktopMode":"automatic","desktopFuture":{"a":1}}"#
        try withStore(Settings.self, json: settings) { store in
            let loaded = try #require(try store.load())
            #expect(loaded.desktopMode == .automatic)
        }
        let state = #"{"schemaVersion":1,"guardedDesktopThreads":[{"threadId":"d1","addedAt":"2026-12-29T10:00:00Z","future":1}],"desktopFuture":1}"#
        try withStore(AppState.self, json: state) { store in
            let loaded = try #require(try store.load())
            #expect(loaded.guardedDesktopThreads.map(\.threadId) == ["d1"])
        }
    }

    @Test func startDateIsDroppedWhileNewChatGuardingIsOff() {
        var settings = Settings()
        settings.guardNewDesktopThreadsSince = date
        #expect(settings.clamped().guardNewDesktopThreadsSince == nil)
        settings.guardNewDesktopThreadsAutomatically = true
        #expect(settings.clamped().guardNewDesktopThreadsSince == date)
    }
}
