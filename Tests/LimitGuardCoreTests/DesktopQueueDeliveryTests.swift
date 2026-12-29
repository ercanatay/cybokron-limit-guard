import Foundation
import Testing
@testable import LimitGuardCore

@Suite("DesktopQueueDelivery")
struct DesktopQueueDeliveryTests {
    private let threadId = "019a0000-0000-7000-8000-000000000001"
    private let messageId = UUID()
    private let empty = #"{"data":[],"nextCursor":null}"#

    private var request: ContinueRequest {
        ContinueRequest(threadId: threadId, text: "devam et", clientMessageId: messageId, tab: nil)
    }

    /// Each call takes the next fake, as each call runs its own app-server.
    private func delivery(_ fakes: FakeAppServer..., timeout: Duration = .seconds(5)) -> DesktopQueueDelivery {
        let factory = FakeFactory(fakes)
        return DesktopQueueDelivery(
            clientName: "test", clientVersion: "0", requestTimeout: timeout,
            codexExecutable: { URL(fileURLWithPath: "/fake/codex") }, makeTransport: { _ in factory.make() })
    }

    private func item(_ id: String, client: String) -> String {
        #"{"id":"\#(id)","clientUserMessageId":"\#(client)","input":[{"type":"text","text":"x"}]}"#
    }

    private func own(_ id: String) -> String { item(id, client: messageId.uuidString.lowercased()) }

