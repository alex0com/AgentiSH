import AgentCore
import AgentLocal
import ISHKit
import SwiftUI

/// First column: the projects, then the Linux environment, the models and servers.
struct ProjectsListView: View {
    @Bindable var navigator: Navigator
    @Environment(AppModel.self) private var app
    @Environment(\.openWindow) private var openWindow
    @Environment(\.supportsMultipleWindows) private var supportsMultipleWindows
    @State private var removing: Workspace?
    @State private var deletingServer: ServerConnection?

    var body: some View {
        List(selection: $navigator.sidebarSelection) {
            Section("Projects") {
                ForEach(app.projects) { workspace in
                    ProjectRow(workspace: workspace)
                        .tag(SidebarItem.workspace(workspace.id))
                        .swipeActions(edge: .trailing) {
                            Button("Remove", systemImage: "trash", role: .destructive) { removing = workspace }
                        }
                        .contextMenu { menu(for: workspace) }
                }
                .onMove { source, destination in app.moveProjects(from: source, to: destination) }
                Button {
                    navigator.sheet = .newProject(nil)
                } label: {
                    Label("New Project…", systemImage: "plus")
                        .foregroundStyle(.tint)
                }
            }

            Section {
                LinuxStatusRow(state: app.linuxState)
            } header: {
                Text("Linux")
            }

            Section("Models") {
                ForEach(app.orderedConnections) { connection in
                    ServerRow(connection: connection, navigator: navigator) { deletingServer = connection }
                }
                Button {
                    navigator.sheet = .addServer
                } label: {
                    Label("Add Server…", systemImage: "server.rack")
                        .foregroundStyle(.tint)
                }
            }

            if !app.deletedConversations.isEmpty {
                Section {
                    Label("Recently Deleted", systemImage: "trash")
                        .badge(app.deletedConversations.count)
                        .tag(SidebarItem.recentlyDeleted)
                }
            }
        }
        .listStyle(.sidebar)
        .navigationTitle("AgentiSH")
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button("Settings", systemImage: "gearshape") { navigator.sheet = .settings }
            }
            ToolbarItem(placement: .topBarTrailing) {
                EditButton()
            }
        }
        .refreshable { await app.refreshAllServers() }
        .confirmationDialog(
            "Remove \(removing?.displayName ?? "project")?",
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
            titleVisibility: .visible,
            presenting: removing
        ) { workspace in
            Button("Remove Project, Keep Files") { remove(workspace, deleteFiles: false) }
            Button("Remove Project and Delete Files", role: .destructive) { remove(workspace, deleteFiles: true) }
        } message: { workspace in
            let count = app.conversationCounts[workspace.id] ?? 0
            Text("Its \(count) task\(count == 1 ? "" : "s") move to Recently Deleted. The folder \(workspace.folder ?? "") stays in Files unless you delete it.")
        }
        .confirmationDialog(
            "Delete \(deletingServer?.name ?? "server")?",
            isPresented: Binding(get: { deletingServer != nil }, set: { if !$0 { deletingServer = nil } }),
            titleVisibility: .visible,
            presenting: deletingServer
        ) { connection in
            Button("Delete Server and Its Projects' Tasks", role: .destructive) {
                if let id = navigator.workspaceID, app.workspace(id)?.connectionID == connection.id {
                    navigator.sidebarSelection = nil
                }
                Task { await app.deleteConnection(connection) }
            }
        } message: { connection in
            let projects = app.workspaces.filter { $0.connectionID == connection.id }
            Text(projects.isEmpty
                 ? "No project uses this server."
                 : "\(projects.count) project\(projects.count == 1 ? "" : "s") use this server. Their tasks are deleted permanently; their files stay.")
        }
    }

    @ViewBuilder
    private func menu(for workspace: Workspace) -> some View {
        Button("New Task", systemImage: "square.and.pencil") {
            navigator.open(workspaceID: workspace.id, newChat: true)
        }
        Button("Rename…", systemImage: "pencil") { navigator.sheet = .renameProject(workspaceID: workspace.id) }
        Button("Change Model…", systemImage: "cpu") { navigator.sheet = .changeModel(workspaceID: workspace.id) }
        if supportsMultipleWindows {
            Button("Open in New Window", systemImage: "macwindow.badge.plus") {
                openWindow(value: workspace.id)
            }
        }
        Divider()
        Button("Remove…", systemImage: "trash", role: .destructive) { removing = workspace }
    }

    private func remove(_ workspace: Workspace, deleteFiles: Bool) {
        if navigator.workspaceID == workspace.id { navigator.sidebarSelection = nil }
        Task { await app.removeProject(workspace, deleteFiles: deleteFiles) }
    }
}

/// A project: its name, and its model with a warning when the model is missing.
private struct ProjectRow: View {
    let workspace: Workspace
    @Environment(AppModel.self) private var app

