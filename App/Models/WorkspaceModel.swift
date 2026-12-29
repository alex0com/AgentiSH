import AgentCore
import AgentLinux
import AgentMCP
import AgentPrompt
import AgentTools
import Observation
import SwiftUI

/// One project: its folder, model, tasks, settings, tools and tool permissions. A model change
/// makes a new `WorkspaceModel` (see `AppModel.changeModel`).
@MainActor
@Observable
final class WorkspaceModel {
    let app: AppModel
    private(set) var workspace: Workspace
    private(set) var connection: ServerConnection
    private(set) var status: ServerStatus = .unknown
    private(set) var capabilities = ServerCapabilities()
    private(set) var conversations: [Conversation] = []
    private(set) var grants: [ToolGrant] = []
    private(set) var availableTools: [ToolDefinition] = []
    private(set) var hasLoadedConversations = false

    /// Tool calls waiting for Allow/Deny, by call ID.
    private(set) var pendingPermissions: [String: ToolPermissionRequest] = [:]
    @ObservationIgnored private var permissionContinuations: [String: CheckedContinuation<PermissionDecision, Never>] = [:]
    /// The agentic loop reached its turn limit and asks whether to continue.
    private(set) var pendingContinue: (conversationID: UUID, turns: Int)?
    @ObservationIgnored private var continueContinuation: CheckedContinuation<Bool, Never>?

    @ObservationIgnored private(set) var controllers: [UUID: ChatController] = [:]
    @ObservationIgnored private(set) var engine: ChatEngine!
    /// The agent's built-in tools for this project's folder.
    @ObservationIgnored private(set) var agentTools: AgentToolSource!
    @ObservationIgnored private var engineRebuildPending = false
    @ObservationIgnored private var statusTask: Task<Void, Never>?
    @ObservationIgnored private var saveTask: Task<Void, Never>?

    init(app: AppModel, workspace: Workspace, connection: ServerConnection) {
        self.app = app
        self.workspace = workspace
        self.connection = connection
        rebuildEngine()
    }

    // MARK: Lifecycle

    func start() {
        Task { await reloadConversations() }
        Task { await reloadGrants() }
        Task { await refreshAvailableTools() }
        startStatusPolling()
        markOpened()
    }

    /// Stops every running reply in this workspace (on-device models when the app leaves the
    /// screen).
    func stopAllGenerations() {
        for controller in controllers.values where controller.isGenerating {
            controller.stop()
        }
    }

    func stop() {
        statusTask?.cancel()
        statusTask = nil
        Task { await engine.cancelAll() }
    }

    func markOpened() {
        workspace.lastOpenedAt = Date()
        persistWorkspaceSoon()
    }

    private func rebuildEngine() {
        let container = app.container(for: workspace)
        agentTools = AgentToolSource(
            runner: ContainerCommandRunner(container: container),
            paths: paths,
            system: container.system,
            limits: connection.isOnDevice ? .onDevice : .remote,
            state: app.toolState,
            profile: promptProfile,
            prompts: app.prompts
        )
        engine = ChatEngine(store: app.database, toolRouter: ToolRouter(providers: [agentTools, app.mcpHost]), delegate: self)
    }

    // MARK: Project

    /// The project's folder, on the device and in its Linux.
    var paths: GuestPaths { app.paths(for: workspace) }

    /// The project's Linux.
    var container: LinuxContainer { app.container(for: workspace) }

    var permissionMode: AgentPermissionMode { workspace.permissionMode ?? .ask }

    /// The prompt set: the project's choice, or compact for on-device models and full for servers.
    var promptProfile: PromptProfile { workspace.promptProfile ?? .automatic(isOnDevice: connection.isOnDevice) }

    /// Chooses the prompt set (`nil` = automatic); tool descriptions change with it.
    func setPromptProfile(_ profile: PromptProfile?) {
        updateWorkspace { $0.promptProfile = profile }
        promptsChanged()
    }

    /// The prompt library or set changed: tool descriptions are rebuilt when no reply runs.
    func promptsChanged() {
        if controllers.values.allSatisfy({ !$0.isGenerating }) { rebuildEngine() } else { engineRebuildPending = true }
    }