    private func list(_ items: String...) -> String { #"{"data":[\#(items.joined(separator: ","))]}"# }

    /// A server with the given queue that accepts one add.
    private func server(list: String) -> FakeAppServer {
        let fake = FakeAppServer()
        fake.script("thread/queue/list", result: list)
        fake.script("thread/queue/add", result: #"{"queuedSubmission":\#(own("q1"))}"#)
        return fake
    }

    private func methods(_ fake: FakeAppServer) -> [String] { fake.requests.map(\.method) }

    private func params(_ fake: FakeAppServer, _ method: String) -> [[String: Any]] {
        fake.sentLines.compactMap { line in
            guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  object["method"] as? String == method else { return nil }
            return object["params"] as? [String: Any]
        }
    }

    // MARK: Adding

    @Test func addSendsExactlyThreeKeys() async throws {
        let fake = server(list: empty)
        #expect(try await delivery(fake).enqueue(request) == "q1")

        #expect(methods(fake) == ["initialize", "thread/queue/list", "thread/queue/add"])
        let add = try #require(params(fake, "thread/queue/add").first)
        #expect(Set(add.keys) == ["threadId", "input", "clientUserMessageId"])
        #expect(add["threadId"] as? String == threadId)
        #expect(add["clientUserMessageId"] as? String == messageId.uuidString.lowercased())
        #expect(add["input"] as? [[String: String]] == [["type": "text", "text": "devam et"]])
        #expect(params(fake, "thread/queue/list").map { Set($0.keys) } == [["threadId"]])
    }

    @Test func usesTheExperimentalHandshakeAndStopsTheServer() async throws {
        let fake = server(list: empty)
        _ = try await delivery(fake).enqueue(request)
        let capabilities = params(fake, "initialize").first?["capabilities"] as? [String: Bool]
        #expect(capabilities == ["experimentalApi": true])
        #expect(fake.wasStopped)
    }

    @Test func nonEmptyQueueRefusesToAdd() async {
        let fake = server(list: list(item("u1", client: "owner")))
        await #expect(throws: DesktopQueueError.busy(ownId: nil)) { try await delivery(fake).enqueue(request) }
        #expect(methods(fake) == ["initialize", "thread/queue/list"])
        #expect(fake.wasStopped)

        let mixed = server(list: list(item("u1", client: "owner"), own("q7")))
        await #expect(throws: DesktopQueueError.busy(ownId: "q7")) { try await delivery(mixed).enqueue(request) }
        #expect(!methods(mixed).contains("thread/queue/add"))
    }

    @Test func anItemOnALaterPageRefusesToAdd() async {
        let fake = server(list: empty)
        fake.scriptQueue("thread/queue/list", [
            .result(#"{"data":[],"nextCursor":"p2"}"#), .result(list(item("u1", client: "owner"))),
        ])
        await #expect(throws: DesktopQueueError.busy(ownId: nil)) { try await delivery(fake).enqueue(request) }
        #expect(params(fake, "thread/queue/list").map { $0["cursor"] as? String } == [nil, "p2"])
        #expect(!methods(fake).contains("thread/queue/add"))
    }

    @Test func ourOwnWaitingMessageIsNotAddedAgain() async throws {
        let fake = server(list: list(own("q7")))
        #expect(try await delivery(fake).enqueue(request) == "q7")
        #expect(!methods(fake).contains("thread/queue/add"))
    }

    @Test func addTimeoutNeverAddsTwice() async throws {
        let first = server(list: empty)
        first.scriptDrop("thread/queue/add")
        let second = server(list: list(own("q1")))
        let delivery = delivery(first, second, timeout: .seconds(2))

        await #expect(throws: DesktopQueueError.outcomeUnknown("thread/queue/add: timeout")) {
            try await delivery.enqueue(request)
        }
        #expect(methods(first) == ["initialize", "thread/queue/list", "thread/queue/add"])
        #expect(first.wasStopped)
        #expect(second.sentLines.isEmpty)

        #expect(try await delivery.queueState(threadId: threadId, clientMessageId: messageId) == .queued(id: "q1"))
        #expect(methods(second) == ["initialize", "thread/queue/list"])
    }

    @Test func anAddWithoutAClearAnswerIsUnknown() async {
        for reply in ["{}", "null", #"{"queuedSubmission":{"id":""}}"#, #"{"queuedSubmission":{"id":7}}"#] {
            let fake = server(list: empty)
            fake.script("thread/queue/add", result: reply)
            await #expect { try await delivery(fake).enqueue(request) } throws: { isUnknown($0) }
        }
        let internalError = server(list: empty)
        internalError.scriptError("thread/queue/add", code: -32603, message: "database is locked")
        await #expect { try await delivery(internalError).enqueue(request) } throws: { isUnknown($0) }

        let dying = server(list: empty)
        dying.scriptDrop("thread/queue/add")
        dying.onRequest = { [weak dying] in if $0.method == "thread/queue/add" { dying?.simulateExit(9) } }
        await #expect { try await delivery(dying).enqueue(request) } throws: { isUnknown($0) }
        #expect(methods(dying).filter { $0 == "thread/queue/add" }.count == 1)
    }

    private func isUnknown(_ error: Error) -> Bool {
        if case DesktopQueueError.outcomeUnknown = error { return true }
        return false
    }

    @Test func aRefusedAddChangedNothing() async {
        let fake = server(list: empty)
        fake.scriptError("thread/queue/add", code: -32600, message: "bad input")
        await #expect(throws: DesktopQueueError.failed("thread/queue/add: rpc error -32600: bad input")) {
            try await delivery(fake).enqueue(request)
        }
    }

    @Test func anUnreadableQueueIsNeverTreatedAsEmpty() async {
        let replies = ["{}", "null", "[]", #"{"data":null}"#, #"{"data":{}}"#, #"{"data":[],"nextCursor":"same"}"#]
        for reply in replies {
            let fake = server(list: reply)
            await #expect { try await delivery(fake).enqueue(request) } throws: {
                if case DesktopQueueError.failed = $0 { return true }
                return false
            }
            #expect(!methods(fake).contains("thread/queue/add"))
            #expect(fake.wasStopped)
        }
        // Something waits, even though we can't tell what.
        for items in ["7", "{}"] {
            let fake = server(list: list(items))
            await #expect(throws: DesktopQueueError.busy(ownId: nil)) { try await delivery(fake).enqueue(request) }
        }
    }

    @Test func aListTimeoutOrDeadServerAddsNothing() async {
        let silent = server(list: empty)
        silent.scriptDrop("thread/queue/list")
        await #expect(throws: DesktopQueueError.failed("thread/queue/list: timeout")) {
            try await delivery(silent, timeout: .milliseconds(200)).enqueue(request)
        }
        let dying = server(list: empty)
        dying.scriptDrop("thread/queue/list")
        dying.onRequest = { [weak dying] in if $0.method == "thread/queue/list" { dying?.simulateExit(9) } }
        await #expect(throws: DesktopQueueError.failed("thread/queue/list: transport exited (9)")) {
            try await delivery(dying).enqueue(request)
        }
        #expect(!methods(silent).contains("thread/queue/add") && !methods(dying).contains("thread/queue/add"))
    }

    @Test func cancellingBeforeTheAddAddsNothing() async {
        let fake = server(list: empty)
        let (started, signal) = AsyncStream.makeStream(of: Void.self)
        fake.script("thread/queue/list", result: empty, delay: .milliseconds(200))
        fake.onRequest = { if $0.method == "thread/queue/list" { signal.finish() } }
        let delivery = delivery(fake)
        let task = Task { [request] in try await delivery.enqueue(request) }
        for await _ in started {}
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(!methods(fake).contains("thread/queue/add"))
        #expect(fake.wasStopped)
    }

    @Test func emptyTextStartsNoServer() async {
        let fake = FakeAppServer()
        let blank = ContinueRequest(threadId: threadId, text: " \n", clientMessageId: messageId, tab: nil)
        await #expect(throws: DesktopQueueError.failed("empty continue text")) { try await delivery(fake).enqueue(blank) }
        #expect(!fake.wasStarted)
    }

    // MARK: Support

    @Test func methodNotFoundReportsUnsupported() async {
        let errors = [
            (-32601, "Method not found"),
            (-32600, "Invalid request: unknown variant `thread/queue/list`, expected one of `initialize`"),
            (-32600, "thread/queue/list requires experimentalApi capability"),
        ]
        for (code, message) in errors {
            let fake = server(list: empty)
            fake.scriptError("thread/queue/list", code: code, message: message)
            await #expect(throws: DesktopQueueError.unsupported) { try await delivery(fake).enqueue(request) }
            await #expect(throws: DesktopQueueError.unsupported) {
                try await delivery(fake).queueState(threadId: threadId, clientMessageId: messageId)
            }
            #expect(!methods(fake).contains("thread/queue/add"))
        }
        let noDelete = FakeAppServer()
        noDelete.scriptError("thread/queue/delete", code: -32601, message: "Method not found")
        await #expect(throws: DesktopQueueError.unsupported) {
            try await delivery(noDelete).withdraw(threadId: threadId, queuedSubmissionId: "q1")
        }
    }

    @Test func otherErrorsAreNotUnsupported() async {
        let errors = [
            (-32603, "failed to read thread: no rollout found"),
            (-32600, "Invalid request: unknown variant `txt`, expected `text`"),
        ]
        for (code, message) in errors {
            let fake = server(list: empty)
            fake.scriptError("thread/queue/list", code: code, message: message)
            await #expect(throws: DesktopQueueError.failed("thread/queue/list: rpc error \(code): \(message)")) {
                try await delivery(fake).enqueue(request)
            }
        }
    }

    @Test func onlyTheChatGPTBundleIsUsed() async {
        #expect(DesktopQueueDelivery.bundledCodex(isExecutable: { _ in true })?.path == CodexLocator.chatGPTPath)
        #expect(DesktopQueueDelivery.bundledCodex(isExecutable: { $0 != CodexLocator.chatGPTPath }) == nil)

        let fake = FakeAppServer()
        let missing = DesktopQueueDelivery(
            clientName: "test", clientVersion: "0", codexExecutable: { nil }, makeTransport: { _ in fake })
        await #expect(throws: DesktopQueueError.appNotFound) { try await missing.enqueue(request) }
        #expect(!fake.wasStarted)
    }

    // MARK: Looking and withdrawing

    @Test func queueStateTellsOursFromOthers() async throws {
        let cases: [(String, DesktopQueueState)] = [
            (empty, .notQueued),
            (list(own("q1")), .queued(id: "q1")),
            (list(item("q1", client: messageId.uuidString)), .queued(id: "q1")),
            (list(item("u1", client: "owner")), .busy(ownId: nil)),
            (list(own("q1"), item("u1", client: "owner")), .busy(ownId: "q1")),
        ]
        for (reply, expected) in cases {
            let fake = server(list: reply)
            #expect(try await delivery(fake).queueState(threadId: threadId, clientMessageId: messageId) == expected)
            #expect(fake.wasStopped)
        }
        let noId = server(list: #"{"data":[{"clientUserMessageId":"\#(messageId.uuidString)"}]}"#)
        await #expect(throws: DesktopQueueError.failed("thread/queue/list: missing item id")) {
            try await delivery(noId).queueState(threadId: threadId, clientMessageId: messageId)
        }
    }

    @Test func withdrawReturnsServerAnswer() async throws {
        for answer in [true, false] {
            let fake = FakeAppServer()
            fake.script("thread/queue/delete", result: #"{"deleted":\#(answer)}"#)
            #expect(try await delivery(fake).withdraw(threadId: threadId, queuedSubmissionId: "q1") == answer)
            #expect(params(fake, "thread/queue/delete") as? [[String: String]]
                == [["threadId": threadId, "queuedSubmissionId": "q1"]])
            #expect(methods(fake) == ["initialize", "thread/queue/delete"])
            #expect(fake.wasStopped)
        }
    }

    @Test func aFailedWithdrawIsNotAnAnswer() async {
        for reply in ["{}", #"{"deleted":1}"#, #"{"deleted":null}"#] {
            let fake = FakeAppServer()
            fake.script("thread/queue/delete", result: reply)
            await #expect(throws: DesktopQueueError.outcomeUnknown("thread/queue/delete: missing deleted")) {
                try await delivery(fake).withdraw(threadId: threadId, queuedSubmissionId: "q1")
            }
        }
        let silent = FakeAppServer()
        silent.scriptDrop("thread/queue/delete")
        await #expect(throws: DesktopQueueError.outcomeUnknown("thread/queue/delete: timeout")) {
            try await delivery(silent, timeout: .seconds(2)).withdraw(threadId: threadId, queuedSubmissionId: "q1")
        }
        #expect(methods(silent).filter { $0 == "thread/queue/delete" }.count == 1)
    }

    @Test func neverCallsTurnStartOrResume() async throws {
        let add = server(list: empty), look = server(list: list(own("q1"))), remove = FakeAppServer()
        remove.script("thread/queue/delete", result: #"{"deleted":true}"#)
        let busy = server(list: list(item("u1", client: "owner")))
        let old = FakeAppServer() // knows no queue method at all
        let delivery = delivery(add, look, remove, busy, old)
        #expect(await delivery.deliver(request) == .sent)
        _ = try await delivery.queueState(threadId: threadId, clientMessageId: messageId)
        _ = try await delivery.withdraw(threadId: threadId, queuedSubmissionId: "q1")
        #expect(await delivery.deliver(request) == .refused("thread queue not empty"))
        #expect(await delivery.deliver(request) == .refused("thread queue not supported"))

        let all = [add, look, remove, busy, old]
        #expect(all.allSatisfy { $0.wasStarted && $0.wasStopped })
        #expect(Set(all.flatMap(methods))
            == ["initialize", "thread/queue/list", "thread/queue/add", "thread/queue/delete"])
    }

    @Test func queueStateSurvivesCoding() throws {
        for state in [DesktopQueueState.queued(id: "q1"), .notQueued, .busy(ownId: nil), .busy(ownId: "q1")] {
            #expect(try JSONDecoder().decode(DesktopQueueState.self, from: JSONEncoder().encode(state)) == state)
        }
    }
}
