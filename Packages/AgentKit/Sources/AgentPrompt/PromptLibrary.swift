// The design follows harness's prompt library (HarnessPrompt/PromptLibrary.swift, by the same author).

import Foundation
import Jinja

/// Which set of prompts a project uses: the full one for large server models, the compact one for
/// small models on the device, which have little context and follow short instructions best.
public enum PromptProfile: String, Codable, Sendable, Hashable, CaseIterable {
    case full
    case compact

    /// Compact for on-device models, full for servers.
    public static func automatic(isOnDevice: Bool) -> PromptProfile {
        isOnDevice ? .compact : .full
    }

    public var label: String {
        switch self {
        case .full: "Full"
        case .compact: "Compact"
        }
    }
}

/// What a prompt entry is used for.
public enum PromptKind: String, Codable, Sendable, Hashable, CaseIterable {
    /// A section of the system prompt; enabled sections are joined in `order`.
    case system
    /// The description the model reads for one tool.
    case tool
    /// A prompt for a job of the app itself, such as summarizing a long task.
    case utility
}

/// One prompt: a built-in one, a changed copy of a built-in one, or a section the user added.
///
/// The text is a Jinja template; `PromptContext.variables` lists the values it can use.
public struct PromptEntry: Codable, Sendable, Hashable, Identifiable {
    /// `<profile>.system.<name>`, `<profile>.tool.<tool name>`, `<profile>.utility.<name>`, or
    /// `<profile>.custom.<UUID>` for sections the user added.
    public var id: String
    public var profile: PromptProfile
    public var kind: PromptKind
    public var title: String
    /// One line for the list: what the entry is for.
    public var summary: String
    public var text: String
    /// Disabled entries are kept but not used. Tool descriptions and utilities are always used.
    public var enabled: Bool
    /// Position of a system section; lower comes first.
    public var order: Int

    public init(id: String, profile: PromptProfile, kind: PromptKind, title: String, summary: String = "", text: String, enabled: Bool = true, order: Int = 0) {
        self.id = id
        self.profile = profile
        self.kind = kind
        self.title = title
        self.summary = summary
        self.text = text
        self.enabled = enabled
        self.order = order
    }

    /// Whether the user added this entry (rather than changing a built-in one).
    public var isCustom: Bool { id.hasPrefix("\(profile.rawValue).custom.") }

    /// A new system section the user adds.
    public static func custom(profile: PromptProfile, order: Int) -> PromptEntry {
        PromptEntry(id: "\(profile.rawValue).custom.\(UUID().uuidString.lowercased())", profile: profile, kind: .system, title: "New Section", text: "", order: order)
    }
}

/// A template that failed to render, named after its entry so the message says which prompt to fix.
public struct PromptRenderError: Error, LocalizedError, Sendable, Hashable {
    public var entryTitle: String
    public var message: String

    public init(entryTitle: String, message: String) {
        self.entryTitle = entryTitle
        self.message = message
    }

    public var errorDescription: String? {
        "The prompt “\(entryTitle)” has a template error: \(message). Fix it in Settings → Prompts."
    }
}

/// The project's instructions file (`AGENT.md`, `AGENTS.md` or `CLAUDE.md`).
public struct ProjectInstructions: Sendable, Hashable {
    public var fileName: String
    public var text: String

    public init(fileName: String, text: String) {
        self.fileName = fileName
        self.text = text
    }

    public static let fileNames = ["AGENT.md", "AGENTS.md", "CLAUDE.md"]

    /// The first instructions file in `folder`; long files are cut at `limit` bytes.
    public static func load(from folder: URL, limit: Int) -> ProjectInstructions? {
        for name in fileNames {
            guard let data = try? Data(contentsOf: folder.appendingPathComponent(name)), !data.isEmpty else { continue }
            var text = String(decoding: data.prefix(limit), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if data.count > limit { text += "\n\n[\(name) continues; \(data.count - limit) more bytes not included]" }
            return text.isEmpty ? nil : ProjectInstructions(fileName: name, text: text)
        }
        return nil
    }
}

/// Values a prompt template can use.
public struct PromptContext: Sendable, Hashable {
    public var projectName: String
    /// The project folder in Linux, e.g. `/projects/hello`.
    public var projectPath: String
    /// The project's top-level files and folders.
    public var files: [String]
    /// For example "Debian GNU/Linux 13 (trixie)".
    public var system: String
    public var packageManager: String
    public var packageExamples: String
    /// For example "built-in kernel".
    public var kernel: String
    public var musl: Bool
    public var tools: [String]
    public var model: String
    /// "iPhone" or "iPad".
    public var device: String
    public var date: Date
    public var projectInstructions: ProjectInstructions?

