import AgentCore
import AgentLinux
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

/// The chat: transcript, composer, title menu and the settings inspector.
struct ChatView: View {
    let workspace: WorkspaceModel
    let controller: ChatController
    @Bindable var navigator: Navigator

    @Environment(AppModel.self) private var app
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var presentation = ChatPresentation()
    @State private var renaming = false
    @State private var renameText = ""

    var body: some View {
        Group {
            if navigator.isTerminalPresented {
                if sizeClass == .compact {
                    // iPhone: the terminal takes the chat's place.
                    TerminalScreen(session: app.terminal(for: workspace.workspace))
                } else {
                    // iPad: the terminal under the chat.
                    VStack(spacing: 0) {
                        chatContent
                        Divider()
                        TerminalScreen(session: app.terminal(for: workspace.workspace))
                            .frame(height: 320)
                    }
                }
            } else {
                chatContent
            }
        }
        .navigationTitle(workspace.displayName)
        .navigationSubtitle(subtitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarTitleMenu { titleMenu }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button(navigator.isTerminalPresented ? "Hide Terminal" : "Terminal", systemImage: navigator.isTerminalPresented ? "terminal.fill" : "terminal") {
                    navigator.isTerminalPresented.toggle()
                }
            }
        }
        .modifier(ChatModifiers(view: self))
    }

    /// The transcript and composer.
    private var chatContent: some View {
        ZStack {
            TranscriptView(controller: controller, workspace: workspace, presentation: presentation)
            if controller.isLoaded && controller.pathMessageCount == 0 {
                EmptyChatView(workspace: workspace, controller: controller) { navigator.isTerminalPresented = true }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            bottomBar
        }
        .overlay(alignment: .bottomTrailing) {
            if presentation.jumpToLatestVisible {
                Button {
                    NotificationCenter.default.post(name: .scrollTranscriptToBottom, object: controller.id)
                    presentation.jumpToLatestVisible = false
                } label: {
                    Image(systemName: "arrow.down")
                        .font(.body.weight(.semibold))
                        .frame(width: 40, height: 40)
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: Circle())
                .padding(.trailing, 16)
                .padding(.bottom, 120)
                .accessibilityLabel("Jump to latest")
                .transition(.scale.combined(with: .opacity))
            }
        }
    }

    fileprivate func applyModifiers<Content: View>(_ content: Content) -> some View {
        content
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button("Chat Settings", systemImage: "info.circle") {
                    navigator.isInspectorPresented.toggle()
                }
                Menu {
                    Button("New Task", systemImage: "square.and.pencil") { navigator.newChat() }
                    Button("Rename…", systemImage: "pencil") {
                        renameText = controller.conversation.title
                        renaming = true
                    }
                    Button(controller.conversation.isPinned ? "Unpin" : "Pin", systemImage: controller.conversation.isPinned ? "pin.slash" : "pin") {
                        workspace.togglePin(controller.id)
                    }
                    ShareLink(item: controller.markdownExport, subject: Text(controller.conversation.title)) {
                        Label("Share Task", systemImage: "square.and.arrow.up")
                    }
                    Divider()
                    Button("Delete Task", systemImage: "trash", role: .destructive) {
                        navigator.conversationID = nil
                        workspace.delete([controller.id])
                    }
                } label: {
                    Label("More", systemImage: "ellipsis.circle")
                }
            }
        }
        // A column on iPad, a sheet on iPhone. The inspector only has content while it's open:
        // a hidden inspector's title and toolbar would otherwise replace the chat's.
        .inspector(isPresented: inspectorBinding(sheet: false)) {
            if sizeClass != .compact, navigator.isInspectorPresented {
                InspectorView(workspace: workspace, controller: controller, navigator: navigator)
                    .inspectorColumnWidth(min: 300, ideal: 340, max: 420)
            }
        }
        .sheet(isPresented: inspectorBinding(sheet: true)) {
            InspectorView(workspace: workspace, controller: controller, navigator: navigator)
                .presentationDetents([.medium, .large])
        }
        .sheet(item: Binding(get: { presentation.selectTextMessageID.map(IdentifiedUUID.init) }, set: { presentation.selectTextMessageID = $0?.id })) { item in
            SelectTextSheet(text: controller.copyText(of: item.id, includeReasoning: false))
        }
        .sheet(item: Binding(get: { presentation.htmlPreview.map(IdentifiedString.init) }, set: { presentation.htmlPreview = $0?.value })) { item in
            HTMLPreviewSheet(html: item.value)
        }
        .sheet(item: Binding(get: { presentation.editingAssistantMessageID.map(IdentifiedUUID.init) }, set: { presentation.editingAssistantMessageID = $0?.id })) { item in
            EditReplySheet(text: controller.message(item.id)?.text ?? "") { text in
                controller.saveEdit(item.id, text: text)
            }
        }
        .sheet(item: $presentation.viewingAttachment) { sent in
            TextAttachmentEditor(
                attachment: sent.attachment,
                save: { controller.saveAttachmentEdit(sent.messageID, attachmentID: sent.id, text: $0) },
                send: { controller.editAttachmentAndResend(sent.messageID, attachmentID: sent.id, text: $0) },
                isBusy: controller.isGenerating
            )
        }
        .quickLookPreview($presentation.quickLookURL)
        .fullScreenCover(item: $presentation.viewingImage) { sent in
            ImageViewer(
                attachment: sent.attachment,
                canEdit: ImageActions.canEdit(workspace),
                actions: ImageActions.make(workspace: workspace, controller: controller, presentation: presentation)
            )
        }
        .sheet(item: Binding(get: { presentation.shareFileURL.map(IdentifiedURL.init) }, set: { presentation.shareFileURL = $0?.url })) { item in
            ShareSheet(items: [item.url])
                .presentationDetents([.medium, .large])
        }
        .background {
            Color.clear.fileExporter(
                isPresented: Binding(get: { presentation.imageExport != nil }, set: { if !$0 { presentation.imageExport = nil } }),
                document: presentation.imageExport.flatMap { $0.data }.map(DataFileDocument.init(data:)),
                contentType: presentation.imageExport.map(ImageSaving.contentType(of:)) ?? .png,
                defaultFilename: presentation.imageExport?.name
            ) { result in
                if case .success(let url) = result {
                    app.showInfo("Saved \(url.lastPathComponent)")
                }
            }
        }
        .sheet(item: Binding(get: { presentation.shareText.map(IdentifiedString.init) }, set: { presentation.shareText = $0?.value })) { item in
            ShareSheet(items: [item.value])
                .presentationDetents([.medium, .large])
        }
        .fileExporter(
            isPresented: Binding(get: { presentation.codeExport != nil }, set: { if !$0 { presentation.codeExport = nil } }),
            document: presentation.codeExport.map { TextFileDocument(text: $0.code) },
            contentType: .plainText,
            defaultFilename: presentation.codeExport?.fileName
        ) { result in
            if case .success(let url) = result {
                app.showInfo("Saved \(url.lastPathComponent)")
            }
        }
        .alert("Keep Going?", isPresented: Binding(
            get: { workspace.pendingContinue?.conversationID == controller.id },
            set: { if !$0, workspace.pendingContinue != nil { workspace.resolveContinue(false) } }
        )) {
            Button("Stop", role: .cancel) { workspace.resolveContinue(false) }
            Button("Continue") { workspace.resolveContinue(true) }
        } message: {
            Text("The model has used \(workspace.pendingContinue?.turns ?? 0) tool turns. Let it continue?")
        }
        .alert("Rename Task", isPresented: $renaming) {
            TextField("Title", text: $renameText)
            Button("Cancel", role: .cancel) {}
            Button("Rename") { workspace.rename(controller.id, to: renameText) }
        }
        .focusedSceneValue(\.chatController, controller)
        .task(id: controller.lastError) {
            if let error = controller.lastError {
                app.toast = Toast(message: error.localizedDescription + (error.recoverySuggestion.map { "\n" + $0 } ?? ""), isError: true)
            }
        }
    }

    /// The inspector shows as a sheet in compact width and as a column otherwise.
    private func inspectorBinding(sheet: Bool) -> Binding<Bool> {
        Binding(
            get: { navigator.isInspectorPresented && (sizeClass == .compact) == sheet },
            set: { if (sizeClass == .compact) == sheet { navigator.isInspectorPresented = $0 } }
        )
    }

    /// The project's model, and the server's state when it isn't online.
    private var subtitle: String {
        let model = workspace.workspace.modelDisplayName
        switch workspace.status {
        case .online: return model
        case .unknown: return "\(model) · Checking…"
        default: return "\(model) · \(workspace.connection.name) \(workspace.status.label.lowercased())"
        }
    }

    @ViewBuilder
    private var bottomBar: some View {
        if workspace.isModelMissing {
            ModelMissingCard(workspace: workspace, navigator: navigator, conversationID: controller.id)
        } else {
            ComposerView(workspace: workspace, controller: controller)
        }
    }

    @ViewBuilder
    private var titleMenu: some View {
        Section(workspace.workspace.modelDisplayName) {
            Button("Change Model…", systemImage: "cpu") {
                navigator.sheet = .changeModel(workspaceID: workspace.workspace.id)
            }
        }
        Divider()
        Button("Settings for This Task", systemImage: "slider.horizontal.3") { navigator.isInspectorPresented = true }
        Button("Edit Server…", systemImage: "server.rack") { navigator.sheet = .editServer(workspace.connection.id) }
    }
}

