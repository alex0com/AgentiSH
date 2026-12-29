import AgentCore
import AgentPrompt
import SwiftUI

/// Settings → Prompts: the full and compact prompt sets, each section, tool description and utility
/// prompt, with the user's edits on top of the built-in ones.
struct PromptsSettingsView: View {
    @Environment(AppModel.self) private var app
    @State private var profile: PromptProfile = .full

    var body: some View {
        Form {
            Section {
                Picker("Prompt Set", selection: $profile) {
                    ForEach(PromptProfile.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
            } footer: {
                Text(profile == .full
                     ? "For models on servers: detailed guidance on working, tools, safety and git. Projects use it automatically with server models."
                     : "For models on this device: a few short sections, under 2,000 bytes, because small models have little context. Projects use it automatically with on-device models.")
            }
            Section {
                ForEach(app.prompts.entries(profile, kind: .system)) { entry in
                    row(entry)
                }
                Button("Add Section", systemImage: "plus") {
                    Task { await app.savePrompt(.custom(profile: profile, order: app.prompts.nextSystemOrder(profile))) }
                }
            } header: {
                Text("System Prompt")
            } footer: {
                Text("Enabled sections are joined in order. A system prompt you set in a project or server's settings is added after them.")
            }
            Section("Tool Descriptions") {
                ForEach(app.prompts.entries(profile, kind: .tool)) { entry in
                    row(entry)
                }
            }
            Section("Utilities") {
                ForEach(app.prompts.entries(profile, kind: .utility)) { entry in
                    row(entry)
                }
            }
        }
        .navigationTitle("Prompts")
    }

    private func row(_ entry: PromptEntry) -> some View {
        NavigationLink {
            PromptEditorView(entryID: entry.id)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(entry.title)
                        .font(entry.kind == .tool ? .body.monospaced() : .body)
                        .foregroundStyle(entry.enabled ? .primary : .secondary)
                    if app.prompts.isModified(entry.id) {
                        Text("Edited").font(.caption2).foregroundStyle(.tint)
                    } else if entry.isCustom {
                        Text("Added").font(.caption2).foregroundStyle(.tint)
                    }
                    if !entry.enabled {
                        Text("Off").font(.caption2).foregroundStyle(.secondary)
                    }
                }
                if !entry.summary.isEmpty {
                    Text(entry.summary).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
            }
        }
    }
}

/// Edits one prompt entry, with a preview rendered with sample values.
private struct PromptEditorView: View {
    let entryID: String
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var draft: PromptEntry?
    @State private var showingVariables = false
    @State private var saveTask: Task<Void, Never>?

    var body: some View {
        Form {
            if let binding = Binding($draft) {
                let entry = binding.wrappedValue
                if entry.isCustom {
                    Section("Title") {
                        TextField("Title", text: binding.title)
                    }
                }
                if entry.kind == .system {
                    Section {
                        Toggle("Use This Section", isOn: binding.enabled)
                        Stepper("Order \(entry.order)", value: binding.order, in: 0 ... 10_000, step: 10)
                    }
                }
                Section {
                    TextEditor(text: binding.text)
                        .font(.callout.monospaced())
                        .frame(minHeight: 220)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                } header: {
                    Text("Template")
                } footer: {
                    Button("Variables…") { showingVariables = true }
                        .font(.footnote)
                }
                Section("Preview") {
                    switch preview(entry) {
                    case .success(let text):
                        Text(text.isEmpty ? "(empty with these values)" : text)
                            .font(.caption.monospaced())
                            .foregroundStyle(text.isEmpty ? .secondary : .primary)
                            .textSelection(.enabled)
                    case .failure(let error):
                        Text(error.localizedDescription)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
                Section {
                    if entry.isCustom {
                        Button("Delete Section", role: .destructive) {
                            Task { await app.resetPrompt(id: entry.id) }
                            dismiss()
                        }
                    } else if app.prompts.isModified(entry.id) || entry != app.prompts.builtIn(id: entry.id) {
                        Button("Reset to Default", role: .destructive) {
                            Task {
                                await app.resetPrompt(id: entry.id)
                                draft = app.prompts.entry(id: entryID)
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle(draft?.title ?? "Prompt")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { if draft == nil { draft = app.prompts.entry(id: entryID) } }
        .onChange(of: draft) { _, new in
            guard let new, new != app.prompts.entry(id: entryID) else { return }
            // Saved after a pause in typing, and when the editor closes.
            saveTask?.cancel()
            saveTask = Task {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled else { return }
                await app.savePrompt(new)
            }
        }
        .onDisappear {
            saveTask?.cancel()
            if let draft, draft != app.prompts.entry(id: entryID), app.prompts.entry(id: entryID) != nil {
                Task { await app.savePrompt(draft) }
            }
        }
        .sheet(isPresented: $showingVariables) {
            NavigationStack {
                List(PromptContext.variables, id: \.name) { variable in
                    VStack(alignment: .leading, spacing: 2) {
                        Text("{{ \(variable.name) }}").font(.callout.monospaced())
                        Text(variable.description).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .navigationTitle("Variables")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { showingVariables = false } }
                }
            }
        }
    }

    private func preview(_ entry: PromptEntry) -> Result<String, Error> {
        Result { try PromptTemplate.render(entry, context: .sample) }
    }
}
