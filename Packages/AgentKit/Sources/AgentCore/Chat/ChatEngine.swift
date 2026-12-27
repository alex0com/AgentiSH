import Foundation

/// Persistence used by the engine (the app passes `AppDatabase`; tests use an in-memory store).
public protocol GenerationStore: Sendable {
    func save(_ message: Message, workspaceID: UUID, indexText: Bool) async throws
    func save(_ conversation: Conversation) async throws
    func append(_ entry: ToolCallLogEntry) async throws
}

extension AppDatabase: GenerationStore {
    public func save(_ message: Message, workspaceID: UUID, indexText: Bool) async throws {
        try await save(message, workspaceID: Optional(workspaceID), indexText: indexText)
    }
}

/// A tool call waiting for the user's decision.
public struct ToolPermissionRequest: Identifiable, Sendable, Hashable {
    public var id: String { call.id }
    public var workspaceID: UUID
    public var conversationID: UUID
    public var call: ToolCall
    public var tool: ToolDefinition
}

/// The UI side of the agentic loop: permission prompts, the turn-limit question, steering messages.
public protocol AgenticDelegate: Sendable {
    func requestPermission(_ request: ToolPermissionRequest) async -> PermissionDecision
    func requestContinue(conversationID: UUID, turns: Int) async -> Bool
    func takeSteeringMessage(conversationID: UUID) async -> String?
}

public struct GenerationOptions: Sendable {
    public var disableReasoningParsing: Bool
    public var maxAgenticTurns: Int
    public var toolTimeout: TimeInterval
    public var pdfAsImages: Bool
    public var workingDirectory: String?
    public var titleMode: TitleMode?
    public var titlePrompt: String
    /// The model's usable context in tokens. Above 75% of it, old tool results are shortened,
    /// then the conversation is summarized. `nil` sends everything.
    public var contextBudgetTokens: Int?
    /// Asks the model for a summary when the context is full; `nil` only shortens tool results.
    public var compactionPrompt: String?
    /// Put before the summary in the message that replaces the earlier conversation.
    public var compactionSummaryPrefix: String

    public init(
        disableReasoningParsing: Bool = false,
        maxAgenticTurns: Int = 100,
        toolTimeout: TimeInterval = 300,
        pdfAsImages: Bool = false,
        workingDirectory: String? = nil,
        titleMode: TitleMode? = nil,
        titlePrompt: String = ConversationTitle.defaultPrompt,
        contextBudgetTokens: Int? = nil,
        compactionPrompt: String? = nil,
        compactionSummaryPrefix: String = "Summary of the conversation so far:\n\n"
    ) {
        self.disableReasoningParsing = disableReasoningParsing
        self.maxAgenticTurns = maxAgenticTurns
        self.toolTimeout = toolTimeout
        self.pdfAsImages = pdfAsImages
        self.workingDirectory = workingDirectory
        self.titleMode = titleMode
        self.titlePrompt = titlePrompt
        self.contextBudgetTokens = contextBudgetTokens
        self.compactionPrompt = compactionPrompt
        self.compactionSummaryPrefix = compactionSummaryPrefix
    }

    public init(settings: AppSettings, workingDirectory: String?) {
        self.init(
            disableReasoningParsing: settings.disableReasoningParsing,
            maxAgenticTurns: settings.maxAgenticTurns,
            toolTimeout: settings.mcpRequestTimeoutSeconds,
            pdfAsImages: settings.pdfAsImages,
            workingDirectory: workingDirectory,
            titleMode: settings.titleMode,
            titlePrompt: settings.titlePrompt
        )
    }
}

public struct GenerationRequest: Sendable {
    public enum Mode: Sendable, Hashable {
        /// Generate a new assistant reply as a child of `parentID` (usually the user message just sent).
        case reply(parentID: UUID)
    }

    public var mode: Mode
    public var workspaceID: UUID
    public var conversation: Conversation
    /// Every message of the conversation (the tree).
    public var messages: [Message]
    public var connection: ServerConnection
    public var apiKey: String?
    public var modelID: String?
    public var settings: EffectiveSettings
    public var supportsVision: Bool
    public var tools: [ToolDefinition]
    public var options: GenerationOptions