/// The chat's sheets, alerts, inspector and toolbar, applied around the chat or the terminal.
private struct ChatModifiers: ViewModifier {
    let view: ChatView

    func body(content: Content) -> some View {
        view.applyModifiers(content)
    }
}

extension Notification.Name {
    static let scrollTranscriptToBottom = Notification.Name("localagent.scrollTranscriptToBottom")
}

struct IdentifiedUUID: Identifiable {
    let id: UUID
}

struct IdentifiedURL: Identifiable {
    let url: URL
    var id: URL { url }
}

struct IdentifiedString: Identifiable {
    let value: String
    var id: String { value }
}

/// Shown when the server is reachable but no longer lists this workspace's model.
private struct ModelMissingCard: View {
    let workspace: WorkspaceModel
    let navigator: Navigator
    let conversationID: UUID

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(workspace.connection.isOnDevice
                  ? "\(workspace.displayName) isn't downloaded on this device."
                  : "\(workspace.connection.name) doesn't list \(workspace.displayName) right now.", systemImage: "exclamationmark.triangle")
                .font(.subheadline)
            Text(workspace.connection.isOnDevice
                 ? "Your tasks are still here. Download the model again in the model library, or switch the project to another model."
                 : "Your tasks are still here. Start the model on the server, or switch the project to another model.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            HStack {
                Button("Change Model…") {
                    navigator.sheet = .changeModel(workspaceID: workspace.workspace.id)
                }
                .buttonStyle(.bordered)
                Button("Refresh", systemImage: "arrow.clockwise") {
                    Task { await workspace.refreshStatus() }
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.bordered)
            }
            .controlSize(.small)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
    }
}

