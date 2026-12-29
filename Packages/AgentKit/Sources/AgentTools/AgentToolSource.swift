import AgentCore
import AgentPrompt
import Foundation

/// How much tool output goes back to the model.
public struct AgentToolLimits: Sendable, Hashable {
    /// Bytes of output per tool result.
    public var outputBytes: Int

    public init(outputBytes: Int) {
        self.outputBytes = outputBytes
    }

    /// On-device models: little context, so short results.
    public static let onDevice = AgentToolLimits(outputBytes: 6_000)
    /// Server models.
    public static let remote = AgentToolLimits(outputBytes: 30_000)
}

/// The agent's built-in tools: files in the project, commands and packages in the project's Linux, and
/// web pages.
public struct AgentToolSource: ToolProviding {
    public static let sourceID = "localagent.tools"
    public static let sourceName = "Linux"

    public enum Name: String, CaseIterable, Sendable {
        case runCommand = "run_command"
        case installPackage = "install_package"
        case readFile = "read_file"
        case writeFile = "write_file"
        case editFile = "edit_file"
        case listFiles = "list_files"
        case findFiles = "find_files"
        case grep
        case fetchURL = "fetch_url"
    }

    public let paths: GuestPaths
    public let system: LinuxSystem
    /// The prompt set and library the tool descriptions come from.
    public let profile: PromptProfile
    private let prompts: PromptLibrary
    private let files: FileTools
    private let shell: ShellTools
    private let fetcher: FetchTool

    public init(
        runner: any CommandRunner,
        paths: GuestPaths,
        system: LinuxSystem,
        limits: AgentToolLimits,
        state: AgentToolState,
        profile: PromptProfile = .compact,
        prompts: PromptLibrary = PromptLibrary(),
        fetch: (@Sendable (URL) async throws -> (data: Data, contentType: String, status: Int, finalURL: URL))? = nil
    ) {
        self.paths = paths
        self.system = system
        self.profile = profile
        self.prompts = prompts
        files = FileTools(paths: paths, runner: runner)
        shell = ShellTools(paths: paths, runner: runner, system: system, state: state, outputLimit: limits.outputBytes)
        fetcher = FetchTool(fetch: fetch ?? FetchTool.live, outputLimit: limits.outputBytes)
        self.limits = limits
    }

    private let limits: AgentToolLimits

    // MARK: ToolProviding

    public func tools(for selection: ToolSelection) async -> [ToolDefinition] {
        Self.definitions(for: system, profile: profile, prompts: prompts)
    }

    public func canExecute(_ tool: ToolDefinition) -> Bool {
        tool.sourceKind == .app && tool.sourceID == Self.sourceID
    }