    public init(
        mode: Mode,
        workspaceID: UUID,
        conversation: Conversation,
        messages: [Message],
        connection: ServerConnection,
        apiKey: String?,
        modelID: String?,
        settings: EffectiveSettings,
        supportsVision: Bool,
        tools: [ToolDefinition] = [],
        options: GenerationOptions = GenerationOptions()
    ) {
        self.mode = mode
        self.workspaceID = workspaceID
        self.conversation = conversation
        self.messages = messages
        self.connection = connection
        self.apiKey = apiKey
        self.modelID = modelID
        self.settings = settings
        self.supportsVision = supportsVision
        self.tools = tools
        self.options = options
    }
}

/// What the engine reports to the UI.
public enum ChatEvent: Sendable {
    /// A new message was created (assistant reply, tool result, steering message).
    case messageAdded(Message)
    /// Streaming changes to an assistant message.
    case streaming(messageID: UUID, changes: [AccumulatorChange])
    /// A message's stored state changed (tool call status, final content, error).
    case messageUpdated(Message)
    case conversationUpdated(Conversation)
    case toolPermissionRequested(ToolPermissionRequest)
    /// MCP progress for a running tool call.
    case toolProgress(messageID: UUID, callID: String, fraction: Double?, message: String?)
    case continueRequested(turns: Int)
    case finished(error: InferenceError?)
}

/// Runs generations for one workspace, keyed by conversation, independent of any view.
public actor ChatEngine {
    private let store: GenerationStore
    private let toolRouter: ToolRouter
    private let delegate: AgenticDelegate
    private let makeProvider: @Sendable (ServerConnection, String?) -> InferenceProvider
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var tokens: [UUID: UUID] = [:]

    public init(
        store: GenerationStore,
        toolRouter: ToolRouter = ToolRouter(),
        delegate: AgenticDelegate,
        makeProvider: @escaping @Sendable (ServerConnection, String?) -> InferenceProvider = { ProviderFactory.make(connection: $0, apiKey: $1) }
    ) {
        self.store = store
        self.toolRouter = toolRouter
        self.delegate = delegate
        self.makeProvider = makeProvider
    }

    public func isRunning(conversationID: UUID) -> Bool {
        tasks[conversationID] != nil
    }

    public var runningConversations: Set<UUID> { Set(tasks.keys) }

    public func cancel(conversationID: UUID) {
        tasks[conversationID]?.cancel()
    }

    public func cancelAll() {
        for task in tasks.values { task.cancel() }
    }

    /// Starts a generation. Events stop with `.finished`.
    public func start(_ request: GenerationRequest) -> AsyncStream<ChatEvent> {
        let conversationID = request.conversation.id
        tasks[conversationID]?.cancel()
        let (stream, continuation) = AsyncStream<ChatEvent>.makeStream(bufferingPolicy: .unbounded)
        let token = UUID()
        tokens[conversationID] = token
        let runner = GenerationRun(
            request: request,
            store: store,
            toolRouter: toolRouter,
            delegate: delegate,
            provider: makeProvider(request.connection, request.apiKey),
            emit: { continuation.yield($0) }
        )
        let task = Task {
            let error = await runner.run()
            continuation.yield(.finished(error: error))
            continuation.finish()
            self.finished(conversationID: conversationID, token: token)
        }
        tasks[conversationID] = task
        return stream
    }

    private func finished(conversationID: UUID, token: UUID) {
        guard tokens[conversationID] == token else { return }
        tasks[conversationID] = nil
        tokens[conversationID] = nil
    }

    /// Generates a conversation title with the model (Settings → Chat → title by LLM).
    public static func generateTitle(
        provider: InferenceProvider,
        model: String?,
        prompt: String,
        userText: String,
        assistantText: String,
        thinkingTemplate: TemplateThinking?
    ) async -> String? {
        let filled = prompt
            .replacingOccurrences(of: "{{USER}}", with: String(userText.prefix(2000)))
            .replacingOccurrences(of: "{{ASSISTANT}}", with: String(assistantText.prefix(2000)))
        // A short title doesn't need thinking: the template's Off, or the standard Off.
        var settings = EffectiveSettings(thinkingTemplate: thinkingTemplate)
        let canTurnOff = thinkingTemplate.map { $0.option("Off") != nil } ?? true
        settings.thinking = canTurnOff ? (thinkingTemplate == nil ? ThinkingLevel.off.rawValue : "Off") : nil
        settings.sampling[.maxTokens] = ResolvedValue(value: .int(canTurnOff ? 64 : 1024), source: .connection)
        settings.sampling[.temperature] = ResolvedValue(value: .double(0.3), source: .connection)
        let request = ChatRequest(model: model, messages: [.text(.user, filled)], settings: settings)
        var accumulator = StreamAccumulator(splitter: ReasoningSplitter(settings: settings))
        do {
            for try await event in provider.stream(request) {
                _ = accumulator.apply(event)
            }
        } catch {
            return nil
        }
        let text = accumulator.currentText
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return ConversationTitle.cleanGenerated(text)
    }
}