    public init(
        projectName: String = "",
        projectPath: String = "/projects/project",
        files: [String] = [],
        system: String = "Linux",
        packageManager: String = "the system's package manager",
        packageExamples: String = "python3, git, curl",
        kernel: String = "built-in kernel",
        musl: Bool = false,
        tools: [String] = [],
        model: String = "",
        device: String = "iPhone",
        date: Date = Date(),
        projectInstructions: ProjectInstructions? = nil
    ) {
        self.projectName = projectName
        self.projectPath = projectPath
        self.files = files
        self.system = system
        self.packageManager = packageManager
        self.packageExamples = packageExamples
        self.kernel = kernel
        self.musl = musl
        self.tools = tools
        self.model = model
        self.device = device
        self.date = date
        self.projectInstructions = projectInstructions
    }

    /// Made-up values for previews in the prompt editor.
    public static let sample = PromptContext(
        projectName: "demo",
        projectPath: "/projects/demo",
        files: ["main.py", "README.md", "src/"],
        system: "Debian GNU/Linux 13 (trixie)",
        packageManager: "apt",
        packageExamples: "python3, python3-pip, build-essential (gcc, make), nodejs, npm, git, curl",
        tools: ["run_command", "install_package", "read_file", "write_file", "edit_file", "list_files", "find_files", "grep", "fetch_url"],
        model: "qwen3.5-4b",
        projectInstructions: ProjectInstructions(fileName: "AGENT.md", text: "Run `python3 -m pytest` before you finish.")
    )

    /// The variables, documented for the editor.
    public static let variables: [(name: String, description: String)] = [
        ("project_name", "The project's name"),
        ("project_path", "The project folder in Linux, such as /projects/demo"),
        ("files", "The project's top-level files and folders, comma-separated (at most 30)"),
        ("system", "The project's Linux, such as Debian GNU/Linux 13 (trixie)"),
        ("package_manager", "The package manager, such as apt"),
        ("package_examples", "Common packages under the package manager's names"),
        ("kernel", "built-in kernel, or the distribution's kernel"),
        ("musl", "true when the C library is musl (Alpine)"),
        ("tools", "The tool names, comma-separated"),
        ("model", "The model's ID"),
        ("device", "iPhone or iPad"),
        ("date", "Today's date, such as 2026-12-29"),
        ("project_instructions", "The project's AGENT.md, AGENTS.md or CLAUDE.md, or empty"),
        ("project_instructions_file", "The instructions file's name, or empty"),
    ]

    var values: [String: Value] {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        let listing = files.isEmpty ? "(empty)" : files.prefix(30).joined(separator: ", ") + (files.count > 30 ? ", …" : "")
        return [
            "project_name": .string(projectName),
            "project_path": .string(projectPath),
            "files": .string(listing),
            "system": .string(system),
            "package_manager": .string(packageManager),
            "package_examples": .string(packageExamples),
            "kernel": .string(kernel),
            "musl": .boolean(musl),
            "tools": .string(tools.joined(separator: ", ")),
            "model": .string(model),
            "device": .string(device),
            "date": .string(formatter.string(from: date)),
            "project_instructions": .string(projectInstructions?.text ?? ""),
            "project_instructions_file": .string(projectInstructions?.fileName ?? ""),
        ]
    }
}

public enum PromptTemplate {
    /// Renders an entry's text with the context's values; the result is trimmed.
    public static func render(_ entry: PromptEntry, context: PromptContext) throws -> String {
        do {
            let template = try Template(entry.text, with: .init(lstripBlocks: true, trimBlocks: true))
            return try template.render(context.values).trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            throw PromptRenderError(entryTitle: entry.title, message: String(describing: error))
        }
    }
}

/// The built-in prompts with the user's changes and additions on top.
public struct PromptLibrary: Sendable, Hashable {
    public let builtIns: [PromptEntry]
    /// The user's entries by ID: changed copies of built-in entries and added ones.
    public private(set) var stored: [String: PromptEntry]

