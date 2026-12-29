import AgentCore
import Observation
import SwiftUI

/// What the first column has selected.
enum SidebarItem: Hashable {
    case workspace(UUID)
    case recentlyDeleted
}

/// Navigation state of one window: which model (workspace) and chat are open, and which sheet.
@MainActor
@Observable
final class Navigator {
    enum Sheet: Identifiable {
        case settings
        case addServer
        case editServer(UUID)
        case modelLibrary
        /// A new project, optionally with a model already chosen.
        case newProject(ModelChoice?)
        case changeModel(workspaceID: UUID)
        case renameProject(workspaceID: UUID)

        var id: String {
            switch self {
            case .settings: "settings"
            case .addServer: "addServer"
            case .editServer(let id): "editServer-\(id)"
            case .modelLibrary: "modelLibrary"
            case .newProject: "newProject"
            case .changeModel(let id): "changeModel-\(id)"
            case .renameProject(let id): "renameProject-\(id)"
            }
        }
    }

    var sidebarSelection: SidebarItem? {
        didSet {
            guard sidebarSelection != oldValue else { return }
            if case .workspace(let id) = sidebarSelection, let workspace = app.workspaceModel(for: id) {
                workspace.markOpened()
                // On iPad, reopen the chat that was open last in this model. On iPhone, tapping a
                // model shows its chat list.
                conversationID = isCompact ? nil : workspace.workspace.lastConversationID.flatMap { workspace.conversation($0) != nil ? $0 : nil }
            } else {
                conversationID = nil
            }
        }
    }
    var conversationID: UUID? {
        didSet {
            if let conversationID, conversationID != oldValue { workspaceModel?.conversationOpened(conversationID) }
        }
    }
    var columnVisibility: NavigationSplitViewVisibility = .doubleColumn
    var compactColumn: NavigationSplitViewColumn = .sidebar
    var isInspectorPresented = false
    /// The project's terminal is showing (instead of the chat on iPhone, under it on iPad).
    var isTerminalPresented = false
    var sheet: Sheet?
    /// Navigation to run once the current sheet is gone (see `dismissSheet(then:)`).
    @ObservationIgnored private var afterSheet: (() -> Void)?
    var isSearchPresented = false
    /// iPhone, or a narrow iPad window: the split view is a push stack.
    var isCompact = false

    let app: AppModel

    init(app: AppModel) {
        self.app = app
    }

    var workspaceID: UUID? {
        if case .workspace(let id) = sidebarSelection { return id }
        return nil
    }

    var workspaceModel: WorkspaceModel? {
        workspaceID.flatMap { app.workspaceModel(for: $0) }
    }

    var chatController: ChatController? {
        guard let conversationID else { return nil }
        return workspaceModel?.controller(for: conversationID)
    }

    /// Closes the sheet and navigates when it's gone. Pushing a chat while a sheet is still
    /// dismissing leaves the iPhone stack with a second copy of the chat that has no title.
    func dismissSheet(then action: @escaping () -> Void) {
        guard sheet != nil else { return action() }
        afterSheet = action
        sheet = nil
    }

    /// Called from the sheet's `onDismiss`.
    func sheetDidDismiss() {
        let action = afterSheet
        afterSheet = nil
        action?()
    }

    /// Opens a model's workspace (creating it if needed) and a chat in it.
    func open(workspaceID: UUID, conversationID: UUID? = nil, newChat: Bool = false) {
        sidebarSelection = .workspace(workspaceID)
        guard let workspace = app.workspaceModel(for: workspaceID) else { return }
        if let conversationID {
            Task {
                if workspace.conversation(conversationID) == nil { await workspace.reloadConversations() }
                self.conversationID = conversationID
                self.compactColumn = .detail
            }
        } else if newChat || self.conversationID == nil {
            Task {
                if !workspace.hasLoadedConversations { await workspace.reloadConversations() }
                if !newChat, let last = workspace.workspace.lastConversationID, workspace.conversation(last) != nil {
                    self.conversationID = last
                } else {
                    self.conversationID = workspace.newConversation().id
                }
                self.compactColumn = .detail
            }
        }
    }

    /// Opens a project again after its model changed (its model object was rebuilt).
    func reopen(workspaceID: UUID) {
        let conversation = conversationID
        sidebarSelection = nil
        open(workspaceID: workspaceID, conversationID: conversation)
    }

    /// Creates a project and opens a new task in it.
    func createProject(name: String, model: ModelChoice, linux: LinuxEnvironment) {
        Task {
            guard let workspace = await app.createProject(name: name, connectionID: model.connectionID, modelID: model.modelID, linux: linux) else { return }
            open(workspaceID: workspace.id, newChat: true)
        }
    }

    func newChat() {
        guard let workspace = workspaceModel else { return }
        conversationID = workspace.newConversation().id
        compactColumn = .detail
    }

    /// Finds the chat wherever it is (from a notification or search) and opens it.
    func openConversation(_ id: UUID) {
        Task {
            guard let conversation = try? await app.database.conversation(id: id) else { return }
            open(workspaceID: conversation.workspaceID, conversationID: id)
        }
    }

    /// Restores the last used workspace and chat at launch.
    func restore(workspaceID: UUID?, conversationID: UUID?) {
        guard sidebarSelection == nil else { return }
        let candidate = workspaceID.flatMap { app.workspace($0) }
            ?? app.workspaces.filter(\.isListed).max { ($0.lastOpenedAt ?? .distantPast) < ($1.lastOpenedAt ?? .distantPast) }
        guard let candidate, candidate.isListed, app.connection(candidate.connectionID) != nil else { return }
        open(workspaceID: candidate.id, conversationID: conversationID ?? candidate.lastConversationID)
    }
}

// MARK: - Focused values (menu bar commands on iPad)

extension FocusedValues {
    @Entry var navigator: Navigator?
    @Entry var chatController: ChatController?
}