/// One generation, including the agentic loop.
struct GenerationRun: Sendable {
    let request: GenerationRequest
    let store: GenerationStore
    let toolRouter: ToolRouter
    let delegate: AgenticDelegate
    let provider: InferenceProvider
    let emit: @Sendable (ChatEvent) -> Void

    func run() async -> InferenceError? {
        var tree = MessageTree(request.messages)
        var conversation = request.conversation
        let workspaceID = request.workspaceID
        let options = request.options
        var totals = AgenticTotals()
        var lastAssistantID: UUID?
        var turn = 0
        var leafID: UUID
        switch request.mode {
        case .reply(let parentID): leafID = parentID
        }

        while true {
            turn += 1
            if let budget = options.contextBudgetTokens, budget > 0 {
                await fitContext(budget: budget, leafID: &leafID, tree: &tree, conversation: &conversation)
                if Task.isCancelled { return nil }
            }
            let path = PromptAssembler.requestPath(tree.path(to: leafID))
            let chatMessages = PromptAssembler.messages(path: path, options: assemblerOptions(conversation))
            let chatRequest = ChatRequest(
                model: request.modelID,
                messages: chatMessages,
                settings: request.settings,
                tools: request.tools,
                supportsVision: request.supportsVision
            )

            // The assistant message being written.
            let splitter = ReasoningSplitter(settings: request.settings, enabled: !options.disableReasoningParsing)
            var assistant = Message(conversationID: conversation.id, parentID: leafID, role: .assistant, state: .streaming, modelID: request.modelID)
            var accumulator = StreamAccumulator(splitter: splitter)
            tree.upsert(assistant)
            conversation.currentLeafID = assistant.id
            try? await store.save(assistant, workspaceID: workspaceID, indexText: false)
            emit(.messageAdded(assistant))
            emit(.conversationUpdated(conversation))
            lastAssistantID = assistant.id

            var streamError: InferenceError?
            var lastSave = MonotonicClock.now()
            do {
                for try await event in provider.stream(chatRequest) {
                    if Task.isCancelled { throw CancellationError() }
                    let changes = accumulator.apply(event)
                    if case .started(let id, _) = event, let id { assistant.completionID = id }
                    if !changes.isEmpty { emit(.streaming(messageID: assistant.id, changes: changes)) }
                    let now = MonotonicClock.now()
                    if now - lastSave > 1 {
                        lastSave = now
                        var snapshot = assistant
                        snapshot.blocks = accumulator.blocks
                        snapshot.metrics = accumulator.metrics
                        try? await store.save(snapshot, workspaceID: workspaceID, indexText: false)
                    }
                }
            } catch {
                streamError = InferenceError.from(error)
            }

            let cancelled = Task.isCancelled || streamError == .cancelled
            if streamError != nil {
                let changes = accumulator.finishAbruptly()
                emit(.streaming(messageID: assistant.id, changes: changes))
            }
            assistant.blocks = accumulator.blocks
            assistant.metrics = accumulator.metrics
            assistant.toolCalls = cancelled ? [] : accumulator.finalizeToolCalls()
            assistant.modelID = accumulator.model ?? request.modelID
            if let error = streamError {
                assistant.state = cancelled ? .stopped : .failed(error.localizedDescription)
            } else {
                assistant.state = .complete
            }
            var turnStats = AgenticTotals.TurnStats(
                promptTokens: assistant.metrics?.promptTokens,
                completionTokens: assistant.metrics?.generatedTokens,
                promptMs: assistant.metrics?.serverPromptMs ?? assistant.metrics?.ttftMs,
                generationMs: assistant.metrics?.serverPredictedMs ?? assistant.metrics?.clientGenerationMs
            )
            tree.upsert(assistant)
            leafID = assistant.id

            if streamError != nil || assistant.toolCalls.isEmpty || request.tools.isEmpty {
                if totals.turns > 0 {
                    totals.turns += 1
                    totals.perTurn.append(turnStats)
                    assistant.metrics?.agentic = totals
                    tree.upsert(assistant)
                }
                try? await store.save(assistant, workspaceID: workspaceID, indexText: true)
                emit(.messageUpdated(assistant))
                conversation.currentLeafID = leafID
                conversation.updatedAt = Date()
                conversation.preview = assistant.preview.isEmpty ? conversation.preview : assistant.preview
                try? await store.save(conversation)
                emit(.conversationUpdated(conversation))
                if streamError == nil, let titled = await titleIfNeeded(conversation, path: tree.path(to: leafID)) {
                    conversation = titled
                    try? await store.save(conversation)
                    emit(.conversationUpdated(conversation))
                }
                return cancelled ? nil : streamError
            }

            // Tool calls: ask, run, append results, go again.
            try? await store.save(assistant, workspaceID: workspaceID, indexText: true)
            emit(.messageUpdated(assistant))
            var toolMs: Double = 0
            for index in assistant.toolCalls.indices {
                if Task.isCancelled { break }
                var call = assistant.toolCalls[index]
                guard let tool = request.tools.first(where: { $0.name == call.name }) else {
                    call.status = .failed
                    call.errorMessage = call.name == ToolCall.invalidCallName
                        ? "Your tool call couldn't be read: \(call.arguments.prefix(300)). Call one tool by its name with JSON arguments that match its parameters."
                        : ToolError.unknownTool(call.name).localizedDescription + " Available tools: " + request.tools.map(\.name).joined(separator: ", ") + "."
                    assistant.toolCalls[index] = call
                    leafID = await appendToolResult(.text(call.errorMessage!, isError: true), for: call, parent: leafID, tree: &tree, conversation: conversation)
                    continue
                }
                call.sourceLabel = tool.sourceLabel
                var result: ToolResult
                let decision: PermissionDecision
                call.status = .awaitingPermission
                assistant.toolCalls[index] = call
                emit(.messageUpdated(assistant))
                let permission = ToolPermissionRequest(workspaceID: workspaceID, conversationID: conversation.id, call: call, tool: tool)
                emit(.toolPermissionRequested(permission))
                decision = await delegate.requestPermission(permission)

                if !decision.allows || Task.isCancelled {
                    call.status = Task.isCancelled ? .cancelled : .denied
                    result = .text(Task.isCancelled ? "Cancelled." : "The user denied this tool call.", isError: true)
                } else {
                    call.status = .running
                    call.startedAt = Date()
                    assistant.toolCalls[index] = call
                    emit(.messageUpdated(assistant))
                    let started = MonotonicClock.now()
                    let assistantID = assistant.id
                    let callID = call.id
                    let emit = self.emit
                    let context = ToolExecutionContext(
                        workspaceID: workspaceID,
                        conversationID: conversation.id,
                        workingDirectory: options.workingDirectory,
                        timeout: options.toolTimeout,
                        onProgress: { fraction, message in
                            emit(.toolProgress(messageID: assistantID, callID: callID, fraction: fraction, message: message))
                        }
                    )
                    result = await toolRouter.execute(tool, call: call, context: context)
                    let elapsed = (MonotonicClock.now() - started) * 1000
                    toolMs += elapsed
                    call.durationMs = elapsed
                    call.status = Task.isCancelled ? .cancelled : (result.isError ? .failed : .completed)
                    if result.isError { call.errorMessage = result.textForModel }
                }
                assistant.toolCalls[index] = call
                tree.upsert(assistant)
                emit(.messageUpdated(assistant))
                try? await store.append(ToolCallLogEntry(
                    workspaceID: workspaceID,
                    conversationID: conversation.id,
                    toolKey: tool.key,
                    toolName: tool.name,
                    sourceLabel: tool.sourceLabel,
                    arguments: call.arguments,
                    decision: decision,
                    resultPreview: String(result.textForModel.prefix(500)),
                    isError: result.isError,
                    durationMs: call.durationMs
                ))
                leafID = await appendToolResult(result, for: call, parent: leafID, tree: &tree, conversation: conversation)
            }
            try? await store.save(assistant, workspaceID: workspaceID, indexText: false)

            totals.turns += 1
            totals.toolCalls += assistant.toolCalls.count
            totals.toolMs += toolMs
            turnStats.toolMs = toolMs
            totals.perTurn.append(turnStats)
            conversation.currentLeafID = leafID
            try? await store.save(conversation)
            emit(.conversationUpdated(conversation))

            if Task.isCancelled {
                return nil
            }
            if turn >= options.maxAgenticTurns {
                emit(.continueRequested(turns: turn))
                guard await delegate.requestContinue(conversationID: conversation.id, turns: turn) else {
                    if let id = lastAssistantID, var last = tree[id] {
                        last.metrics?.agentic = totals
                        tree.upsert(last)
                        try? await store.save(last, workspaceID: workspaceID, indexText: true)
                        emit(.messageUpdated(last))
                    }
                    return nil
                }
                turn = 0
            }
            if let steering = await delegate.takeSteeringMessage(conversationID: conversation.id), !steering.isEmpty {
                let message = Message(conversationID: conversation.id, parentID: leafID, role: .user, blocks: [.text(steering)])
                tree.upsert(message)
                try? await store.save(message, workspaceID: workspaceID, indexText: true)
                emit(.messageAdded(message))
                leafID = message.id
            }
        }
    }