    public init(builtIns: [PromptEntry] = BuiltinPrompts.all, stored: [PromptEntry] = []) {
        self.builtIns = builtIns
        self.stored = Dictionary(stored.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
    }

    /// Every entry in effect: built-in ones (or the user's copy), then added ones.
    public var entries: [PromptEntry] {
        let builtInIDs = Set(builtIns.map(\.id))
        let custom = stored.values.filter { !builtInIDs.contains($0.id) }.sorted { ($0.order, $0.title) < ($1.order, $1.title) }
        return builtIns.map { stored[$0.id] ?? $0 } + custom
    }

    public func entries(_ profile: PromptProfile, kind: PromptKind) -> [PromptEntry] {
        let list = entries.filter { $0.profile == profile && $0.kind == kind }
        return kind == .system ? list.sorted { ($0.order, $0.title) < ($1.order, $1.title) } : list
    }

    public func entry(id: String) -> PromptEntry? { stored[id] ?? builtIns.first { $0.id == id } }
    public func builtIn(id: String) -> PromptEntry? { builtIns.first { $0.id == id } }
    public func isBuiltIn(_ id: String) -> Bool { builtIns.contains { $0.id == id } }

    /// Whether the user's copy of a built-in entry differs from the built-in one.
    public func isModified(_ id: String) -> Bool {
        guard let original = builtIn(id: id), let copy = stored[id] else { return false }
        return copy != original
    }

    /// Stores a changed or added entry. Storing a built-in entry unchanged removes the copy.
    public mutating func save(_ entry: PromptEntry) {
        stored[entry.id] = builtIn(id: entry.id) == entry ? nil : entry
    }

    /// Drops the user's copy: a built-in entry goes back to its default, an added one is deleted.
    public mutating func remove(id: String) {
        stored[id] = nil
    }

    /// The system prompt: the profile's enabled sections, in order, rendered and joined by blank lines.
    /// - Throws: `PromptRenderError` naming the first section whose template fails.
    public func systemPrompt(_ profile: PromptProfile, context: PromptContext) throws -> String {
        try entries(profile, kind: .system)
            .filter(\.enabled)
            .map { try PromptTemplate.render($0, context: context) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
    }

    /// The description for a tool, or `nil` when the profile has none for it.
    public func toolDescription(_ name: String, profile: PromptProfile, context: PromptContext) throws -> String? {
        guard let entry = entry(id: "\(profile.rawValue).tool.\(name)") else { return nil }
        let text = try PromptTemplate.render(entry, context: context)
        return text.isEmpty ? nil : text
    }

    /// A utility prompt, rendered.
    public func utility(_ name: String, profile: PromptProfile, context: PromptContext = PromptContext()) throws -> String? {
        guard let entry = entry(id: "\(profile.rawValue).utility.\(name)") else { return nil }
        return try PromptTemplate.render(entry, context: context)
    }

    /// The text before `{{ summary }}` in the compaction-summary utility: what the engine puts in front
    /// of a summary.
    public func compactionSummaryPrefix(_ profile: PromptProfile) -> String {
        guard let text = entry(id: "\(profile.rawValue).utility.compaction-summary")?.text else { return "" }
        let marker = text.range(of: "{{ summary }}") ?? text.range(of: "{{summary}}")
        let prefix = marker.map { String(text[..<$0.lowerBound]) } ?? text + "\n\n"
        return prefix.trimmingCharacters(in: .whitespaces)
    }

    /// Order for a new system section: after the last one.
    public func nextSystemOrder(_ profile: PromptProfile) -> Int {
        (entries(profile, kind: .system).map(\.order).max() ?? 0) + 100
    }
}