    /// The agent's system prompt, from the project's prompt set: what the project's Linux is and how
    /// to work, the project's files, and its `AGENT.md`. Settings' own system prompt is added after it.
    func agentSystemPrompt(adding custom: String?) -> String {
        // Setup learns the release's full name; the tools describe the system with it from then on.
        if container.system != agentTools.system || promptProfile != agentTools.profile {
            promptsChanged()
        }
        let folder = paths.projectHost
        let fileManager = FileManager.default
        try? fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        let entries = ((try? fileManager.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey])) ?? [])
            .filter { $0.lastPathComponent != ".DS_Store" }
            .map { url in url.lastPathComponent + (((try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false) ? "/" : "") }
            .sorted()
        let profile = promptProfile
        let context = AgentPrompts.context(
            projectName: displayName,
            projectPath: paths.projectGuest,
            system: container.system,
            listing: entries,
            instructions: ProjectInstructions.load(from: folder, limit: profile == .compact ? 2_000 : 32_000),
            model: workspace.modelID,
            device: UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
        )
        var prompt: String
        do {
            prompt = try app.prompts.systemPrompt(profile, context: context)
        } catch {
            // An edited section that doesn't render: say which, and use the built-in prompts.
            app.showError(error.localizedDescription)
            prompt = (try? PromptLibrary().systemPrompt(profile, context: context)) ?? ""
        }
        if let custom = custom?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            prompt += "\n\n" + custom
        }
        return prompt
    }

    /// The context the agent may fill before old tool results are shortened and the task is
    /// summarized. On this device: the model's context, at most 16K tokens (8K with little memory).
    var contextBudgetTokens: Int? {
        if connection.isOnDevice {
            let modelContext = app.onDevice.installedModel(workspace.modelID)?.config.contextLength ?? 8192
            let cap = app.onDevice.availableMemory > 5_000_000_000 ? 16_384 : 8_192
            return min(modelContext, cap)
        }
        return contextLength
    }

    /// Settings for an agent request: the effective settings with the agent's system prompt.
    /// Thinking stays as the model and the user set it: small models need it to plan their steps.
    func agentSettings(for conversation: Conversation?) throws -> EffectiveSettings {
        var settings = try effectiveSettings(for: conversation)
        settings.systemPrompt = agentSystemPrompt(adding: settings.systemPrompt)
        return settings
    }

    /// Options for a generation in this project.
    func generationOptions() -> GenerationOptions {
        var options = GenerationOptions(settings: app.settings, workingDirectory: paths.projectGuest)
        options.contextBudgetTokens = contextBudgetTokens
        let profile = promptProfile
        options.compactionPrompt = (try? app.prompts.utility("compaction", profile: profile)) ?? AgentPrompts.compaction
        options.compactionSummaryPrefix = app.prompts.compactionSummaryPrefix(profile)
        return options
    }

    /// The server was edited (same ID, new values).
    func connectionChanged(_ updated: ServerConnection) {
        connection = updated
        if controllers.values.allSatisfy({ !$0.isGenerating }) {
            rebuildEngine()
        } else {
            engineRebuildPending = true
        }
        Task { await refreshStatus() }
    }

    /// Another part of the app saved this workspace (for example the Models list re-listed it).
    func workspaceChangedElsewhere(_ updated: Workspace) {
        workspace.isListed = updated.isListed
        workspace.sortIndex = updated.sortIndex
        workspace.linux = updated.linux
    }

    func settingsChanged() {
        for controller in controllers.values { controller.rebuildTranscript() }
    }

    // MARK: Derived

    var displayName: String { workspace.displayName }

    /// Server setting first, then what the model list says; unknown counts as yes, and the server
    /// answers with an error if the model can't take images.
    var supportsVision: Bool {
        connection.supportsImages ?? capabilities.model(id: workspace.modelID)?.supportsVision ?? true
    }

    var supportsTools: Bool {
        connection.supportsTools ?? true
    }

    /// The Thinking menu: the chat template's options, or the standard levels.
    var thinkingMenu: ThinkingMenu { ThinkingMenu(template: workspace.thinkingTemplate) }

    var apiKey: String? { app.apiKey(for: connection) }

    var contextLength: Int? { capabilities.contextLength(for: workspace.modelID) }

    /// The server is reachable but doesn't list this model (any more).
    var isModelMissing: Bool {
        capabilities.reachable && !capabilities.models.isEmpty && capabilities.model(id: workspace.modelID) == nil
    }

    func effectiveSettings(for conversation: Conversation?) throws -> EffectiveSettings {
        try SettingsResolver(
            connection: connection,
            workspace: workspace.overrides,
            chat: conversation?.overrides ?? SettingsOverrides(),
            thinkingTemplate: workspace.thinkingTemplate
        ).resolve()
    }

    func toolSelection(for conversation: Conversation?) -> ToolSelection {
        conversation?.tools ?? workspace.tools
    }

    func tools(for conversation: Conversation?) async -> [ToolDefinition] {
        guard supportsTools else { return [] }
        let selection = toolSelection(for: conversation)
        var all: [ToolDefinition] = await agentTools.tools(for: selection)
        if !selection.mcpServerIDs.isEmpty {
            await app.mcpHost.ensureConnected(selection.mcpServerIDs)
            all += await app.mcpHost.tools(for: selection)
        }
        all = all.filter { !selection.disabledToolKeys.contains($0.key) }
        return ToolDefinition.assignWireNames(all)
    }

    /// Refreshes the tool list shown in Settings for this model.
    func refreshAvailableTools() async {
        var selection = workspace.tools
        selection.disabledToolKeys = []
        var all: [ToolDefinition] = AgentToolSource.definitions(for: container.system, profile: promptProfile, prompts: app.prompts)
        if !selection.mcpServerIDs.isEmpty { all += await app.mcpHost.tools(for: selection) }
        availableTools = all
    }

    // MARK: Server status

    private func startStatusPolling() {
        statusTask?.cancel()
        statusTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.refreshStatus()
                let interval: Double = self.status.isOnline ? 30 : 8
                try? await Task.sleep(for: .seconds(interval))
            }
        }
    }

    func refreshStatus() async {
        if engineRebuildPending, controllers.values.allSatisfy({ !$0.isGenerating }) {
            engineRebuildPending = false
            rebuildEngine()
        }
        let result = await ServerProbe(connection: connection, apiKey: apiKey).probe()
        status = result.status
        if result.capabilities.reachable {
            capabilities = result.capabilities
        }
    }

    // MARK: Conversations

    func reloadConversations() async {
        conversations = (try? await app.database.conversations(workspaceID: workspace.id)) ?? []
        hasLoadedConversations = true
    }

    func conversation(_ id: UUID) -> Conversation? {
        conversations.first { $0.id == id }
    }

    /// Returns an empty chat to type into, reusing an existing empty one.
    func newConversation() -> Conversation {
        if let empty = conversations.first(where: { $0.currentLeafID == nil && $0.isUntitled }) {
            return empty
        }
        let conversation = Conversation(workspaceID: workspace.id)
        conversations.insert(conversation, at: 0)
        Task {
            try? await app.database.save(conversation)
            await app.reloadCounts()
        }
        return conversation
    }

    func update(_ conversation: Conversation) {
        if let index = conversations.firstIndex(where: { $0.id == conversation.id }) {
            conversations[index] = conversation
        } else if !conversation.isDeleted {
            conversations.insert(conversation, at: 0)
        }
        conversations.sort { $0.updatedAt > $1.updatedAt }
    }

    func save(_ conversation: Conversation) {
        update(conversation)
        controllers[conversation.id]?.conversationChanged(conversation)
        Task { try? await app.database.save(conversation) }
    }

    func rename(_ id: UUID, to title: String) {
        guard var conversation = conversation(id) else { return }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        conversation.title = trimmed.isEmpty ? Conversation.untitled : trimmed
        save(conversation)
    }

    func togglePin(_ id: UUID) {
        guard var conversation = conversation(id) else { return }
        conversation.isPinned.toggle()
        save(conversation)
        Haptics.tap()
    }

    /// Moves chats to Recently Deleted, with an Undo toast.
    func delete(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        for id in ids {
            if let controller = controllers[id], controller.isGenerating { controller.stop() }
        }
        let now = Date()
        let removed = conversations.filter { ids.contains($0.id) }.map { conversation -> Conversation in
            var copy = conversation
            copy.deletedAt = now
            return copy
        }
        conversations.removeAll { ids.contains($0.id) }
        for id in ids { controllers[id] = nil }
        if let last = workspace.lastConversationID, ids.contains(last) {
            workspace.lastConversationID = nil
            persistWorkspaceSoon()
        }
        let database = app.database
        Task {
            try? await database.softDelete(conversationIDs: Array(ids), at: now)
            app.conversationsDeleted(removed)
        }
        let count = removed.count
        app.toast = Toast(
            message: count == 1 ? "Deleted “\(removed.first?.title ?? "chat")”" : "Deleted \(count) chats",
            actionTitle: "Undo",
            action: { [weak self] in
                guard let self else { return }
                Task { await self.app.recover(ids) }
            }
        )
    }

    func controller(for id: UUID) -> ChatController? {
        if let existing = controllers[id] { return existing }
        guard let conversation = conversation(id) else { return nil }
        let controller = ChatController(conversation: conversation, workspace: self)
        controllers[id] = controller
        return controller
    }

    func conversationOpened(_ id: UUID) {
        guard workspace.lastConversationID != id else { return }
        workspace.lastConversationID = id
        persistWorkspaceSoon()
    }

    // MARK: Settings for this model

    func updateWorkspace(_ change: (inout Workspace) -> Void) {
        change(&workspace)
        persistWorkspaceSoon()
        for controller in controllers.values { controller.settingsDidChange() }
    }

    private func persistWorkspaceSoon() {
        saveTask?.cancel()
        let snapshot = workspace
        saveTask = Task { [app] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            await app.saveWorkspace(snapshot)
        }
    }

    // MARK: Tool permissions

    func reloadGrants() async {
        grants = (try? await app.database.toolGrants(workspaceID: workspace.id)) ?? []
    }

    func resolvePermission(callID: String, decision: PermissionDecision) {
        guard let request = pendingPermissions.removeValue(forKey: callID) else { return }
        switch decision {
        case .alwaysTool:
            addGrant(ToolGrant(workspaceID: workspace.id, scope: .tool, target: request.tool.key, label: request.tool.name))
        case .alwaysServer:
            addGrant(ToolGrant(workspaceID: workspace.id, scope: .server, target: request.tool.sourceID, label: request.tool.sourceName))
        default:
            break
        }
        Haptics.tap()
        permissionContinuations.removeValue(forKey: callID)?.resume(returning: decision)
        controllers[request.conversationID]?.permissionResolved()
    }

    private func addGrant(_ grant: ToolGrant) {
        grants.append(grant)
        Task { try? await app.database.save(grant) }
    }

    func revokeGrant(_ grant: ToolGrant) {
        grants.removeAll { $0.id == grant.id }
        Task { try? await app.database.deleteGrant(id: grant.id) }
    }

    func resolveContinue(_ shouldContinue: Bool) {
        pendingContinue = nil
        continueContinuation?.resume(returning: shouldContinue)
        continueContinuation = nil
    }

    /// Denies everything waiting for this conversation (used when a generation is stopped).
    func cancelPending(conversationID: UUID) {
        for (id, request) in pendingPermissions where request.conversationID == conversationID {
            resolvePermission(callID: id, decision: .deny)
        }
        if pendingContinue?.conversationID == conversationID { resolveContinue(false) }
    }

    func pendingPermissions(for conversationID: UUID) -> [ToolPermissionRequest] {
        pendingPermissions.values.filter { $0.conversationID == conversationID }.sorted { $0.call.id < $1.call.id }
    }

    // MARK: Sampling for MCP servers

    func sample(_ request: MCPSamplingRequest) async throws -> String {
        var messages: [ChatMessage] = []
        if let system = request.systemPrompt { messages.append(.text(.system, system)) }
        for message in request.messages {
            messages.append(.text(message.role == "assistant" ? .assistant : .user, message.text))
        }
        var settings = try effectiveSettings(for: nil)
        settings.sampling[.maxTokens] = ResolvedValue(value: .int(request.maxTokens), source: .connection)
        if let temperature = request.temperature {
            settings.sampling[.temperature] = ResolvedValue(value: .double(temperature), source: .connection)
        }
        let provider = ProviderFactory.make(connection: connection, apiKey: apiKey)
        var accumulator = StreamAccumulator(splitter: ReasoningSplitter(settings: settings))
        for try await event in provider.stream(ChatRequest(model: workspace.modelID, messages: messages, settings: settings)) {
            _ = accumulator.apply(event)
        }
        return accumulator.currentText
    }
}