    private func appendToolResult(_ result: ToolResult, for call: ToolCall, parent: UUID, tree: inout MessageTree, conversation: Conversation) async -> UUID {
        let message = Message(
            conversationID: conversation.id,
            parentID: parent,
            role: .tool,
            blocks: [.text(result.textForModel)],
            toolCallID: call.id,
            toolResult: result
        )
        tree.upsert(message)
        try? await store.save(message, workspaceID: request.workspaceID, indexText: false)
        emit(.messageAdded(message))
        return message.id
    }

    private func titleIfNeeded(_ conversation: Conversation, path: [Message]) async -> Conversation? {
        guard conversation.isUntitled, let mode = request.options.titleMode else { return nil }
        guard let firstUser = path.first(where: { $0.role == .user }) else { return nil }
        var updated = conversation
        switch mode {
        case .firstLine:
            updated.title = ConversationTitle.fromFirstLine(firstUser.text.isEmpty ? (firstUser.attachments.first?.name ?? "") : firstUser.text)
        case .llm:
            let assistantText = path.last(where: { $0.role == .assistant })?.text ?? ""
            if let title = await ChatEngine.generateTitle(
                provider: provider,
                model: request.modelID,
                prompt: request.options.titlePrompt,
                userText: firstUser.text,
                assistantText: assistantText,
                thinkingTemplate: request.settings.thinkingTemplate
            ) {
                updated.title = title
            } else {
                updated.title = ConversationTitle.fromFirstLine(firstUser.text)
            }
        }
        return updated.title == conversation.title ? nil : updated
    }
}

