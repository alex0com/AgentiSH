import AgentCore
import AgentLinux
import AgentLocal
import AgentMCP
import AgentPrompt
import AgentTools
import Observation
import SwiftUI

/// A short message shown at the bottom of the screen, optionally with an action (Undo).
struct Toast: Identifiable, Equatable {
    let id = UUID()
    var message: String
    var actionTitle: String?
    var action: (@MainActor () -> Void)?
    var isError = false

    static func == (lhs: Toast, rhs: Toast) -> Bool { lhs.id == rhs.id }
}

/// What the app knows about a server right now.
struct ServerState: Equatable {
    var status: ServerStatus = .unknown
    var capabilities = ServerCapabilities()
    var checkedAt: Date?
}

/// App-wide state shared by every window: storage, servers, workspaces (one per server and
/// model), MCP servers and settings.
@MainActor
@Observable
final class AppModel {
    static let shared = AppModel()

    let database: AppDatabase
    let secrets: KeychainSecretStore
    let settingsStore = SettingsStore()
    let mcpHost: MCPHost
    let interactions = InteractionCenter()
    /// Models that run on this device (MLX).
    let onDevice = OnDeviceLibrary()
    /// Every project's Linux container.
    let linux: LinuxContainers
    /// Keeps Linux running in the background while it sets up or runs.
    let backgroundLocation = BackgroundLocation()
    /// Tool state for the whole session (whether package indexes were updated).
    let toolState = AgentToolState()
    /// The built-in prompts with the user's edits (Settings → Prompts).
    private(set) var prompts = PromptLibrary()
    @ObservationIgnored private let mcpBridge: MCPDelegateBridge

    private(set) var connections: [ServerConnection] = []
    /// All workspaces, listed or not.
    private(set) var workspaces: [Workspace] = []
    private(set) var conversationCounts: [UUID: Int] = [:]
    private(set) var deletedConversations: [Conversation] = []
    private(set) var servers: [UUID: ServerState] = [:]
    private(set) var mcpServers: [MCPServerConfig] = []
    private(set) var mcpStates: [UUID: MCPServerState] = [:]
    private(set) var isLoaded = false
    var startupError: String?
    var toast: Toast?

    @ObservationIgnored private var workspaceModels: [UUID: WorkspaceModel] = [:]
    @ObservationIgnored private var terminals: [UUID: TerminalSession] = [:]
    @ObservationIgnored private var pollTask: Task<Void, Never>?

    var settings: AppSettings { settingsStore.settings }

