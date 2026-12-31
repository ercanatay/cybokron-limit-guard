import Foundation
import Testing
@testable import LimitGuardCore

@Suite("ChatGPT app")
struct ChatGPTAppTests {
    private static let id = "019b6a52-3c1e-7d40-9f2a-5b8c7e61d034"

    @Test(arguments: [
        (true, true, DesktopAppStatus.running),
        (true, false, .running),
        (false, true, .notRunning),
        (false, false, .notInstalled),
    ])
    func statusFollowsTheSystem(running: Bool, installed: Bool, expected: DesktopAppStatus) {
        var asked: Set<String> = []
        let status = ChatGPTApp.status(
            isRunning: { asked.insert($0); return running },
            isInstalled: { asked.insert($0); return installed })
        #expect(status == expected)
        #expect(asked == ["com.openai.codex"])
    }

    @Test(arguments: [id, id.uppercased()])
    func chatLinkOfAThread(threadId: String) {
        #expect(ChatGPTApp.chatURL(threadId: threadId)?.absoluteString == "codex://threads/\(Self.id)")
    }

    @Test(arguments: [
        "", "chat", "wake/\(id)", "\(id)/../wake", "\(id)?x=1", "\(id)#x", " \(id)", "\(id)\n", "\(id)\0/x", "{\(id)}",
        String(id.dropLast()), id.replacingOccurrences(of: "-", with: ""), "g" + id.dropFirst(),
        "https://example.com/\(id)", "codex://threads/\(id)", "%30" + id.dropFirst(),
    ])
    func anythingButAUUIDOpensNothing(threadId: String) {
        var opened: [URL] = []
        #expect(!ChatGPTApp.openChat(threadId: threadId) { opened.append($0); return true })
        #expect(opened.isEmpty)
    }

    @Test func wakeLinkNeedsAUUIDToo() {
        #expect(ChatGPTApp.wakeURL(threadId: Self.id.uppercased())?.absoluteString == "codex://threads/wake/\(Self.id)")
        for id in ["", "chat", "\(Self.id)?x=1", "../\(Self.id)", "{\(Self.id)}"] {
            #expect(ChatGPTApp.wakeURL(threadId: id) == nil)
        }
    }

    @Test func wakesTheCopyWithTheQueue() {
        let other = URL(fileURLWithPath: "/Users/x/Applications/ChatGPT.app"), standard = URL(fileURLWithPath: "/Applications/ChatGPT.app")
        #expect(ChatGPTApp.copyWithQueue(among: [other, standard]) == standard)
        #expect(ChatGPTApp.copyWithQueue(among: [other]) == other)
        #expect(ChatGPTApp.copyWithQueue(among: []) == nil)
    }

    @Test func openingReportsTheSystemsAnswer() {
        #expect(ChatGPTApp.openChat(threadId: Self.id) { _ in true })
        #expect(!ChatGPTApp.openChat(threadId: Self.id) { _ in false })
    }

    /// What the notification carries is enough to open exactly the chat the note is about.
    @Test func readyNoteOpensItsOwnChat() throws {
        let note = EngineNote.desktopReady(threadId: Self.id)
        #expect(note.action == .openChat)
        var opened: [URL] = []
        ChatGPTApp.openChat(threadId: try #require(note.threadId)) { opened.append($0); return true }
        #expect(opened.map(\.absoluteString) == ["codex://threads/\(Self.id)"])
    }

    @Test func notesHaveTheirButtons() {
        #expect(EngineNote.continueCountdown(threadId: "a", turnId: "turn-1", seconds: 5).action == .cancelCountdown)
        #expect(EngineNote.unconfirmed(threadId: "a").action == .sendAgain)
        #expect(EngineNote.desktopClosed(threadId: "a").action == .openChat)
        #expect(EngineNote.limitIsBack.action == nil)
        #expect(EngineNote.continueSent(threadId: "a").action == nil)
        #expect(Set(NotificationAction.allCases.map(\.category)).count == NotificationAction.allCases.count)
    }
}

@Suite("Notification identifiers")
struct NotificationIdentifierTests {
    /// The notification center as the app uses it: a note removes the countdown it ends, then is added.
    private func shown(_ notes: [EngineNote]) -> [EngineNote] {
        var center: [(id: String, note: EngineNote)] = []
        for (index, note) in notes.enumerated() {
            if let ended = note.endedCountdownIdentifier { center.removeAll { $0.id == ended } }
            let id = note.notificationIdentifier ?? "other-\(index)"
            center.removeAll { $0.id == id }
            center.append((id, note))
        }
        return center.map(\.note)
    }

    private static func ending(_ id: String) -> [EngineNote] {
        [.continueSent(threadId: id), .continueSkipped(threadId: id, reason: "r"), .unconfirmed(threadId: id),
         .loopStopped(threadId: id), .runawayStopped(threadId: id), .desktopClosed(threadId: id)]
    }

    @Test func aSessionEndsOnlyItsOwnCountdown() {
        let a = EngineNote.continueCountdown(threadId: "a", turnId: "turn-1", seconds: 10), b = EngineNote.continueCountdown(threadId: "b", turnId: "turn-1", seconds: 10)
        #expect(shown([a, b]) == [a, b])
        for note in Self.ending("b") {
            #expect(shown([a, b, note]) == [a, note])
            #expect(shown([b, a, note]) == [a, note])
        }
        for note in Self.ending("a") { #expect(shown([a, note]) == [note]) }
    }

    @Test func aCountdownReplacesTheSessionsLastOne() {
        let first = EngineNote.continueCountdown(threadId: "a", turnId: "turn-1", seconds: 10), again = EngineNote.continueCountdown(threadId: "a", turnId: "turn-1", seconds: 5)
        #expect(shown([first, again]) == [again])
    }

    /// Through the notification center and back: the thread always, the stop only for a countdown.
    @Test func theButtonKnowsItsStop() throws {
        let countdown = try #require(NotificationTarget(.continueCountdown(threadId: "a", turnId: "turn-1", seconds: 10)))
        #expect(countdown.threadId == "a" && countdown.turnId == "turn-1")
        #expect(NotificationTarget(userInfo: countdown.userInfo) == countdown)
        let ready = try #require(NotificationTarget(.desktopReady(threadId: "a")))
        #expect(ready.turnId == nil)
        #expect(NotificationTarget(userInfo: ready.userInfo) == ready)
        // From before the stop was carried along.
        #expect(NotificationTarget(userInfo: ["threadId": "a"])?.turnId == nil)
        #expect(NotificationTarget(.limitIsBack) == nil && NotificationTarget(userInfo: [:]) == nil)
    }

    @Test func otherNotesLeaveCountdownsAlone() {
        let countdown = EngineNote.continueCountdown(threadId: "a", turnId: "turn-1", seconds: 10)
        for note in [EngineNote.limitReached, .limitIsBack, .desktopReady(threadId: "a"), .readOnly("r")] {
            #expect(note.notificationIdentifier == nil && note.endedCountdownIdentifier == nil)
            #expect(shown([countdown, note]) == [countdown, note])
        }
    }
}
