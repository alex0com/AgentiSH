import Foundation
import Testing
@testable import AgentPrompt

@Suite("Prompt library")
struct PromptLibraryTests {
    let library = PromptLibrary()

    var debian: PromptContext {
        var context = PromptContext.sample
        context.date = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 23, hour: 12))!
        return context
    }

    @Test func compactPromptIsShortAndComplete() throws {
        let prompt = try library.systemPrompt(.compact, context: debian)
        #expect(prompt.hasPrefix("You are a coding agent on an iPhone. You work in the project folder /projects/demo in the project's Linux.\n\nAbout this Linux:\n- Debian GNU/Linux 13 (trixie), 64-bit ARM"))
        #expect(prompt.contains("install_package tool (apt)"))
        #expect(prompt.contains("How to work:\n- Use read_file"))
        #expect(prompt.contains("Files in the project: main.py, README.md, src/"))
        #expect(prompt.hasSuffix("Project instructions (AGENT.md):\nRun `python3 -m pytest` before you finish."))
        #expect(!prompt.contains("musl"))
        #expect(!prompt.contains("{{") && !prompt.contains("{%"))
        #expect(prompt.utf8.count < 2000, "the compact prompt stays small for on-device models")
    }

    @Test func fullPromptHasEverySection() throws {
        let prompt = try library.systemPrompt(.full, context: debian)
        for heading in ["# Talking to the user", "# Accuracy", "# Doing the work", "# Using the tools", "# Writing code", "# Safety", "# Git", "# Environment", "# Project instructions (AGENT.md)"] {
            #expect(prompt.contains(heading), "\(heading)")
        }
        #expect(prompt.hasPrefix("You are Local Agent Shell"))
        #expect(prompt.contains("Commands run in Debian GNU/Linux 13 (trixie), a 64-bit ARM (aarch64) Linux"))
        #expect(prompt.contains("`install_package` (apt)"))
        #expect(prompt.contains("- Model: qwen3.5-4b"))
        #expect(prompt.hasSuffix("Today's date is 2026-12-23."))
        #expect(!prompt.contains("{{") && !prompt.contains("{%"))
        #expect(prompt.utf8.count < 12_000)
        #expect(prompt.utf8.count > (try library.systemPrompt(.compact, context: debian)).utf8.count * 3)
    }

    @Test func conditionalsFollowTheContext() throws {
        var context = PromptContext.sample
        context.projectInstructions = nil
        context.musl = true
        context.model = ""
        let full = try library.systemPrompt(.full, context: context)
        #expect(!full.contains("# Project instructions"))
        #expect(full.contains("The C library is musl"))
        #expect(!full.contains("- Model:"))
        let compact = try library.systemPrompt(.compact, context: context)
        #expect(compact.contains("musl libc"))
        #expect(!compact.contains("Project instructions"))
    }

    @Test func toolDescriptionsDifferPerProfile() throws {
        let compact = try #require(try library.toolDescription("run_command", profile: .compact, context: debian))
        let full = try #require(try library.toolDescription("run_command", profile: .full, context: debian))
        #expect(compact == "Run a shell command in the project folder (/bin/sh on Debian GNU/Linux 13 (trixie)). Returns the exit code and output.")
        #expect(full.count > compact.count * 2)
        for entry in library.entries(.compact, kind: .tool) {
            let text = try PromptTemplate.render(entry, context: PromptContext())
            #expect(text.count < 140, "\(entry.id) stays one short line")
        }
        #expect(Set(library.entries(.full, kind: .tool).map(\.title)) == Set(library.entries(.compact, kind: .tool).map(\.title)))
    }

    @Test func editsOverrideBuiltInsAndResetRemovesThem() throws {
        var library = library
        var entry = try #require(library.entry(id: "compact.system.work"))
        entry.text = "Work carefully."
        library.save(entry)
        #expect(library.isModified("compact.system.work"))
        #expect(try library.systemPrompt(.compact, context: debian).contains("\n\nWork carefully.\n\n"))
        #expect(try !library.systemPrompt(.full, context: debian).contains("Work carefully."))

        entry.enabled = false
        library.save(entry)
        #expect(try !library.systemPrompt(.compact, context: debian).contains("Work carefully."))

        library.remove(id: "compact.system.work")
        #expect(!library.isModified("compact.system.work"))
        #expect(library.stored.isEmpty)
        #expect(try library.systemPrompt(.compact, context: debian).contains("How to work:"))

        // Saving a built-in unchanged keeps no copy.
        library.save(try #require(library.builtIn(id: "full.system.git")))
        #expect(library.stored.isEmpty)
    }

    @Test func addedSectionsGoInOrder() throws {
        var library = library
        var added = PromptEntry.custom(profile: .compact, order: 250)
        added.text = "Answer in English."
        library.save(added)
        let prompt = try library.systemPrompt(.compact, context: debian)
        let work = try #require(prompt.range(of: "How to work:"))
        let custom = try #require(prompt.range(of: "Answer in English."))
        let date = try #require(prompt.range(of: "Today is"))
        #expect(work.lowerBound < custom.lowerBound && custom.lowerBound < date.lowerBound)
        #expect(added.isCustom)
    }

    @Test func brokenTemplatesNameTheirEntry() throws {
        var library = library
        var entry = try #require(library.entry(id: "full.system.identity"))
        entry.text = "{% if %}"
        library.save(entry)
        #expect(throws: PromptRenderError.self) { try library.systemPrompt(.full, context: debian) }
        do {
            _ = try library.systemPrompt(.full, context: debian)
        } catch let error as PromptRenderError {
            #expect(error.entryTitle == "Identity")
        }
    }

    @Test func utilities() throws {
        let compact = try #require(try library.utility("compaction", profile: .compact))
        #expect(compact.hasPrefix("The conversation is getting too long."))
        #expect(try library.utility("compaction", profile: .full)?.hasPrefix("Summarize this task so far.") == true)
        #expect(library.compactionSummaryPrefix(.compact) == "Summary of the conversation so far:\n\n")
        #expect(library.compactionSummaryPrefix(.full).hasPrefix("The earlier part of this task was summarized"))
        #expect(library.compactionSummaryPrefix(.full).hasSuffix("before you edit it.\n\n"))
    }

    @Test func profilesFollowTheConnection() {
        #expect(PromptProfile.automatic(isOnDevice: true) == .compact)
        #expect(PromptProfile.automatic(isOnDevice: false) == .full)
    }

    @Test func projectInstructionsComeFromTheFirstFile() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(ProjectInstructions.load(from: folder, limit: 100) == nil)
        try "claude".write(to: folder.appendingPathComponent("CLAUDE.md"), atomically: true, encoding: .utf8)
        #expect(ProjectInstructions.load(from: folder, limit: 100)?.fileName == "CLAUDE.md")
        try String(repeating: "a", count: 300).write(to: folder.appendingPathComponent("AGENT.md"), atomically: true, encoding: .utf8)
        let loaded = try #require(ProjectInstructions.load(from: folder, limit: 100))
        #expect(loaded.fileName == "AGENT.md")
        #expect(loaded.text.hasSuffix("[AGENT.md continues; 200 more bytes not included]"))
    }
}