// MARK: - Fitting the context

extension GenerationRun {
    func assemblerOptions(_ conversation: Conversation) -> PromptAssembler.Options {
        PromptAssembler.Options(
            systemPrompt: request.settings.systemPrompt,
            includeReasoning: true,
            supportsVision: request.supportsVision,
            pdfAsImages: request.options.pdfAsImages,
            shortenToolResultsBefore: conversation.toolResultsShortenedBefore
        )
    }

    func estimatedTokens(leafID: UUID, tree: MessageTree, conversation: Conversation) -> Int {
        let path = PromptAssembler.requestPath(tree.path(to: leafID))
        return ContextEstimate.tokens(messages: PromptAssembler.messages(path: path, options: assemblerOptions(conversation)), tools: request.tools)
    }

    /// Keeps the next request under 75% of the budget: first the output of all but the last three
    /// tool results is left out, then, if that isn't enough, the model summarizes the conversation
    /// and the summary replaces it in later requests.
    func fitContext(budget: Int, leafID: inout UUID, tree: inout MessageTree, conversation: inout Conversation) async {
        let limit = budget * 3 / 4
        guard estimatedTokens(leafID: leafID, tree: tree, conversation: conversation) > limit else { return }

        // 1. Shorten old tool results. The cut only moves forward.
        let toolMessages = PromptAssembler.requestPath(tree.path(to: leafID)).filter { $0.role == .tool }
        if toolMessages.count > 3 {
            let cutoff = toolMessages[toolMessages.count - 3].createdAt
            if cutoff > (conversation.toolResultsShortenedBefore ?? .distantPast) {
                conversation.toolResultsShortenedBefore = cutoff
                try? await store.save(conversation)
                emit(.conversationUpdated(conversation))
            }
        }
        guard estimatedTokens(leafID: leafID, tree: tree, conversation: conversation) > limit,
              let prompt = request.options.compactionPrompt else { return }

        // 2. Summarize.
        let path = PromptAssembler.requestPath(tree.path(to: leafID))
        var messages = PromptAssembler.messages(path: path, options: assemblerOptions(conversation))
        messages.append(.text(.user, prompt))
        var summary = Message(conversationID: conversation.id, parentID: leafID, role: .user, state: .streaming, compaction: true)
        tree.upsert(summary)
        try? await store.save(summary, workspaceID: request.workspaceID, indexText: false)
        emit(.messageAdded(summary))

        let chatRequest = ChatRequest(model: request.modelID, messages: messages, settings: request.settings, tools: [], supportsVision: request.supportsVision)
        var accumulator = StreamAccumulator(splitter: ReasoningSplitter(settings: request.settings, enabled: !request.options.disableReasoningParsing))
        var failure: String?
        do {
            for try await event in provider.stream(chatRequest) {
                if Task.isCancelled { throw CancellationError() }
                _ = accumulator.apply(event)
            }
        } catch {
            failure = InferenceError.from(error).localizedDescription
        }
        let text = accumulator.currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        if let failure {
            summary.state = .failed(failure)
        } else if text.isEmpty {
            summary.state = .failed("The model wrote an empty summary.")
        } else {
            // A summary written right after a new request keeps that request word for word: small
            // models lose track of the task when only a paraphrase is left.
            var body = request.options.compactionSummaryPrefix + text
            if let latest = tree[path.last?.id ?? leafID], latest.role == .user, latest.compaction != true, !latest.text.isEmpty {
                body += "\n\nThe user's latest message:\n" + latest.text
            }
            summary.blocks = [.text(body)]
            summary.state = .complete
            leafID = summary.id
            conversation.currentLeafID = summary.id
            try? await store.save(conversation)
            emit(.conversationUpdated(conversation))
        }
        tree.upsert(summary)
        try? await store.save(summary, workspaceID: request.workspaceID, indexText: summary.state == .complete)
        emit(.messageUpdated(summary))
    }
}

extension ToolCall {
    /// The name on-device providers give a tool call they couldn't parse; the engine answers it
    /// with an error so the model can try again.
    public static let invalidCallName = "__invalid_tool_call"
}
