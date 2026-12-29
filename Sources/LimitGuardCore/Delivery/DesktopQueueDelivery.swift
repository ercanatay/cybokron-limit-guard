import Foundation

/// A desktop chat's queue, seen from one of our messages. "Ours" is the item with our `clientUserMessageId`.
public enum DesktopQueueState: Codable, Equatable, Sendable {
    /// Only our message waits; `id` is what `withdraw` takes.
    case queued(id: String)
    /// The queue is empty: ours was picked up, withdrawn or never added.
    case notQueued
    /// Messages that are not ours wait, usually the owner's. `ownId` is set when ours waits among them.
    case busy(ownId: String?)
}

public enum DesktopQueueError: Error, Equatable, Sendable {
    /// ChatGPT, or the Codex executable inside it, is not there.
    case appNotFound
    /// This Codex version has no thread queue: notify only (D42).
    case unsupported
    /// Other messages wait in the queue, so nothing was added (D38). `ownId` as in `DesktopQueueState`.
    case busy(ownId: String?)
    /// The call failed and changed nothing.
    case failed(String)
    /// The add or delete may have happened. Never add again on this; look for the `clientMessageId` in the
    /// queue and the rollout. One `notQueued` right afterwards proves nothing: the app may have picked
    /// the message up, or the server may still be writing it.
    case outcomeUnknown(String)
}

/// Continues ChatGPT desktop chats. Apart from `deliver`, everything throws `DesktopQueueError`, or
/// `CancellationError` when the task was cancelled before anything was changed.
public protocol DesktopDelivery: ContinueDelivery {
    /// Adds the message to the chat's empty queue and returns its `queuedSubmissionId`. When only this very
    /// message already waits there, returns its id without adding. A message the app has picked up is no
    /// longer in the queue: check the rollout before calling this again for the same request.
    func enqueue(_ request: ContinueRequest) async throws -> String
    func queueState(threadId: String, clientMessageId: UUID) async throws -> DesktopQueueState
    /// The server's answer: true when the item was removed, false when it was no longer there.
    func withdraw(threadId: String, queuedSubmissionId: String) async throws -> Bool
}

extension DesktopDelivery {
    /// `enqueue` for callers that don't need the queue id; `.sent` means queued, not started.
    public func deliver(_ request: ContinueRequest) async -> DeliveryResult {
        do {
            _ = try await enqueue(request)
            return .sent
        } catch DesktopQueueError.appNotFound {
            return .refused("ChatGPT not found")
        } catch DesktopQueueError.unsupported {
            return .refused("thread queue not supported")
        } catch DesktopQueueError.busy {
            return .refused("thread queue not empty")
        } catch is CancellationError {
            return .refused("cancelled")
        } catch DesktopQueueError.failed(let reason) {
            return .failed(reason)
        } catch DesktopQueueError.outcomeUnknown(let reason) {
            return .failed("\(reason); delivery unknown")
        } catch {
            return .failed(String(describing: error))
        }
    }
}

/// Queues continues through Codex's per-thread queue, which ChatGPT's own app-server polls (spikes S7–S9).
/// It never starts a turn or loads a thread itself.
///
/// Every call runs its own short-lived `codex app-server` from the ChatGPT bundle, whatever Codex path the
/// owner has set, so that it always matches the queue database the app uses.
public struct DesktopQueueDelivery: DesktopDelivery {
    /// Upper bound on `thread/queue/list` pages, against a server that never ends the list.
    static let maxListPages = 50

    private let codexExecutable: @Sendable () -> URL?
    private let clientName: String
    private let clientVersion: String
    private let requestTimeout: Duration
    private let makeTransport: @Sendable (URL) -> AppServerTransport

    /// - Parameter codexExecutable: asked on every call, as ChatGPT can be updated or removed meanwhile.
    public init(
        clientName: String,
        clientVersion: String,
        requestTimeout: Duration = .seconds(15),
        codexExecutable: @escaping @Sendable () -> URL? = { DesktopQueueDelivery.bundledCodex() },
        makeTransport: @escaping @Sendable (URL) -> AppServerTransport = {
            ProcessTransport(executable: $0, arguments: ["app-server"])
        }
    ) {
        self.clientName = clientName
        self.clientVersion = clientVersion
        self.requestTimeout = requestTimeout
        self.codexExecutable = codexExecutable
        self.makeTransport = makeTransport
    }

    /// The Codex executable in the ChatGPT bundle, and no other.
    public static func bundledCodex(
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> URL? {
        isExecutable(CodexLocator.chatGPTPath) ? URL(fileURLWithPath: CodexLocator.chatGPTPath) : nil
    }

    public func enqueue(_ request: ContinueRequest) async throws -> String {
        guard !request.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DesktopQueueError.failed("empty continue text")
        }
        return try await withClient { client in
            switch try await state(threadId: request.threadId, clientMessageId: request.clientMessageId, client: client) {
            case .queued(let id): return id
            case .busy(let ownId): throw DesktopQueueError.busy(ownId: ownId)
            case .notQueued: break
            }
            try Task.checkCancellation()
            // Exactly these keys: no model / effort / approval / sandbox overrides (D27).
            let result = try await change("thread/queue/add", params: [
                "threadId": request.threadId,
                "input": [["type": "text", "text": request.text]],
                "clientUserMessageId": Self.wireId(request.clientMessageId),
            ], client: client)
            guard let id = Self.itemId(result["queuedSubmission"]) else {
                throw DesktopQueueError.outcomeUnknown("thread/queue/add: missing queuedSubmission id")
            }
            return id
        }
    }