/// An empty chat: the model, what it can do, and the starter prompts from Settings → Chat.
private struct EmptyChatView: View {
    let workspace: WorkspaceModel
    let controller: ChatController
    let openTerminal: () -> Void
    @Environment(AppModel.self) private var app

    private var starters: [String] {
        app.settings.starterPrompts
            .filter(\.isEnabled)
            .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "sparkles")
                .font(.system(size: 40))
                .foregroundStyle(.tint)
            VStack(spacing: 4) {
                Text(workspace.displayName)
                    .font(.title2.weight(.semibold))
                    .multilineTextAlignment(.center)
                Text("\(workspace.workspace.modelDisplayName) · \(workspace.connection.name)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Text("Ask the agent to build, fix or explore something. It works in \(workspace.paths.projectGuest) in \(workspace.container.displayName).")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.top, 6)
            }
            LinuxSetupCard(container: workspace.container) { openTerminal() }
            HStack(spacing: 8) {
                if workspace.supportsVision { Badge(text: "Vision", symbol: "eye") }
                if workspace.supportsTools { Badge(text: "Tools", symbol: "wrench.and.screwdriver") }
                if let context = workspace.contextLength { Badge(text: "\(MetricsFormatter.compactTokens(context)) context", symbol: "text.alignleft") }
            }
            VStack(spacing: 8) {
                ForEach(starters, id: \.self) { starter in
                    Button {
                        controller.draft.text = starter + " "
                    } label: {
                        Text(starter)
                            .font(.callout)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
            .frame(maxWidth: 420)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct Badge: View {
    let text: String
    let symbol: String

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: symbol)
            Text(text)
        }
            .font(.caption.weight(.medium))
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Color.accentColor.opacity(0.12), in: Capsule())
            .foregroundStyle(.tint)
    }
}

/// A plain-text file for Save to Files.
struct TextFileDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.plainText] }
    var text: String

    init(text: String) {
        self.text = text
    }

    init(configuration: ReadConfiguration) throws {
        text = configuration.file.regularFileContents.flatMap { String(data: $0, encoding: .utf8) } ?? ""
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data((text.hasSuffix("\n") ? text : text + "\n").utf8))
    }
}
