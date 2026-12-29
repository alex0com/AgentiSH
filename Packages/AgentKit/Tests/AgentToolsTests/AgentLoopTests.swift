import AgentCore
import AgentTesting
import Foundation
import Testing
@testable import AgentTools

/// Allows or denies every tool call and counts the questions.
final class Delegate: AgenticDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var _asked = 0
    let decision: PermissionDecision

    init(_ decision: PermissionDecision = .allowOnce) { self.decision = decision }

    var asked: Int { lock.withLock { _asked } }

    func requestPermission(_ request: ToolPermissionRequest) async -> PermissionDecision {
        lock.withLock { _asked += 1 }
        return decision
    }

    func requestContinue(conversationID: UUID, turns: Int) async -> Bool { false }
    func takeSteeringMessage(conversationID: UUID) async -> String? { nil }
}

@Suite("Agent loop")
struct AgentLoopTests {
    struct Run {
        let fixture: Fixture
        let provider: FakeProvider
        let database: AppDatabase
        let conversation: Conversation
        let events: [ChatEvent]

        func messages() async throws -> [Message] {
            try await database.messages(conversationID: conversation.id).sorted { $0.createdAt < $1.createdAt }
        }
    }

    func run(
        _ scripts: [FakeProvider.Script],
        task: String = "Do it",
        history: (Conversation) -> [Message] = { _ in [] },
        delegate: Delegate = Delegate(),
        options: (inout GenerationOptions) -> Void = { _ in }
    ) async throws -> Run {
        let fixture = try Fixture(limits: .onDevice)
        let provider = FakeProvider(scripts)
        let database = try AppDatabase.inMemory()
        let workspace = Workspace(connectionID: UUID(), modelID: "fake")
        try await database.save(workspace)
        var conversation = Conversation(workspaceID: workspace.id)
        try await database.save(conversation)
        var messages = history(conversation)
        let user = Message(conversationID: conversation.id, parentID: messages.last?.id, role: .user, blocks: [.text(task)])
        messages.append(user)
        for message in messages { try await database.save(message, workspaceID: workspace.id) }
        conversation.currentLeafID = user.id
        let router = ToolRouter(providers: [fixture.source])
        var generation = GenerationOptions(workingDirectory: fixture.paths.projectGuest, titleMode: nil)
        options(&generation)
        let request = GenerationRequest(
            mode: .reply(parentID: user.id),
            workspaceID: workspace.id,
            conversation: conversation,
            messages: messages,
            connection: .openAICompatible(baseURL: URL(string: "http://fake.invalid")!),
            apiKey: nil,
            modelID: "fake",
            settings: EffectiveSettings(systemPrompt: AgentPrompts.system(projectPath: fixture.paths.projectGuest, system: .alpine, listing: [], instructions: nil)),
            supportsVision: false,
            tools: await router.tools(for: ToolSelection()),
            options: generation
        )
        let engine = ChatEngine(store: database, toolRouter: router, delegate: delegate, makeProvider: { _, _ in provider })
        var events: [ChatEvent] = []
        for await event in await engine.start(request) { events.append(event) }
        return Run(fixture: fixture, provider: provider, database: database, conversation: conversation, events: events)
    }

    @Test func writesRunsAndAnswers() async throws {
        let run = try await run([
            FakeProvider.toolCall("write_file", ["path": "hello.sh", "content": "echo hello from the agent\n"]),
            FakeProvider.toolCall("run_command", ["command": "sh hello.sh"]),
            FakeProvider.reply("Done: hello.sh prints a greeting."),
        ])
        #expect(try run.fixture.read("hello.sh") == "echo hello from the agent\n")
        let messages = try await run.messages()
        let results = messages.filter { $0.role == .tool }.compactMap { $0.toolResult?.textForModel }
        #expect(results == ["Wrote hello.sh: 1 line, 26 B.", "exit 0\nhello from the agent"])
        #expect(messages.last?.text == "Done: hello.sh prints a greeting.")
        let requests = await run.provider.requests
        #expect(requests.count == 3)
        #expect(requests[0].messages.first?.role == .system)
        #expect(requests[0].tools.map(\.name).contains("install_package"))
    }