    public func queueState(threadId: String, clientMessageId: UUID) async throws -> DesktopQueueState {
        try await withClient { try await state(threadId: threadId, clientMessageId: clientMessageId, client: $0) }
    }

    public func withdraw(threadId: String, queuedSubmissionId: String) async throws -> Bool {
        try await withClient { client in
            try Task.checkCancellation()
            let result = try await change("thread/queue/delete", params: [
                "threadId": threadId,
                "queuedSubmissionId": queuedSubmissionId,
            ], client: client)
            guard let deleted = JSONField.bool(result["deleted"]) else {
                throw DesktopQueueError.outcomeUnknown("thread/queue/delete: missing deleted")
            }
            return deleted
        }
    }

    // MARK: - Calls

    /// Runs `body` with a fresh app-server that is stopped again on every path.
    private func withClient<T: Sendable>(_ body: (AppServerClient) async throws -> T) async throws -> T {
        guard let executable = codexExecutable() else { throw DesktopQueueError.appNotFound }
        let makeTransport = makeTransport
        let client = AppServerClient(
            transportFactory: { makeTransport(executable) },
            clientName: clientName, clientVersion: clientVersion, experimentalApi: true)
        do {
            let value = try await body(client)
            await client.shutdown()
            return value
        } catch {
            await client.shutdown()
            throw error
        }
    }

    /// Reads the whole queue. A reply that can't be understood throws; it never counts as an empty queue.
    private func state(threadId: String, clientMessageId: UUID, client: AppServerClient) async throws -> DesktopQueueState {
        let method = "thread/queue/list"
        let wanted = Self.wireId(clientMessageId)
        var ownId: String?
        var hasOthers = false
        var cursor: String?
        var usedCursors: Set<String> = []
        for _ in 0..<Self.maxListPages {
            var params: [String: Any] = ["threadId": threadId]
            if let cursor { params["cursor"] = cursor }
            let object: [String: Any]
            do {
                object = try JSONField.object(from: try await client.request(method, params: params, timeout: requestTimeout))
            } catch let error as CancellationError {
                throw error
            } catch {
                if Self.isUnsupported(error, method: method) { throw DesktopQueueError.unsupported }
                throw DesktopQueueError.failed("\(method): \(AppServerDelivery.describe(error))")
            }
            guard let items = object["data"] as? [Any] else { throw DesktopQueueError.failed("\(method): missing data") }
            for item in items {
                let clientId = JSONField.string((item as? [String: Any])?["clientUserMessageId"])
                guard clientId?.lowercased() == wanted else {
                    hasOthers = true
                    continue
                }
                guard let id = Self.itemId(item) else { throw DesktopQueueError.failed("\(method): missing item id") }
                ownId = ownId ?? id
            }
            guard let next = JSONField.string(object["nextCursor"]) else {
                if hasOthers { return .busy(ownId: ownId) }
                return ownId.map { .queued(id: $0) } ?? .notQueued
            }
            guard usedCursors.insert(next).inserted else { break }
            cursor = next
        }
        throw DesktopQueueError.failed("\(method): the list does not end")
    }

    /// Sends an add or delete, once. Only an answer that rules out the change counts as `failed`.
    private func change(_ method: String, params: [String: Any], client: AppServerClient) async throws -> [String: Any] {
        do {
            return try JSONField.object(from: try await client.request(method, params: params, timeout: requestTimeout))
        } catch {
            if Self.isUnsupported(error, method: method) { throw DesktopQueueError.unsupported }
            let reason = "\(method): \(AppServerDelivery.describe(error))"
            switch error {
            case AppServerError.invalidParams, AppServerError.rpcError(code: -32602 ... -32600, _):
                throw DesktopQueueError.failed(reason)
            default:
                throw DesktopQueueError.outcomeUnknown(reason)
            }
        }
    }

    /// Codex 0.180 answers an unknown method with -32600 "Invalid request: unknown variant `<method>`, …"
    /// rather than -32601, and one that needs the opt-in with "<method> requires experimentalApi capability".
    static func isUnsupported(_ error: Error, method: String) -> Bool {
        guard case AppServerError.rpcError(let code, let message) = error else { return false }
        if code == -32601 { return true }
        return code == -32600
            && (message.contains("unknown variant `\(method)`") || message.contains("requires experimentalApi"))
    }

    private static func itemId(_ item: Any?) -> String? {
        guard let id = JSONField.string((item as? [String: Any])?["id"]), !id.isEmpty else { return nil }
        return id
    }

    private static func wireId(_ id: UUID) -> String { id.uuidString.lowercased() }
}
