import Foundation

/// The agent's prompts. Kept short on purpose: small on-device models have little context and
/// follow short, concrete instructions best.
public enum AgentPrompts {
    /// The system prompt for an agent task.
    /// - Parameters:
    ///   - projectPath: the project folder inside iSH, e.g. `/projects/hello`.
    ///   - listing: the project's top-level files and folders.
    ///   - instructions: the project's `AGENT.md`, if any.
    public static func system(projectPath: String, date: Date = Date(), listing: [String], instructions: String?) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        let files = listing.isEmpty ? "(empty)" : listing.prefix(30).joined(separator: ", ") + (listing.count > 30 ? ", …" : "")
        var prompt = """
        You are a coding agent on an iPhone. You work in the project folder \(projectPath) inside iSH.

        About iSH:
        - Alpine Linux, 32-bit x86, emulated. Not a full Linux distro. Commands run slowly.
        - Install software with the install_package tool (Alpine apk). Never apt, yum or brew.
          Alpine names: python3, py3-pip, build-base (gcc, make), nodejs, npm, git, curl, bash.
        - The shell is BusyBox sh. Many commands have fewer options than on Ubuntu.
        - musl libc: programs built for glibc or 64-bit don't run. No systemd, no services, no Docker.
        - You are root. There is no sudo.

        How to work:
        - Use read_file, list_files, find_files and grep to look at files, not cat or ls.
        - Use edit_file for small changes and write_file for new files.
        - Use run_command to run programs, scripts and tests. Keep commands short.
        - Do one step at a time. Check each result before the next step.
        - When the task is done, say what you did in a few sentences.

        Today is \(formatter.string(from: date)). Files in the project: \(files)
        """
        if let instructions = instructions?.trimmingCharacters(in: .whitespacesAndNewlines), !instructions.isEmpty {
            prompt += "\n\nProject instructions (AGENT.md):\n" + String(instructions.prefix(2000))
        }
        return prompt
    }

    /// Asks for a summary that replaces the conversation so far when the context fills up.
    public static let compaction = """
    The conversation is getting too long. Write a short summary that lets you continue the task \
    without the earlier messages. Use these headings:
    Goal: what the user asked for.
    Done: what you did and what you learned.
    Files: the files you created or changed.
    Next: what is left to do.
    Write only the summary.
    """

    /// The text that stands in for the conversation before a summary.
    public static func compactionSummary(_ summary: String) -> String {
        "Summary of the conversation so far:\n\n" + summary
    }
}
