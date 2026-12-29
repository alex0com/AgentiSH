import AgentPrompt
import Foundation

/// The agent's prompts, from the prompt library (`AgentPrompt`): a full set for large server models
/// and a compact one for small on-device models, which have little context and follow short,
/// concrete instructions best.
public enum AgentPrompts {
    /// The values the prompt templates use, for a project.
    public static func context(
        projectName: String = "",
        projectPath: String,
        system: LinuxSystem,
        listing: [String],
        instructions: ProjectInstructions?,
        tools: [String] = AgentToolSource.Name.allCases.map(\.rawValue),
        model: String = "",
        device: String = "iPhone",
        date: Date = Date()
    ) -> PromptContext {
        PromptContext(
            projectName: projectName,
            projectPath: projectPath,
            files: listing,
            system: system.name,
            packageManager: system.packageManager.displayName,
            packageExamples: system.packageManager.examples,
            kernel: system.kernel,
            musl: system.usesMusl,
            tools: tools,
            model: model,
            device: device,
            date: date,
            projectInstructions: instructions
        )
    }

    /// The system prompt for an agent task.
    /// - Parameters:
    ///   - projectPath: the project folder in the project's Linux, e.g. `/projects/hello`.
    ///   - system: the Linux the commands run in.
    ///   - listing: the project's top-level files and folders.
    ///   - instructions: the project's `AGENT.md`, if any.
    ///   - profile: the prompt set.
    public static func system(
        projectPath: String,
        system: LinuxSystem,
        date: Date = Date(),
        listing: [String],
        instructions: String?,
        profile: PromptProfile = .compact,
        library: PromptLibrary = PromptLibrary()
    ) -> String {
        let text = instructions?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let context = context(
            projectPath: projectPath,
            system: system,
            listing: listing,
            instructions: text.isEmpty ? nil : ProjectInstructions(fileName: "AGENT.md", text: String(text.prefix(2000))),
            date: date
        )
        return (try? library.systemPrompt(profile, context: context)) ?? (try? PromptLibrary().systemPrompt(profile, context: context)) ?? ""
    }

    /// Asks for a summary that replaces the conversation so far when the context fills up.
    public static var compaction: String {
        (try? PromptLibrary().utility("compaction", profile: .compact)) ?? ""
    }

    /// The text that stands in for the conversation before a summary.
    public static func compactionSummary(_ summary: String) -> String {
        PromptLibrary().compactionSummaryPrefix(.compact) + summary
    }
}