// MARK: - AgenticDelegate

extension WorkspaceModel: AgenticDelegate {
    func requestPermission(_ request: ToolPermissionRequest) async -> PermissionDecision {
        if Self.allowsWithoutAsking(request.tool, mode: permissionMode) || grants.contains(where: { $0.covers(request.tool) }) {
            return .allowOnce
        }
        return await withCheckedContinuation { continuation in
            pendingPermissions[request.call.id] = request
            permissionContinuations[request.call.id] = continuation
            controllers[request.conversationID]?.permissionRequested(request)
            Haptics.warning()
        }
    }

    /// Reading needs no permission; file edits and everything else follow the project's mode.
    nonisolated static func allowsWithoutAsking(_ tool: ToolDefinition, mode: AgentPermissionMode) -> Bool {
        if tool.readOnlyHint == true { return true }
        switch mode {
        case .allowAll: return true
        case .allowEdits: return tool.sourceID == AgentToolSource.sourceID && [AgentToolSource.Name.writeFile.rawValue, AgentToolSource.Name.editFile.rawValue].contains(tool.originalName)
        case .ask: return false
        }
    }

    func requestContinue(conversationID: UUID, turns: Int) async -> Bool {
        await withCheckedContinuation { continuation in
            continueContinuation?.resume(returning: false)
            continueContinuation = continuation
            pendingContinue = (conversationID, turns)
        }
    }

    func takeSteeringMessage(conversationID: UUID) async -> String? {
        controllers[conversationID]?.takeSteeringMessage()
    }
}
