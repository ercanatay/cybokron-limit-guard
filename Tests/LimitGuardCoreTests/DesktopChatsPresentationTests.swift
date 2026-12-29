import Foundation
import Testing
@testable import LimitGuardCore

/// The ChatGPT desktop chats in the popover and the All Chats window.
@Suite("Desktop chats presentation")
struct DesktopChatsPresentationTests {
    private typealias P = DesktopChatsPresentation
    private let now = Date(timeIntervalSince1970: 1_793_300_000)

    private func thread(
        _ id: String, name: String = "Chat", cwd: String? = "/work/app", guarded: Bool = false,
        _ status: EngineDesktopThread.Status = .idle, _ continueStatus: ContinueStatus? = nil
    ) -> EngineDesktopThread {
        EngineDesktopThread(
            threadId: id, name: name, cwd: cwd, lastActivityAt: now, isGuarded: guarded, status: status,
            continueStatus: continueStatus)
    }

    // MARK: - Rows

    @Test func desktopRowStates() {
        let rows = P.rows(threads: [
            thread("a", guarded: true, .waiting), thread("b", .waiting), thread("c", guarded: true), thread("d"),
            thread("e", guarded: true, .unknown), thread("f", .unknown),
        ])
        #expect(rows.map(\.state) == [.waitingGuarded, .waitingNotGuarded, .idle, .idle, .manualOnly, .manualOnly])
        #expect(rows.map(\.isGuarded) == [true, false, true, false, true, false])
        #expect(rows.map(\.id) == ["a", "b", "c", "d", "e", "f"])
    }

