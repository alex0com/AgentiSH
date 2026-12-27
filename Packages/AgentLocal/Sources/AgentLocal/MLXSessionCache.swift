import AgentCore
import Foundation
import MLXLMCommon

/// Keeps the last conversation's `ChatSession`, so the next step of an agent task only processes
/// the new messages (tool results, the next request) instead of the whole prompt again.
///
/// A request continues the session when it is the previous request plus the model's reply plus
/// new tool or user messages, with the same model, tools and template variables. Anything else
/// (an edit, a branch, a summary that replaced old messages) starts a new session.
actor MLXSessionCache {
    static let shared = MLXSessionCache()

    /// `ChatSession` isn't thread-safe; one generation uses it at a time.
    final class Box: @unchecked Sendable {
        let session: ChatSession
        init(_ session: ChatSession) { self.session = session }
    }

    struct Entry {
        var modelID: String
        var key: String
        var box: Box
        /// The messages of the request that produced the session's last reply.
        var sent: [ChatMessage]
    }

    private var entry: Entry?

    /// A session and the messages to send it. (`Chat.Message` isn't `Sendable`; this is only
    /// handed from the cache to the one generation that uses it.)
    final class Prepared: @unchecked Sendable {
        let box: Box
        let messages: [Chat.Message]
        let reused: Bool
        init(box: Box, messages: [Chat.Message], reused: Bool) {
            self.box = box
            self.messages = messages
            self.reused = reused
        }
    }

    /// The session to use and the messages to send it.
    func session(
        modelID: String,
        request: ChatRequest,
        key: String,
        container: ModelContainer,
        map: @Sendable ([ChatMessage]) -> [Chat.Message],
        tools: [ToolSpec]?,
        context: [String: any Sendable]?,
        parameters: GenerateParameters
    ) -> Prepared {
        let messages = request.messages
        if let entry, entry.modelID == modelID, entry.key == key,
           let new = Self.continuation(of: entry.sent, in: messages) {
            entry.box.session.generateParameters = parameters
            return Prepared(box: entry.box, messages: map(new), reused: true)
        }
        // Start over: the history is everything up to the new messages at the end.
        let split = Self.trailingNewMessagesStart(messages)
        let session = ChatSession(
            container,
            history: map(Array(messages[..<split])),
            generateParameters: parameters,
            additionalContext: context,
            tools: tools
        )
        let box = Box(session)
        entry = Entry(modelID: modelID, key: key, box: box, sent: [])
        return Prepared(box: box, messages: map(Array(messages[split...])), reused: false)
    }

    /// Records the request whose reply the session now holds.
    func finished(_ box: Box, request: ChatRequest) {
        guard entry?.box === box else { return }
        entry?.sent = request.messages
    }

    /// Drops the session (after a failed or cancelled reply, or when the model unloads).
    func invalidate() {
        entry = nil
    }

    /// The messages after `sent` + the reply, when `messages` continues the session.
    static func continuation(of sent: [ChatMessage], in messages: [ChatMessage]) -> [ChatMessage]? {
        guard !sent.isEmpty, messages.count > sent.count + 1, messages.starts(with: sent),
              messages[sent.count].role == .assistant else { return nil }
        let new = Array(messages[(sent.count + 1)...])
        guard new.allSatisfy({ $0.role == .tool || $0.role == .user }),
              !new.contains(where: { $0.content.contains(where: \.isImage) }) else { return nil }
        return new
    }

    /// Where the trailing user and tool messages start (the ones a new session sends first).
    static func trailingNewMessagesStart(_ messages: [ChatMessage]) -> Int {
        var index = messages.count
        while index > 0, messages[index - 1].role == .user || messages[index - 1].role == .tool {
            index -= 1
        }
        return index == messages.count ? max(0, messages.count - 1) : index
    }
}
