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
        #expect(EngineNote.continueCountdown(threadId: "a", seconds: 5).action == .cancelCountdown)
        #expect(EngineNote.unconfirmed(threadId: "a").action == .sendAgain)
        #expect(EngineNote.desktopClosed(threadId: "a").action == .openChat)
        #expect(EngineNote.limitIsBack.action == nil)
        #expect(EngineNote.continueSent(threadId: "a").action == nil)
        #expect(Set(NotificationAction.allCases.map(\.category)).count == NotificationAction.allCases.count)
    }
}
