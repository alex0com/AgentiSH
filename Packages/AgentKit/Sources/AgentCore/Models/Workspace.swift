import AgentPrompt
import Foundation

/// Which tool sources and individual tools are enabled.
public struct ToolSelection: Codable, Sendable, Hashable {
    /// Enabled MCP server IDs.
    public var mcpServerIDs: Set<UUID>
    /// Tool keys (`ToolDefinition.key`) that were switched off individually.
    public var disabledToolKeys: Set<String>

    public init(mcpServerIDs: Set<UUID> = [], disabledToolKeys: Set<String> = []) {
        self.mcpServerIDs = mcpServerIDs
        self.disabledToolKeys = disabledToolKeys
    }

    public var isEmpty: Bool { mcpServerIDs.isEmpty }
}

/// Settings that can be layered: connection → workspace (this model) → conversation.
public struct SettingsOverrides: Codable, Sendable, Hashable {
    public var sampling: SamplingSettings
    /// A Thinking menu choice (see `ThinkingMenu`); `nil` = inherit.
    public var thinking: String?
    public var systemPrompt: String?
    public var extraBodyJSON: String?

    public init(
        sampling: SamplingSettings = SamplingSettings(),
        thinking: String? = nil,
        systemPrompt: String? = nil,
        extraBodyJSON: String? = nil
    ) {
        self.sampling = sampling
        self.thinking = thinking
        self.systemPrompt = systemPrompt
        self.extraBodyJSON = extraBodyJSON
    }

    public var isEmpty: Bool {
        sampling.isEmpty && thinking == nil && systemPrompt == nil && extraBodyJSON == nil
    }
}

/// How much the agent may do in a project without asking.
public enum AgentPermissionMode: String, Codable, Sendable, Hashable, CaseIterable {
    /// Ask before anything that changes files or runs commands.
    case ask
    /// Edit files in the project without asking; ask before commands and installs.
    case allowEdits
    /// Never ask.
    case allowAll

    public var label: String {
        switch self {
        case .ask: "Ask Every Time"
        case .allowEdits: "Allow File Edits"
        case .allowAll: "Allow Everything"
        }
    }
}

/// The Linux a project's commands run in: a distribution in a container of the project's own.
public struct LinuxEnvironment: Codable, Sendable, Hashable {
    public enum Kernel: Codable, Sendable, Hashable {
        /// The kernel built into the app, which runs as native code: only programs are emulated. Fast.
        case builtIn
        /// The distribution's own kernel, emulated with its programs. Slower, but the real kernel.
        case distribution
        /// One installed release of the distribution's kernel.
        case release(String)
    }

    /// The distribution's ID, e.g. `debian` (AgentLinux's `LinuxDistribution`).
    public var distribution: String
    /// The release's key in the catalog, e.g. `trixie`; `nil` = the recommended release.
    public var release: String?
    public var kernel: Kernel

    public init(distribution: String = "debian", release: String? = nil, kernel: Kernel = .builtIn) {
        self.distribution = distribution
        self.release = release
        self.kernel = kernel
    }
}