    var body: some View {
        let connection = app.connection(workspace.connectionID)
        let state = app.serverState(workspace.connectionID)
        let missing = connection?.isOnDevice == true
            ? !app.onDevice.isInstalled(workspace.modelID)
            : state.capabilities.reachable && !state.capabilities.models.isEmpty && state.capabilities.model(id: workspace.modelID) == nil
        HStack(spacing: 10) {
            Image(systemName: "folder")
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(workspace.displayName)
                    .lineLimit(1)
                Text(missing ? "\(modelName) · not available" : "\(modelName)\(memoryStatus.map { " · \($0)" } ?? "")")
                    .font(.caption)
                    .foregroundStyle(missing ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
        }
        .badge(app.conversationCounts[workspace.id] ?? 0)
        .accessibilityElement(children: .combine)
    }

    /// Catalog name for downloaded models (e.g. "Qwen3.5 4B"), otherwise the short model ID.
    private var modelName: String {
        guard app.connection(workspace.connectionID)?.isOnDevice == true else { return workspace.modelDisplayName }
        return app.onDevice.installedModel(workspace.modelID)?.entry.name ?? LocalModelCatalog.entry(id: workspace.modelID)?.name ?? workspace.modelDisplayName
    }

    /// "In memory" / "Loading…" for the on-device model the runtime holds.
    private var memoryStatus: String? {
        guard app.connection(workspace.connectionID)?.isOnDevice == true else { return nil }
        switch app.onDevice.runtimeState {
        case .loaded(let id) where id == workspace.modelID: return "in memory"
        case .loading(let id, _) where id == workspace.modelID: return "loading…"
        default: return nil
        }
    }
}

/// The Linux environment's state: installing on first launch, then ready.
private struct LinuxStatusRow: View {
    let state: ISHKernel.State

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "terminal")
                .foregroundStyle(color)
            VStack(alignment: .leading, spacing: 2) {
                Text("Alpine Linux (iSH)")
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
            }
            Spacer()
            if case .installing(let fraction) = state {
                ProgressView(value: fraction)
                    .frame(width: 60)
            } else if state == .booting {
                ProgressView()
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var detail: String {
        switch state {
        case .idle: "Starting…"
        case .installing(let fraction): "Setting up (\(Int(fraction * 100))%)…"
        case .booting: "Starting…"
        case .ready: "Ready"
        case .failed(let message): message
        }
    }

    private var color: Color {
        switch state {
        case .ready: .green
        case .failed: .red
        default: .secondary
        }
    }
}

/// A server (or this device): name, status and a menu of actions.
private struct ServerRow: View {
    let connection: ServerConnection
    let navigator: Navigator
    let onDelete: () -> Void
    @Environment(AppModel.self) private var app

    var body: some View {
        let status = app.serverState(connection.id).status
        HStack(spacing: 10) {
            // The row opens the usual place: the model library, or the server's settings.
            Button {
                navigator.sheet = connection.isOnDevice ? .modelLibrary : .editServer(connection.id)
            } label: {
                HStack(spacing: 10) {
                    if connection.isOnDevice {
                        Image(systemName: UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone")
                            .foregroundStyle(.tint)
                    } else {
                        StatusDot(status: status)
                            .frame(width: 20)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(connection.name).foregroundStyle(.primary)
                        Text(subtitle(status))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("\(connection.name), \(subtitle(status))")

            Menu {
                if connection.isOnDevice {
                    Button("Model Library…", systemImage: "arrow.down.circle") { navigator.sheet = .modelLibrary }
                    Button("Default Settings…", systemImage: "slider.horizontal.3") { navigator.sheet = .editServer(connection.id) }
                    Button("Free Memory", systemImage: "memorychip") { Task { await app.onDevice.unload() } }
                        .disabled(app.onDevice.activeModelID == nil)
                } else {
                    Button("Edit Server…", systemImage: "slider.horizontal.3") { navigator.sheet = .editServer(connection.id) }
                    Button("Check Now", systemImage: "arrow.clockwise") { Task { await app.refreshServer(connection.id) } }
                    Divider()
                    Button("Delete Server…", systemImage: "trash", role: .destructive, action: onDelete)
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.title3)
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("\(connection.name) actions")
        }
    }

    private func subtitle(_ status: ServerStatus) -> String {
        if connection.isOnDevice {
            let count = app.onDevice.installed.count
            return count == 0 ? "No models downloaded" : "\(count) model\(count == 1 ? "" : "s") downloaded"
        }
        let models = app.serverState(connection.id).capabilities.models.count
        return models == 0 ? status.label : "\(status.label) · \(models) model\(models == 1 ? "" : "s")"
    }
}

/// Green / red / gray server status dot.
struct StatusDot: View {
    let status: ServerStatus

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 8, height: 8)
            .accessibilityHidden(true)
    }

    private var color: Color {
        switch status {
        case .online: .green
        case .offline: .red
        case .unknown: .gray
        }
    }
}

/// Renames a project.
struct RenameProjectSheet: View {
    let workspace: Workspace
    let onRename: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""

    var body: some View {
        NavigationStack {
            Form {
                TextField("Project Name", text: $name)
                    .submitLabel(.done)
                    .onSubmit { onRename(name) }
            }
            .navigationTitle("Rename Project")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Rename") { onRename(name) }
                        .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .onAppear { name = workspace.displayName }
        }
        .presentationDetents([.medium])
    }
}
