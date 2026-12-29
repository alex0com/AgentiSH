import AgentCore
import AgentLinux
import AgentLocal
import SwiftUI

/// A model on a server (or on this device).
struct ModelChoice: Hashable {
    var connectionID: UUID
    var modelID: String
}

/// Picks a project's model: downloaded on-device models first, then each server's models.
struct ModelChooserSections: View {
    @Binding var selection: ModelChoice?
    /// Opens the on-device model library.
    let getModels: () -> Void
    /// Adds a server.
    let addServer: () -> Void

    @Environment(AppModel.self) private var app

    var body: some View {
        if let device = app.onDeviceConnection {
            Section {
                let installed = app.onDevice.installed.sorted { lhs, rhs in
                    if lhs.entry.tools != rhs.entry.tools { return lhs.entry.tools }
                    return lhs.entry.name < rhs.entry.name
                }
                ForEach(installed) { model in
                    row(ModelChoice(connectionID: device.id, modelID: model.id)) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(model.entry.name)
                            Text(model.entry.tools ? "\(OnDeviceLibrary.bytes(model.bytes)) · good for agents" : "\(OnDeviceLibrary.bytes(model.bytes)) · may not use tools well")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Button("Get Models…", systemImage: "arrow.down.circle", action: getModels)
            } header: {
                Text(device.name)
            } footer: {
                if app.onDevice.installed.isEmpty {
                    Text("Download a model to run the agent on this device. Qwen3.5 4B is a good start.")
                }
            }
        }
        ForEach(app.networkConnections) { connection in
            Section {
                let state = app.serverState(connection.id)
                let models = ModelNameFormatter.sortedByShortName(state.capabilities.models) { $0.id }
                if models.isEmpty {
                    HStack {
                        Text(state.status.isOnline ? "No models listed" : "Checking the server…").foregroundStyle(.secondary)
                        Spacer()
                        Button("Refresh", systemImage: "arrow.clockwise") { Task { await app.refreshServer(connection.id) } }
                            .labelStyle(.iconOnly)
                    }
                }
                ForEach(models) { model in
                    row(ModelChoice(connectionID: connection.id, modelID: model.id)) {
                        ModelRow(model: model)
                    }
                }
            } header: {
                HStack(spacing: 6) {
                    StatusDot(status: app.serverState(connection.id).status)
                    Text(connection.name)
                }
            }
        }
        Section {
            Button("Add Server…", systemImage: "server.rack", action: addServer)
                .accessibilityIdentifier("modelChooser.addServer")
        } footer: {
            Text("A server on your network or a cloud API (OpenAI-compatible or Anthropic) can run larger models than the phone.")
        }
    }

    private func row<Label: View>(_ choice: ModelChoice, @ViewBuilder label: () -> Label) -> some View {
        Button {
            selection = choice
            Haptics.tap()
        } label: {
            HStack {
                label().foregroundStyle(.primary)
                Spacer()
                if selection == choice {
                    Image(systemName: "checkmark").foregroundStyle(.tint).accessibilityLabel("Selected")
                }
            }
        }
    }
}

/// Name, model and Linux for a new project.
struct NewProjectSheet: View {
    let preset: ModelChoice?
    let onCreate: (String, ModelChoice, LinuxEnvironment) -> Void

    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var selection: ModelChoice?
    @State private var showingLibrary = false
    @State private var showingAddServer = false
    @State private var linux: LinuxEnvironment?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Project Name", text: $name)
                        .textInputAutocapitalization(.words)
                        .submitLabel(.done)
                    LinuxEnvironmentRow(title: "Linux", environment: Binding(
                        get: { linux ?? app.settings.defaultLinux },
                        set: { linux = $0 }
                    ))
                } footer: {
                    Text("The agent works in its own folder, which you also see in the Files app under LocalAgent → Projects, and in a Linux of the project's own.")
                }
                ModelChooserSections(selection: $selection, getModels: { showingLibrary = true }, addServer: { showingAddServer = true })
            }
            .navigationTitle("New Project")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create") {
                        guard let selection else { return }
                        onCreate(name, selection, linux ?? app.settings.defaultLinux)
                    }
                    .disabled(selection == nil)
                }
            }
            .sheet(isPresented: $showingLibrary) {
                ModelLibraryView { modelID in
                    if let device = app.onDeviceConnection { selection = ModelChoice(connectionID: device.id, modelID: modelID) }
                    showingLibrary = false
                }
            }
            .sheet(isPresented: $showingAddServer) {
                AddServerView(onFinish: { connection, modelID in
                    if let modelID { selection = ModelChoice(connectionID: connection.id, modelID: modelID) }
                    showingAddServer = false
                }, onOnDevice: {
                    showingAddServer = false
                    showingLibrary = true
                })
            }
            .onAppear { if selection == nil { selection = preset ?? defaultChoice } }
        }
    }

    /// The model of the most recent project, or the best downloaded on-device model.
    private var defaultChoice: ModelChoice? {
        if let recent = app.projects.max(by: { ($0.lastOpenedAt ?? .distantPast) < ($1.lastOpenedAt ?? .distantPast) }) {
            return ModelChoice(connectionID: recent.connectionID, modelID: recent.modelID)
        }
        guard let device = app.onDeviceConnection else { return nil }
        let best = app.onDevice.installed.first { $0.entry.tools && $0.entry.isRecommended } ?? app.onDevice.installed.first
        return best.map { ModelChoice(connectionID: device.id, modelID: $0.id) }
    }
}

/// Switches a project to another model.
struct ChangeModelSheet: View {
    let workspace: Workspace
    let onChange: (ModelChoice) -> Void

    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var selection: ModelChoice?
    @State private var showingLibrary = false
    @State private var showingAddServer = false

    var body: some View {
        NavigationStack {
            Form {
                ModelChooserSections(selection: $selection, getModels: { showingLibrary = true }, addServer: { showingAddServer = true })
            }
            .navigationTitle("Model for \(workspace.displayName)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Use") {
                        guard let selection else { return }
                        onChange(selection)
                    }
                    .disabled(selection == nil || selection == current)
                }
            }
            .sheet(isPresented: $showingLibrary) {
                ModelLibraryView { modelID in
                    if let device = app.onDeviceConnection { selection = ModelChoice(connectionID: device.id, modelID: modelID) }
                    showingLibrary = false
                }
            }
            .sheet(isPresented: $showingAddServer) {
                AddServerView(onFinish: { connection, modelID in
                    if let modelID { selection = ModelChoice(connectionID: connection.id, modelID: modelID) }
                    showingAddServer = false
                }, onOnDevice: {
                    showingAddServer = false
                    showingLibrary = true
                })
            }
            .onAppear { selection = current }
        }
    }

    private var current: ModelChoice { ModelChoice(connectionID: workspace.connectionID, modelID: workspace.modelID) }
}