/// A project: a folder the agent works in, a model, a Linux container, and the project's tasks
/// (conversations), settings and tools.
///
/// The folder is `Documents/Projects/<folder>` on the device and `/projects/<folder>` in the
/// project's Linux. The model can be changed; the tasks stay.
public struct Workspace: Identifiable, Codable, Sendable, Hashable {
    public var id: UUID
    public var connectionID: UUID
    /// The model ID exactly as the server reports it.
    public var modelID: String
    /// The project's name, shown in lists.
    public var name: String?
    /// The project's folder name (see the type's description).
    public var folder: String?
    /// `nil` = `.ask`.
    public var permissionMode: AgentPermissionMode?
    /// The project's Linux; `nil` for projects from before containers, which choose one when opened.
    public var linux: LinuxEnvironment?
    /// The prompt set; `nil` = compact for on-device models, full for servers.
    public var promptProfile: PromptProfile?
    /// How the model's chat template switches thinking; `nil` = the standard levels.
    public var thinkingTemplate: TemplateThinking?
    /// "This Model" settings: overrides for this model on this server.
    public var overrides: SettingsOverrides
    public var tools: ToolSelection
    /// Shown in the Models list. Removing a model from the list hides its workspace (its chats go
    /// to Recently Deleted); recovering a chat or adding the model again shows it again.
    public var isListed: Bool
    /// The chat that was open last, restored when the workspace is opened.
    public var lastConversationID: UUID?
    public var sortIndex: Int
    public var lastOpenedAt: Date?
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        connectionID: UUID,
        modelID: String,
        thinkingTemplate: TemplateThinking? = nil,
        overrides: SettingsOverrides = SettingsOverrides(),
        tools: ToolSelection = ToolSelection(),
        name: String? = nil,
        folder: String? = nil,
        permissionMode: AgentPermissionMode? = nil,
        linux: LinuxEnvironment? = nil,
        isListed: Bool = true,
        lastConversationID: UUID? = nil,
        sortIndex: Int = 0,
        lastOpenedAt: Date? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.connectionID = connectionID
        self.modelID = modelID
        self.thinkingTemplate = thinkingTemplate
        self.overrides = overrides
        self.tools = tools
        self.name = name
        self.folder = folder
        self.permissionMode = permissionMode
        self.linux = linux
        self.isListed = isListed
        self.lastConversationID = lastConversationID
        self.sortIndex = sortIndex
        self.lastOpenedAt = lastOpenedAt
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    /// The name shown in lists and titles: the project's name, or the model's short name.
    public var displayName: String { name ?? modelDisplayName }

    /// The model's short name.
    public var modelDisplayName: String { ModelNameFormatter.shortName(modelID) }

    /// A folder name for a new project: the name in lowercase letters, digits and dashes, made
    /// unique among `existing`.
    public static func folderName(for name: String, existing: Set<String>) -> String {
        let lowered = name.lowercased().folding(options: [.diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        var slug = ""
        for character in lowered {
            if character.isASCII && (character.isLetter || character.isNumber) {
                slug.append(character)
            } else if !slug.hasSuffix("-") && !slug.isEmpty {
                slug.append("-")
            }
        }
        while slug.hasSuffix("-") { slug.removeLast() }
        if slug.isEmpty { slug = "project" }
        slug = String(slug.prefix(40))
        let taken = Set(existing.map { $0.lowercased() })
        guard taken.contains(slug) else { return slug }
        var number = 2
        while taken.contains("\(slug)-\(number)") { number += 1 }
        return "\(slug)-\(number)"
    }
}

public enum ModelNameFormatter {
    /// `mlx-community/Qwen3-32B-4bit` → `Qwen3-32B-4bit`; `/models/x/qwen3-32b-q4_k_m.gguf` → `qwen3-32b-q4_k_m`.
    public static func shortName(_ modelID: String) -> String {
        var name = modelID
        if let slash = name.lastIndex(of: "/") { name = String(name[name.index(after: slash)...]) }
        if name.lowercased().hasSuffix(".gguf") { name.removeLast(5) }
        return name.isEmpty ? modelID : name
    }

    /// Alphabetical, ignoring case, with numbers in numeric order ("lfm-3-1.7b" before "lfm-3-12b").
    public static func precedes(_ lhs: String, _ rhs: String) -> Bool {
        switch lhs.compare(rhs, options: [.caseInsensitive, .numeric]) {
        case .orderedAscending: true
        case .orderedDescending: false
        case .orderedSame: lhs < rhs
        }
    }

    /// Items ordered by the short model name menus show, then by the full ID.
    public static func sortedByShortName<Item>(_ items: [Item], id: (Item) -> String) -> [Item] {
        items.sorted { lhs, rhs in
            let (leftID, rightID) = (id(lhs), id(rhs))
            let (left, right) = (shortName(leftID), shortName(rightID))
            if left.compare(right, options: [.caseInsensitive, .numeric]) == .orderedSame { return precedes(leftID, rightID) }
            return precedes(left, right)
        }
    }

    public static func sortedByShortName(_ modelIDs: [String]) -> [String] {
        sortedByShortName(modelIDs) { $0 }
    }
}