    public func execute(_ tool: ToolDefinition, arguments: JSONValue, context: ToolExecutionContext) async throws -> ToolResult {
        guard let name = Name(rawValue: tool.originalName) else {
            return .text(ToolError.unknownTool(tool.name).localizedDescription, isError: true)
        }
        let args = Arguments(arguments)
        let result: ToolResult
        switch name {
        case .runCommand:
            guard let command = args.string("command") else { return args.missing("command", example: #"{"command": "python3 main.py"}"#) }
            result = await shell.run(command: command, timeoutSeconds: args.int("timeout_seconds"))
        case .installPackage:
            let packages = args.strings("packages") ?? args.strings("package") ?? args.strings("names") ?? []
            guard !packages.isEmpty else { return args.missing("packages", example: #"{"packages": ["python3"]}"#) }
            result = await shell.install(packages: packages)
        case .readFile:
            guard let path = args.string("path") else { return args.missing("path", example: #"{"path": "main.py"}"#) }
            result = await files.read(path: path, startLine: args.int("start_line"), maxLines: args.int("max_lines"))
        case .writeFile:
            guard let path = args.string("path") else { return args.missing("path", example: #"{"path": "main.py", "content": "print('hi')"}"#) }
            guard let content = args.rawString("content") else { return args.missing("content", example: #"{"path": "main.py", "content": "print('hi')"}"#) }
            result = await files.write(path: path, content: content)
        case .editFile:
            guard let path = args.string("path") else { return args.missing("path", example: #"{"path": "main.py", "old_text": "a = 1", "new_text": "a = 2"}"#) }
            guard let old = args.rawString("old_text") ?? args.rawString("old_string") else { return args.missing("old_text", example: #"{"path": "main.py", "old_text": "a = 1", "new_text": "a = 2"}"#) }
            let new = args.rawString("new_text") ?? args.rawString("new_string") ?? ""
            result = await files.edit(path: path, oldText: old, newText: new, replaceAll: args.bool("replace_all") ?? false)
        case .listFiles:
            result = await files.list(path: args.string("path"), depth: args.int("depth"))
        case .findFiles:
            guard let pattern = args.string("pattern") else { return args.missing("pattern", example: #"{"pattern": "*.py"}"#) }
            result = await files.find(pattern: pattern, path: args.string("path"))
        case .grep:
            guard let pattern = args.rawString("pattern") else { return args.missing("pattern", example: #"{"pattern": "def main"}"#) }
            result = await files.grep(pattern: pattern, path: args.string("path"), fileGlob: args.string("file_glob"), ignoreCase: args.bool("ignore_case") ?? false)
        case .fetchURL:
            guard let url = args.string("url") else { return args.missing("url", example: #"{"url": "https://example.com"}"#) }
            result = await fetcher.run(url: url)
        }
        return Self.capped(result, limit: limits.outputBytes)
    }

    /// Keeps every result within the output budget.
    static func capped(_ result: ToolResult, limit: Int) -> ToolResult {
        ToolResult(content: result.content.map { item in
            if case .text(let text) = item { return .text(OutputCap.apply(text, limit: limit)) }
            return item
        }, isError: result.isError)
    }

    // MARK: Definitions

    /// The tools, described for `system` by the prompt set's `tool.<name>` entries.
    public static func definitions(for system: LinuxSystem, profile: PromptProfile = .compact, prompts: PromptLibrary = PromptLibrary()) -> [ToolDefinition] {
        let context = AgentPrompts.context(projectPath: GuestPaths.projectsMount, system: system, listing: [], instructions: nil)
        return definitions.map { tool in
            var tool = tool
            let described = (try? prompts.toolDescription(tool.originalName, profile: profile, context: context))
                ?? (try? PromptLibrary().toolDescription(tool.originalName, profile: profile, context: context))
            if let described { tool.description = described }
            return tool
        }
    }

    /// The tools with generic descriptions (`definitions(for:)` names the system).
    public static let definitions: [ToolDefinition] = [
        tool(.runCommand, "Run a shell command in the project folder. Returns the exit code and output.",
             properties: [
                "command": string("The command line to run."),
                "timeout_seconds": integer("Seconds before the command is stopped (default 60, max 600)."),
             ], required: ["command"]),
        tool(.installPackage, "Install packages with the system's package manager, for example python3 or git.",
             properties: ["packages": ["type": "array", "items": ["type": "string"], "description": "Package names."]],
             required: ["packages"]),
        tool(.readFile, "Read a text file. Returns numbered lines.",
             properties: [
                "path": string("File path, relative to the project folder."),
                "start_line": integer("First line to read (default 1)."),
                "max_lines": integer("How many lines to read (default 300)."),
             ], required: ["path"], readOnly: true),
        tool(.writeFile, "Create a file, or replace all of its content.",
             properties: [
                "path": string("File path, relative to the project folder."),
                "content": string("The complete file content."),
             ], required: ["path", "content"], destructive: true),
        tool(.editFile, "Replace text in a file. old_text must match the file exactly, including spaces.",
             properties: [
                "path": string("File path, relative to the project folder."),
                "old_text": string("The exact text to replace."),
                "new_text": string("The new text."),
                "replace_all": boolean("Replace every match instead of exactly one (default false)."),
             ], required: ["path", "old_text", "new_text"]),
        tool(.listFiles, "List files and folders as a tree with sizes.",
             properties: [
                "path": string("Folder to list (default: the project folder)."),
                "depth": integer("How many levels deep (default 2)."),
             ], required: [], readOnly: true),
        tool(.findFiles, "Find files by name pattern, like *.py or src/**/*.js.",
             properties: [
                "pattern": string("Name or path pattern."),
                "path": string("Folder to search (default: the project folder)."),
             ], required: ["pattern"], readOnly: true),
        tool(.grep, "Search file contents for a regex or plain text. Returns file:line: text.",
             properties: [
                "pattern": string("Regex or text to find."),
                "path": string("File or folder to search (default: the project folder)."),
                "file_glob": string("Only search files matching this pattern, like *.py."),
                "ignore_case": boolean("Ignore upper and lower case (default false)."),
             ], required: ["pattern"], readOnly: true),
        tool(.fetchURL, "Download a web page or text file and return its text.",
             properties: ["url": string("The web address.")],
             required: ["url"], readOnly: true),
    ]

    private static func tool(_ name: Name, _ description: String, properties: [String: JSONValue], required: [String], readOnly: Bool = false, destructive: Bool? = nil) -> ToolDefinition {
        ToolDefinition(
            name: name.rawValue,
            description: description,
            parameters: ["type": "object", "properties": .object(properties), "required": .array(required.map { .string($0) })],
            sourceKind: .app,
            sourceID: sourceID,
            sourceName: sourceName,
            readOnlyHint: readOnly,
            destructiveHint: destructive
        )
    }

    private static func string(_ description: String) -> JSONValue { ["type": "string", "description": .string(description)] }
    private static func integer(_ description: String) -> JSONValue { ["type": "integer", "description": .string(description)] }
    private static func boolean(_ description: String) -> JSONValue { ["type": "boolean", "description": .string(description)] }
}

/// Lenient argument access: small models send numbers as strings, a single string for a list,
/// and so on.
struct Arguments {
    let values: [String: JSONValue]

    init(_ value: JSONValue) {
        values = value.objectValue ?? [:]
    }

    /// A string, trimmed; `nil` when missing or empty.
    func string(_ key: String) -> String? {
        guard let text = rawString(key)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }

    /// A string exactly as sent (file contents keep their whitespace).
    func rawString(_ key: String) -> String? {
        switch values[key] {
        case .string(let text): text
        case .int(let number): String(number)
        case .double(let number): String(number)
        case .bool(let flag): String(flag)
        default: nil
        }
    }

    func int(_ key: String) -> Int? {
        switch values[key] {
        case .int(let number): number
        case .double(let number): Int(number)
        case .string(let text): Int(text.trimmingCharacters(in: .whitespaces))
        default: nil
        }
    }

    func bool(_ key: String) -> Bool? {
        switch values[key] {
        case .bool(let flag): flag
        case .string(let text): ["true", "yes", "1"].contains(text.lowercased())
        case .int(let number): number != 0
        default: nil
        }
    }

    /// A list of strings; a single string is split on spaces and commas.
    func strings(_ key: String) -> [String]? {
        switch values[key] {
        case .array(let items): items.compactMap(\.stringValue).flatMap(Self.split)
        case .string(let text): Self.split(text)
        default: nil
        }
    }

    private static func split(_ text: String) -> [String] {
        text.split { $0 == " " || $0 == "," }.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    func missing(_ key: String, example: String) -> ToolResult {
        .text("Missing \(key). Example arguments: \(example)", isError: true)
    }
}