    private init() {
        let secrets = KeychainSecretStore()
        self.secrets = secrets
        do {
            database = try AppDatabase.open(at: AppDatabase.defaultURL())
        } catch {
            startupError = "Couldn't open the database: \(error.localizedDescription). Chats won't be saved."
            database = try! AppDatabase.inMemory()
        }
        linux = LinuxContainers(projectsDirectory: Self.projectsDirectoryURL)
        let bridge = MCPDelegateBridge()
        mcpBridge = bridge
        mcpHost = MCPHost(secrets: secrets, delegate: bridge)
        bridge.app = self
        Haptics.isEnabled = settingsStore.settings.haptics
        OnDeviceProvider.register()
        linux.onEnvironmentChange = { [weak self] id, environment in
            guard let self, var workspace = self.workspace(id) else { return }
            workspace.linux = environment
            Task { await self.saveWorkspace(workspace) }
        }
        linux.projectName = { [weak self] id in self?.workspace(id)?.displayName }
        NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.linux.reclaimMemory() }
        }
        backgroundLocation.setEnabled(settingsStore.settings.keepLinuxRunningInBackground)
        backgroundLocation.onBackgroundKeepAliveChange = { [weak self] in self?.backgroundKeepAliveChanged() }
        BackgroundActivity.shared.onIdleInBackground = { [weak self] in self?.suspendLinuxInBackground() }
        // UI tests turn it off: the location permission alert would cover the app.
        if ProcessInfo.processInfo.environment["LOCALAGENT_NO_BACKGROUND_LOCATION"] == nil {
            observeLinuxActivity()
        }
        Task { await load() }
    }

    func load() async {
        do {
            connections = try await database.connections()
            workspaces = try await database.workspaces()
            conversationCounts = try await database.conversationCounts()
            deletedConversations = try await database.allDeletedConversations()
            mcpServers = try await database.mcpServers()
            prompts = PromptLibrary(stored: try await database.promptEntries())
        } catch {
            startupError = error.localizedDescription
        }
        await ensureOnDeviceConnection()
        await mcpHost.setHandshakeTimeout(settings.mcpHandshakeTimeoutSeconds)
        await mcpHost.update(servers: mcpServers)
        observeMCP()
        isLoaded = true
        let keepDays = settings.keepDeletedDays
        let retention = settings.toolLogRetentionDays
        Task.detached(priority: .background) { [database] in
            _ = try? await database.purgeDeleted(before: Date().addingTimeInterval(-Double(keepDays) * 86_400))
            try? await database.pruneToolLog(before: Date().addingTimeInterval(-Double(retention) * 86_400))
        }
        startPolling()
    }

    private func observeMCP() {
        Task { [weak self] in
            guard let stream = await self?.mcpHost.observe() else { return }
            for await states in stream {
                guard let self else { return }
                self.mcpStates = Dictionary(uniqueKeysWithValues: states.map { ($0.id, $0) })
            }
        }
    }

    // MARK: App lifecycle

    func scenePhaseChanged(_ phase: ScenePhase) {
        switch phase {
        case .active:
            linux.resume()
            backgroundLocation.reconcile()
            startPolling()
        case .background:
            pollTask?.cancel()
            pollTask = nil
            // iOS doesn't let apps use the GPU in the background, so on-device replies stop
            // here; the reply shows as stopped, with Continue and Retry.
            for model in workspaceModels.values where model.connection.isOnDevice {
                model.stopAllGenerations()
            }
            BackgroundActivity.shared.appMovedToBackground()
            // Linux keeps running while a reply does (its commands need it), then stops until the
            // app is back, unless background location keeps the app running.
            if BackgroundActivity.shared.isIdle {
                suspendLinuxInBackground()
            }
        default:
            break
        }
    }

    private func suspendLinuxInBackground() {
        guard UIApplication.shared.applicationState == .background, !backgroundLocation.isKeepingBackgroundAlive else { return }
        linux.suspend()
    }

    private func backgroundKeepAliveChanged() {
        if backgroundLocation.isKeepingBackgroundAlive {
            linux.resume()
        } else if BackgroundActivity.shared.isIdle {
            suspendLinuxInBackground()
        }
    }

    /// Background location runs while a container sets up, boots or runs.
    private func observeLinuxActivity() {
        let isActive = withObservationTracking {
            switch linux.machineOwner?.state {
            case .installing, .booting, .running: true
            default: false
            }
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeLinuxActivity() }
        }
        backgroundLocation.updateContainerActive(isActive)
    }

    // MARK: Server status

    private func startPolling() {
        guard isLoaded, pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.refreshAllServers()
                let anyOffline = self.servers.values.contains { !$0.status.isOnline }
                try? await Task.sleep(for: .seconds(anyOffline ? 10 : 30))
            }
        }
    }

    func refreshAllServers() async {
        await withTaskGroup(of: Void.self) { group in
            for connection in connections {
                group.addTask { await self.refreshServer(connection.id) }
            }
        }
    }

    func refreshServer(_ connectionID: UUID) async {
        guard let connection = connection(connectionID) else { return }
        let result = await ServerProbe(connection: connection, apiKey: apiKey(for: connection)).probe()
        var state = servers[connectionID] ?? ServerState()
        state.status = result.status
        if result.capabilities.reachable { state.capabilities = result.capabilities }
        state.checkedAt = Date()
        servers[connectionID] = state
    }

    func serverState(_ connectionID: UUID) -> ServerState {
        servers[connectionID] ?? ServerState()
    }

    // MARK: On-device models

    /// The built-in "server" for models that run on this device.
    var onDeviceConnection: ServerConnection? {
        connections.first(where: \.isOnDevice)
    }

    /// Servers in list order: this device first, then the servers the user added.
    var orderedConnections: [ServerConnection] {
        connections.filter(\.isOnDevice) + networkConnections
    }

    /// Network servers the user added (not the built-in on-device one).
    var networkConnections: [ServerConnection] {
        connections.filter { !$0.isOnDevice }
    }

    var isGeneratingOnDevice: Bool {
        workspaceModels.values.contains { model in
            model.connection.isOnDevice && model.controllers.values.contains(where: \.isGenerating)
        }
    }

    /// Creates the on-device server the first time the app runs.
    private func ensureOnDeviceConnection() async {
        guard onDeviceConnection == nil else { return }
        let name = UIDevice.current.userInterfaceIdiom == .pad ? "On This iPad" : "On This iPhone"
        let connection = ServerConnection.onDevice(name: name)
        try? await database.save(connection)
        connections.insert(connection, at: 0)
    }

    /// Opens a downloaded model and, the first time, reads its thinking switch from the chat
    /// template that came with it.
    private func prepareOnDeviceWorkspace(_ workspace: Workspace) {
        guard workspace.thinkingTemplate == nil,
              connection(workspace.connectionID)?.isOnDevice == true else { return }
        Task {
            guard let template = await onDevice.thinkingTemplate(for: workspace.modelID) else { return }
            if let model = workspaceModels[workspace.id] {
                model.updateWorkspace { $0.thinkingTemplate = template }
            } else if var stored = self.workspace(workspace.id) {
                stored.thinkingTemplate = template
                await saveWorkspace(stored)
            }
        }
    }

    // MARK: Connections (servers)

    func connection(_ id: UUID) -> ServerConnection? {
        connections.first { $0.id == id }
    }

    func apiKey(for connection: ServerConnection) -> String? {
        connection.apiKeyRef.flatMap { secrets.secret(for: $0) }
    }

    @discardableResult
    func saveConnection(_ connection: ServerConnection, apiKey: String? = nil) async -> ServerConnection {
        var updated = connection
        updated.updatedAt = Date()
        if let apiKey {
            let ref = updated.apiKeyRef ?? SecretRef.apiKey(for: updated.id)
            try? secrets.setSecret(apiKey, for: ref)
            updated.apiKeyRef = apiKey.isEmpty ? nil : ref
        }
        try? await database.save(updated)
        if let index = connections.firstIndex(where: { $0.id == updated.id }) {
            connections[index] = updated
        } else {
            connections.append(updated)
        }
        for model in workspaceModels.values where model.connection.id == updated.id {
            model.connectionChanged(updated)
        }
        Task { await refreshServer(updated.id) }
        return updated
    }

    /// Deletes a server with all its models' chats (permanently).
    func deleteConnection(_ connection: ServerConnection) async {
        guard !connection.isOnDevice else { return }
        for workspace in workspaces where workspace.connectionID == connection.id {
            workspaceModels.removeValue(forKey: workspace.id)?.stop()
        }
        if let ref = connection.apiKeyRef { try? secrets.setSecret(nil, for: ref) }
        try? await database.deleteConnection(id: connection.id)
        connections.removeAll { $0.id == connection.id }
        workspaces.removeAll { $0.connectionID == connection.id }
        servers[connection.id] = nil
        await reloadCounts()
    }

    // MARK: Projects (workspaces)

    /// Projects in list order.
    var projects: [Workspace] {
        workspaces.filter(\.isListed).sorted { $0.sortIndex < $1.sortIndex }
    }

    /// Projects that use a model on this server.
    func listedWorkspaces(for connectionID: UUID) -> [Workspace] {
        projects.filter { $0.connectionID == connectionID }
    }

    /// `Documents/Projects`: each project's folder is mounted at `/projects/<folder>` in its Linux.
    static var projectsDirectoryURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Projects", isDirectory: true)
    }

    var projectsDirectory: URL { Self.projectsDirectoryURL }

    /// Where a project's files are, on the device and in its Linux.
    func paths(for workspace: Workspace) -> GuestPaths {
        GuestPaths(projectsHost: projectsDirectory, slug: workspace.folder ?? workspace.id.uuidString)
    }

    /// The project's Linux container. Projects from before containers get the default environment.
    func container(for workspace: Workspace) -> LinuxContainer {
        linux.container(
            for: workspace.id,
            folder: workspace.folder ?? workspace.id.uuidString,
            environment: workspace.linux ?? settings.defaultLinux
        )
    }

    /// Creates a project with its folder and Linux, using `modelID` on `connectionID`. Linux starts
    /// setting up right away.
    func createProject(name: String, connectionID: UUID, modelID: String, linux environment: LinuxEnvironment) async -> Workspace? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName = trimmed.isEmpty ? "Project" : trimmed
        let fileManager = FileManager.default
        try? fileManager.createDirectory(at: projectsDirectory, withIntermediateDirectories: true)
        let existing = Set((try? fileManager.contentsOfDirectory(atPath: projectsDirectory.path)) ?? [])
            .union(workspaces.compactMap(\.folder))
        let folder = Workspace.folderName(for: displayName, existing: existing)
        do {
            try fileManager.createDirectory(at: projectsDirectory.appendingPathComponent(folder), withIntermediateDirectories: true)
            let workspace = try await database.createProject(name: displayName, folder: folder, connectionID: connectionID, modelID: modelID, linux: environment)
            replaceWorkspace(workspace)
            prepareOnDeviceWorkspace(workspace)
            container(for: workspace).prepare()
            return workspace
        } catch {
            showError("Couldn't create the project: \(error.localizedDescription)")
            return nil
        }
    }

    /// The project's terminal (one per project, kept while the app runs).
    func terminal(for workspace: Workspace) -> TerminalSession {
        if let existing = terminals[workspace.id] { return existing }
        let session = TerminalSession(container: container(for: workspace), directory: paths(for: workspace).projectGuest)
        terminals[workspace.id] = session
        return session
    }

    /// Switches a project to another model; its tasks stay.
    func changeModel(of workspaceID: UUID, connectionID: UUID, modelID: String) async {
        guard var workspace = workspace(workspaceID) else { return }
        workspaceModels.removeValue(forKey: workspaceID)?.stop()
        workspace.connectionID = connectionID
        workspace.modelID = modelID
        workspace.thinkingTemplate = nil
        await saveWorkspace(workspace)
        prepareOnDeviceWorkspace(workspace)
    }

    /// Renames a project (its folder keeps its name).
    func renameProject(_ workspaceID: UUID, to name: String) async {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, var workspace = workspace(workspaceID) else { return }
        workspace.name = trimmed
        if let model = workspaceModels[workspaceID] {
            model.updateWorkspace { $0.name = trimmed }
        }
        await saveWorkspace(workspace)
    }

    func workspace(_ id: UUID) -> Workspace? {
        workspaces.first { $0.id == id }
    }

    func workspace(connectionID: UUID, modelID: String) -> Workspace? {
        workspaces.first { $0.connectionID == connectionID && $0.modelID == modelID }
    }

    /// Opens (creating if needed) the one workspace for `modelID` on `connection`.
    @discardableResult
    func openWorkspace(connectionID: UUID, modelID: String) async -> Workspace? {
        do {
            let workspace = try await database.openWorkspace(connectionID: connectionID, modelID: modelID)
            replaceWorkspace(workspace)
            prepareOnDeviceWorkspace(workspace)
            return workspace
        } catch {
            showError("Couldn't open \(ModelNameFormatter.shortName(modelID)): \(error.localizedDescription)")
            return nil
        }
    }

    func workspaceModel(for id: UUID) -> WorkspaceModel? {
        if let existing = workspaceModels[id] { return existing }
        guard let workspace = workspace(id), let connection = connection(workspace.connectionID) else { return nil }
        let model = WorkspaceModel(app: self, workspace: workspace, connection: connection)
        workspaceModels[id] = model
        model.start()
        return model
    }

    func saveWorkspace(_ workspace: Workspace) async {
        var updated = workspace
        updated.updatedAt = Date()
        try? await database.save(updated)
        replaceWorkspace(updated)
    }

    private func replaceWorkspace(_ workspace: Workspace) {
        if let index = workspaces.firstIndex(where: { $0.id == workspace.id }) {
            workspaces[index] = workspace
        } else {
            workspaces.append(workspace)
        }
        workspaceModels[workspace.id]?.workspaceChangedElsewhere(workspace)
    }

    /// Removes a project from the list. Its tasks go to Recently Deleted (recovering one brings
    /// the project back); its files stay unless `deleteFiles`.
    func removeProject(_ workspace: Workspace, deleteFiles: Bool) async {
        await removeWorkspace(workspace)
        terminals.removeValue(forKey: workspace.id)?.close()
        // Containers take a lot of space; a recovered project sets its Linux up again.
        await linux.deleteContainer(for: workspace.id)
        if deleteFiles, let folder = workspace.folder, !folder.isEmpty {
            try? FileManager.default.removeItem(at: projectsDirectory.appendingPathComponent(folder))
        }
    }

    /// Hides a workspace. Its chats go to Recently Deleted; its settings stay.
    func removeWorkspace(_ workspace: Workspace) async {
        workspaceModels.removeValue(forKey: workspace.id)?.stop()
        try? await database.unlistWorkspace(id: workspace.id)
        if let index = workspaces.firstIndex(where: { $0.id == workspace.id }) {
            workspaces[index].isListed = false
            workspaces[index].lastConversationID = nil
        }
        await reloadCounts()
        await reloadDeleted()
    }

    func moveProjects(from source: IndexSet, to destination: Int) {
        var listed = projects
        listed.move(fromOffsets: source, toOffset: destination)
        for (index, workspace) in listed.enumerated() {
            if let position = workspaces.firstIndex(where: { $0.id == workspace.id }) {
                workspaces[position].sortIndex = index
            }
        }
        let ids = listed.map(\.id)
        Task { try? await database.saveWorkspaceOrder(ids) }
    }

    func reloadCounts() async {
        conversationCounts = (try? await database.conversationCounts()) ?? conversationCounts
    }

    // MARK: Recently Deleted (all workspaces)

    func reloadDeleted() async {
        deletedConversations = (try? await database.allDeletedConversations()) ?? deletedConversations
    }

    func conversationsDeleted(_ conversations: [Conversation]) {
        deletedConversations.insert(contentsOf: conversations, at: 0)
        Task { await reloadCounts() }
    }

    func recover(_ ids: Set<UUID>) async {
        try? await database.restore(conversationIDs: Array(ids))
        workspaces = (try? await database.workspaces()) ?? workspaces
        deletedConversations.removeAll { ids.contains($0.id) }
        for model in workspaceModels.values { await model.reloadConversations() }
        await reloadCounts()
    }

    func purge(_ ids: Set<UUID>) async {
        deletedConversations.removeAll { ids.contains($0.id) }
        try? await database.purge(conversationIDs: Array(ids))
    }

    // MARK: MCP servers

    func saveMCPServer(_ server: MCPServerConfig, secrets values: [String: String] = [:]) async {
        var updated = server
        for (key, value) in values {
            try? secrets.setSecret(value, for: updated.secretRef(for: key))
            updated.secretKeys.insert(key)
        }
        let index = mcpServers.firstIndex { $0.id == updated.id }
        try? await database.save(updated, sortIndex: index ?? mcpServers.count)
        if let index {
            mcpServers[index] = updated
        } else {
            mcpServers.append(updated)
        }
        await mcpHost.update(servers: mcpServers)
    }

    func deleteMCPServer(_ server: MCPServerConfig) async {
        for key in server.secretKeys { try? secrets.setSecret(nil, for: server.secretRef(for: key)) }
        try? await database.deleteMCPServer(id: server.id)
        mcpServers.removeAll { $0.id == server.id }
        await mcpHost.update(servers: mcpServers)
    }

    struct MCPImportResult {
        var added: [String]
        var skippedExisting: [String]
        var skippedStdio: [String]
    }

    /// Imports an `mcpServers` JSON file. Servers that run as local programs (stdio) are skipped:
    /// iPhone and iPad can't start them.
    func importMCPServers(from data: Data) async throws -> MCPImportResult {
        let imported = try MCPServersJSON.parse(data)
        var result = MCPImportResult(added: [], skippedExisting: [], skippedStdio: [])
        for server in imported {
            if case .stdio = server.transport {
                result.skippedStdio.append(server.name)
            } else if mcpServers.contains(where: { $0.name == server.name }) {
                result.skippedExisting.append(server.name)
            } else {
                await saveMCPServer(server)
                result.added.append(server.name)
            }
        }
        return result
    }

    // MARK: Settings

    func settingsChanged() {
        Haptics.isEnabled = settings.haptics
        backgroundLocation.setEnabled(settings.keepLinuxRunningInBackground)
        for model in workspaceModels.values { model.settingsChanged() }
    }

    // MARK: Prompts

    /// Saves an edited or added prompt entry.
    func savePrompt(_ entry: PromptEntry) async {
        prompts.save(entry)
        if prompts.stored[entry.id] != nil {
            try? await database.save(entry)
        } else {
            try? await database.deletePromptEntry(id: entry.id)
        }
        for model in workspaceModels.values { model.promptsChanged() }
    }

    /// Puts a built-in entry back to its default, or deletes an added one.
    func resetPrompt(id: String) async {
        prompts.remove(id: id)
        try? await database.deletePromptEntry(id: id)
        for model in workspaceModels.values { model.promptsChanged() }
    }

    // MARK: Toasts

    func showError(_ message: String) {
        Haptics.error()
        toast = Toast(message: message, isError: true)
    }

    func showInfo(_ message: String) {
        toast = Toast(message: message)
    }

    /// The workspace that should answer MCP sampling requests: the most recently used one.
    var activeWorkspaceModel: WorkspaceModel? {
        workspaceModels.values.max { ($0.workspace.lastOpenedAt ?? .distantPast) < ($1.workspace.lastOpenedAt ?? .distantPast) }
    }
}