    @Test func deniedCallsTellTheModel() async throws {
        let delegate = Delegate(.deny)
        let run = try await run([
            FakeProvider.toolCall("run_command", ["command": "touch nope"]),
            FakeProvider.reply("OK, I won't."),
        ], delegate: delegate)
        #expect(delegate.asked == 1)
        #expect(!FileManager.default.fileExists(atPath: run.fixture.file("nope").path))
        let tool = try await run.messages().first { $0.role == .tool }
        #expect(tool?.toolResult?.isError == true)
        #expect(tool?.toolResult?.textForModel.contains("denied") == true)
    }

    @Test func unreadableToolCallsGetFeedback() async throws {
        let run = try await run([
            .events([.started(completionID: "c", model: "fake"), .toolCallDelta(index: 0, id: "x", name: ToolCall.invalidCallName, argumentsFragment: "<tool_call>{run_command: ls</tool_call>"), .finished(.toolCalls)]),
            FakeProvider.toolCall("list_files", [:]),
            FakeProvider.reply("Empty project."),
        ])
        let results = try await run.messages().filter { $0.role == .tool }.compactMap(\.toolResult)
        #expect(results.first?.isError == true)
        #expect(results.first?.textForModel.contains("couldn't be read") == true)
        #expect(results.last?.textForModel == ". is an empty folder.")
    }

    @Test func unknownToolsListTheRealOnes() async throws {
        let run = try await run([FakeProvider.toolCall("bash", ["command": "ls"]), FakeProvider.reply("ok")])
        let result = try await run.messages().first { $0.role == .tool }?.toolResult
        #expect(result?.textForModel.contains("Available tools: run_command, install_package") == true)
    }

    /// Five earlier tool results, each about 2 KB.
    func longHistory(_ conversation: Conversation) -> [Message] {
        var messages: [Message] = []
        var parent: UUID?
        let start = Date().addingTimeInterval(-100)
        for index in 0..<5 {
            let call = ToolCall(id: "old\(index)", name: "read_file", arguments: #"{"path": "f\#(index).txt"}"#, status: .completed)
            let assistant = Message(conversationID: conversation.id, parentID: parent, role: .assistant, toolCalls: [call], createdAt: start.addingTimeInterval(Double(index * 2)))
            let tool = Message(conversationID: conversation.id, parentID: assistant.id, role: .tool, toolCallID: call.id,
                               toolResult: .text("result \(index) " + String(repeating: "x", count: 2000)), createdAt: start.addingTimeInterval(Double(index * 2 + 1)))
            messages += [assistant, tool]
            parent = tool.id
        }
        return messages
    }

    @Test func oldToolResultsAreShortenedFirst() async throws {
        // With the system prompt and tools, about 4,400 tokens; a 5,000-token budget allows 3,750,
        // and leaving out two of the five results brings it to about 3,300.
        let run = try await run([FakeProvider.reply("ok")], history: longHistory) { $0.contextBudgetTokens = 5000; $0.compactionPrompt = AgentPrompts.compaction }
        let request = try #require(await run.provider.requests.first)
        let tools = request.messages.filter { $0.role == .tool }.map { $0.content.first.flatMap { if case .text(let text) = $0 { text } else { nil } } ?? "" }
        #expect(tools.count == 5)
        #expect(tools.prefix(2).allSatisfy { $0 == PromptAssembler.shortenedToolResult })
        #expect(tools.suffix(3).allSatisfy { $0.hasPrefix("result ") })
        #expect(await run.provider.requests.count == 1, "shortening was enough: no summary")
        #expect(try await run.database.conversation(id: run.conversation.id)?.toolResultsShortenedBefore != nil)
    }

    @Test func aFullContextIsSummarized() async throws {
        let run = try await run([
            FakeProvider.reply("Goal: test. Done: read five files. Files: none. Next: answer."),
            FakeProvider.reply("All done."),
        ], history: longHistory) { $0.contextBudgetTokens = 1500; $0.compactionPrompt = AgentPrompts.compaction }
        let requests = await run.provider.requests
        #expect(requests.count == 2)
        // The summary request has no tools and ends with the compaction prompt.
        #expect(requests[0].tools.isEmpty)
        #expect(requests[0].messages.last?.content == [.text(AgentPrompts.compaction)])
        // The next request starts over from the summary (after the system prompt).
        let next = requests[1].messages
        #expect(next.count == 2)
        #expect(next[0].role == .system)
        #expect(next[1].content == [.text("Summary of the conversation so far:\n\nGoal: test. Done: read five files. Files: none. Next: answer.\n\nThe user's latest message:\nDo it")])
        let messages = try await run.messages()
        #expect(messages.contains { $0.isCompactionSummary })
        #expect(messages.last?.text == "All done.")
    }
}