    /// Where the continue stands counts before the tick, except that an unticked chat is never "settled".
    @Test func rowStatesFollowTheContinue() {
        let statuses: [ContinueStatus] = [.queued, .waitingForFolder, .confirming, .unconfirmed, .settled]
        #expect(P.rows(threads: statuses.map { thread("a", guarded: true, .waiting, $0) }).map(\.state)
            == [.queued, .waitingForFolder, .confirming, .unconfirmed, .settled])
        #expect(P.rows(threads: statuses.map { thread("a", .waiting, $0) }).map(\.state)
            == [.queued, .waitingForFolder, .confirming, .unconfirmed, .waitingNotGuarded])
        // Once the chat goes on, the row says nothing about it.
        #expect(P.rows(threads: [thread("a", guarded: true, .idle, .confirming)]).map(\.state) == [.idle])
    }

    @Test func folderIsShortenedOrMissing() {
        let rows = P.rows(threads: [
            thread("home", cwd: NSHomeDirectory() + "/Projects/shop"), thread("other", cwd: "/work/app"),
            thread("none", cwd: nil), thread("root", cwd: "/"),
        ])
        #expect(rows.map(\.folder) == ["~/Projects/shop", "/work/app", nil, nil])
    }

    @Test func longNamesAreOneShortLine() {
        let rows = P.rows(threads: [
            thread("long", name: String(repeating: "ş", count: 90)), thread("lines", name: "one\ntwo"),
            thread("exact", name: String(repeating: "a", count: 60)),
        ])
        #expect(rows.map(\.name) == [String(repeating: "ş", count: 59) + "…", "one two", String(repeating: "a", count: 60)])
    }

    // MARK: - Popover

    @Test func popoverShowsGuardedWaitingAndRecentOnly() {
        let recent = (1...5).map { thread("recent-\($0)") }
        let older = [
            thread("old"), thread("old-waiting", .waiting), thread("old-unknown", .unknown),
            thread("old-guarded", guarded: true), thread("old-guarded-unknown", guarded: true, .unknown),
        ]
        #expect(P.popoverRows(threads: recent + older).map(\.id)
            == recent.map(\.threadId) + ["old-waiting", "old-guarded", "old-guarded-unknown"])
        #expect(P.popoverRows(threads: []).isEmpty)
    }

    @Test func offModeHidesSection() {
        #expect(!P.isVisible(mode: .off, watchesDesktop: true))
        #expect(!P.isVisible(mode: .notifyOnly, watchesDesktop: false))
        #expect(!P.isVisible(mode: .automatic, watchesDesktop: false))
        #expect(P.isVisible(mode: .notifyOnly, watchesDesktop: true))
        #expect(P.isVisible(mode: .automatic, watchesDesktop: true))
    }

    // MARK: - Notes

    private func note(
        _ state: DesktopChatRow.State = .waitingGuarded, _ mode: DesktopContinueMode = .automatic, back: Bool = false,
        supported: Bool? = true, running: Bool = true, paused: Bool = false, autoContinue: Bool = true
    ) -> P.Note {
        P.note(
            state: state, mode: mode, isSupported: supported, limitIsBack: back, appIsRunning: running, paused: paused,
            autoContinue: autoContinue)
    }

    @Test func automaticNoteSaysWhatHoldsTheContinue() {
        #expect(note() == .continuesAutomatically)
        #expect(note(back: true) == .continuesAutomatically)
        #expect(note(back: true, supported: nil) == .continuesAutomatically)
        #expect(note(back: true, running: false) == .appClosed)
        #expect(note(running: false) == .appClosed)
        #expect(note(running: false, paused: true) == .pausedResumeContinues)
        #expect(note(paused: true, autoContinue: false) == .autoContinueOff)
    }

    /// Nothing is sent in this mode, so a pause or a closed ChatGPT changes nothing.
    @Test func notifyOnlyNoteNeverPromisesAContinue() {
        #expect(note(.waitingGuarded, .notifyOnly) == .notifyOnly)
        #expect(note(.waitingGuarded, .notifyOnly, running: false, paused: true, autoContinue: false) == .notifyOnly)
    }

    /// Nothing is sent in "notify only" or by a ChatGPT without a queue, so no row promises a continue.
    @Test(arguments: [(DesktopContinueMode.notifyOnly, true), (.automatic, false)])
    func withoutDeliveryTheOwnerContinuesByHand(mode: DesktopContinueMode, supported: Bool) {
        #expect(note(.waitingGuarded, mode, supported: supported) == .notifyOnly)
        #expect(note(.waitingGuarded, mode, back: true, supported: supported) == .manualOnly)
        for state in [DesktopChatRow.State.waitingGuarded, .waitingNotGuarded, .settled, .unconfirmed] {
            #expect(P.action(state: state, mode: mode, isSupported: supported, limitIsBack: true) == nil)
        }
        // What is still in the queue can be taken back all the same.
        for state in [DesktopChatRow.State.queued, .waitingForFolder] {
            #expect(P.action(state: state, mode: mode, isSupported: supported, limitIsBack: true) == .cancel)
        }
    }

    @Test func buttonFollowsTheState() {
        func action(_ state: DesktopChatRow.State, back: Bool = true) -> P.Action? {
            P.action(state: state, mode: .automatic, isSupported: nil, limitIsBack: back)
        }
        #expect(action(.waitingNotGuarded) == .continueNow)
        #expect(action(.settled) == .continueNow)
        #expect(action(.waitingGuarded) == .continueNow)
        #expect(action(.waitingGuarded, back: false) == nil)
        #expect(action(.unconfirmed) == .sendAgain)
        for state in [DesktopChatRow.State.idle, .confirming, .manualOnly] { #expect(action(state) == nil) }
    }

    @Test func continueNotesAreTheSameInEveryMode() {
        for mode in [DesktopContinueMode.automatic, .notifyOnly] {
            #expect(note(.queued, mode) == .queued)
            #expect(note(.waitingForFolder, mode) == .waitingForFolder)
            #expect(note(.confirming, mode) == .confirming)
            #expect(note(.unconfirmed, mode) == .unconfirmed)
            #expect(note(.settled, mode) == .settled)
        }
    }

    @Test func otherStatesDoNotDependOnTheMode() {
        for mode in [DesktopContinueMode.automatic, .notifyOnly] {
            #expect(note(.idle, mode) == .none)
            #expect(note(.manualOnly, mode) == .manualOnly)
            #expect(note(.waitingNotGuarded, mode, back: true) == .waitingNotGuarded)
        }
    }

    // MARK: - Search

    @Test(arguments: [
        ("", ["pay", "light", "none"]), ("  ", ["pay", "light", "none"]),
        ("ODEME", ["pay"]), ("ödeme ekranı", ["pay"]), ("shop", ["pay"]), ("ekran shop", ["pay"]),
        ("ISIK", ["light"]), ("ışık", ["light"]), ("ekran lamp", []), ("missing", []),
    ])
    func searchMatchesNameAndFolder(query: String, expected: [String]) {
        let rows = P.rows(threads: [
            thread("pay", name: "Ödeme ekranı yenileme", cwd: "/work/shop"),
            thread("light", name: "Işık ayarı", cwd: "/work/lamp"),
            thread("none", name: "Notes", cwd: nil),
        ])
        #expect(P.search(rows, query: query).map(\.id) == expected)
    }

    // MARK: - VoiceOver

    @Test func accessibilityLabelHasTheNameAndTheState() {
        #expect(P.accessibilityLabel(name: "API tests", details: ["~/api", "1 hr. ago", "Waiting (not guarded)"])
            == "API tests, ~/api, 1 hr. ago, Waiting (not guarded)")
        #expect(P.accessibilityLabel(name: "API tests", details: ["No project", "now", ""]) == "API tests, No project, now")
    }

    // MARK: - Settings

    @Test func guardingNewChatsStartsWhenItIsTurnedOn() {
        var settings = Settings()
        settings.setGuardNewDesktopThreads(true, now: now)
        #expect(settings.guardNewDesktopThreadsAutomatically)
        #expect(settings.clamped().guardNewDesktopThreadsSince == now)
        settings.setGuardNewDesktopThreads(true, now: now.addingTimeInterval(60))
        #expect(settings.guardNewDesktopThreadsSince == now)
        settings.setGuardNewDesktopThreads(false, now: now)
        #expect(settings.guardNewDesktopThreadsSince == nil)
        settings.setGuardNewDesktopThreads(true, now: now.addingTimeInterval(120))
        #expect(settings.guardNewDesktopThreadsSince == now.addingTimeInterval(120))
    }
}
