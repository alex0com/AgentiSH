import AgentCore
import Foundation

/// read_file, write_file, edit_file, list_files, find_files and grep.
///
/// Files in the project are read and written directly (much faster than through the emulator).
/// Other paths go through commands in iSH.
struct FileTools: Sendable {
    let paths: GuestPaths
    let runner: any CommandRunner

    /// Folders that list_files, find_files and grep don't walk into.
    static let skippedFolders: Set<String> = [".git", "node_modules", "__pycache__", ".venv", "venv", ".cache", ".mypy_cache", ".pytest_cache", "dist", "build", ".next"]
    static let maxReadBytes = 4 << 20
    static let maxGrepFileBytes = 2 << 20
    static let maxLineLength = 500
    static let maxEntries = 200

    // MARK: read_file

    func read(path: String, startLine: Int?, maxLines: Int?) async -> ToolResult {
        let location = paths.resolve(path)
        let shown = paths.display(location.guestPath)
        let data: Data
        switch await load(location) {
        case .failure(let message): return .text(message, isError: true)
        case .success(let loaded): data = loaded
        }
        if Self.isBinary(data) {
            return .text("\(shown) is a binary file (\(Self.bytes(data.count))); read_file shows text only.", isError: true)
        }
        let lines = Self.lines(String(decoding: data, as: UTF8.self))
        if lines.isEmpty { return .text("\(shown) is empty.") }
        let start = max(1, startLine ?? 1)
        guard start <= lines.count else {
            return .text("\(shown) has only \(lines.count) lines; start_line \(start) is past the end.", isError: true)
        }
        let count = max(1, min(maxLines ?? 300, 2000))
        let end = min(lines.count, start + count - 1)
        let width = String(end).count
        var output = start == 1 && end == lines.count ? "\(shown) (\(lines.count) lines)\n" : "\(shown) (lines \(start)-\(end) of \(lines.count))\n"
        for number in start...end {
            var line = lines[number - 1]
            if line.count > Self.maxLineLength { line = String(line.prefix(Self.maxLineLength)) + " …" }
            output += String(repeating: " ", count: width - String(number).count) + "\(number)  \(line)\n"
        }
        if end < lines.count {
            output += "(\(lines.count - end) more lines: read again with start_line=\(end + 1))"
        }
        return .text(output.trimmingCharacters(in: .newlines))
    }

    // MARK: write_file

    func write(path: String, content: String) async -> ToolResult {
        let location = paths.resolve(path)
        let shown = paths.display(location.guestPath)
        let data = Data(content.utf8)
        var existed = false
        switch location {
        case .host(let url, _):
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) {
                if isDirectory.boolValue { return .text("\(shown) is a folder.", isError: true) }
                existed = true
            }
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: url, options: .atomic)
            } catch {
                return .text("Couldn't write \(shown): \(error.localizedDescription)", isError: true)
            }
        case .guest(let guest):
            if let error = await writeInGuest(guest, data: data) { return .text("Couldn't write \(shown): \(error)", isError: true) }
        }
        let lineCount = Self.lines(content).count
        return .text("\(existed ? "Overwrote" : "Wrote") \(shown): \(lineCount) line\(lineCount == 1 ? "" : "s"), \(Self.bytes(data.count)).")
    }

    // MARK: edit_file

    func edit(path: String, oldText: String, newText: String, replaceAll: Bool) async -> ToolResult {
        let location = paths.resolve(path)
        let shown = paths.display(location.guestPath)
        guard !oldText.isEmpty else {
            return .text("old_text is empty. To create a file or replace all of it, use write_file.", isError: true)
        }
        guard oldText != newText else { return .text("old_text and new_text are the same; nothing to change.", isError: true) }
        let data: Data
        switch await load(location) {
        case .failure(let message): return .text(message, isError: true)
        case .success(let loaded): data = loaded
        }
        if Self.isBinary(data) { return .text("\(shown) is a binary file.", isError: true) }
        let original = String(decoding: data, as: UTF8.self)

        switch TextEdit.apply(to: original, oldText: oldText, newText: newText, replaceAll: replaceAll) {
        case .failure(let message):
            return .text(message.replacingOccurrences(of: "{file}", with: shown), isError: true)
        case .success(let updated, let note, let firstLine):
            let result = await write(location: location, data: Data(updated.text.utf8))
            if let result { return .text("Couldn't write \(shown): \(result)", isError: true) }
            var message = "Edited \(shown): replaced \(updated.count) place\(updated.count == 1 ? "" : "s")"
            if let note { message += " (\(note))" }
            message += ".\n" + Self.excerpt(updated.text, aroundLine: firstLine, newLineCount: Self.lines(newText).count)
            return .text(message)
        }
    }

    // MARK: list_files

    func list(path: String?, depth: Int?) async -> ToolResult {
        let location = paths.resolve(path ?? ".")
        let shown = paths.display(location.guestPath)
        let depth = max(1, min(depth ?? 2, 6))
        guard case .host(let root, _) = location else {
            return await guestCommand("find \(Self.quote(location.guestPath)) -maxdepth \(depth) | head -n \(Self.maxEntries)")
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory) else {
            return .text("\(shown) doesn't exist.", isError: true)
        }
        guard isDirectory.boolValue else { return .text("\(shown) is a file. Use read_file to read it.", isError: true) }
        var lines: [String] = []
        var remaining = 0
        func walk(_ url: URL, level: Int) {
            let children = Self.children(of: url)
            for (child, isFolder) in children {
                if lines.count >= Self.maxEntries { remaining += 1; continue }
                let indent = String(repeating: "  ", count: level)
                if isFolder {
                    let skipped = Self.skippedFolders.contains(child.lastPathComponent)
                    lines.append("\(indent)\(child.lastPathComponent)/" + (skipped ? " (not listed)" : ""))
                    if !skipped, level + 1 < depth { walk(child, level: level + 1) }
                } else {
                    let size = (try? child.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                    lines.append("\(indent)\(child.lastPathComponent)  \(Self.bytes(size))")
                }
            }
        }
        walk(root, level: 0)
        if lines.isEmpty { return .text("\(shown) is an empty folder.") }
        var output = (shown == "." ? "Project folder" : shown + "/") + "\n" + lines.joined(separator: "\n")
        if remaining > 0 { output += "\n… \(remaining) more entries" }
        return .text(output)
    }

    // MARK: find_files

    func find(pattern: String, path: String?) async -> ToolResult {
        let pattern = pattern.trimmingCharacters(in: .whitespaces)
        guard !pattern.isEmpty else { return .text("pattern is empty. Example: *.py or src/**/*.js", isError: true) }
        let location = paths.resolve(path ?? ".")
        guard case .host(let root, _) = location else {
            return await guestCommand("find \(Self.quote(location.guestPath)) -name \(Self.quote(pattern)) | head -n \(Self.maxEntries)")
        }
        let glob = Glob(pattern)
        var found: [String] = []
        var more = 0
        for (url, relative) in Self.files(under: root) {
            let target = glob.matchesPaths ? relative : url.lastPathComponent
            guard glob.matches(target) else { continue }
            if found.count < Self.maxEntries {
                found.append(paths.display(paths.guestPath(forHost: url)))
            } else {
                more += 1
            }
        }
        if found.isEmpty { return .text("No files match \(pattern).") }
        var output = found.sorted().joined(separator: "\n")
        if more > 0 { output += "\n… \(more) more" }
        return .text(output)
    }

    // MARK: grep

    func grep(pattern: String, path: String?, fileGlob: String?, ignoreCase: Bool) async -> ToolResult {
        guard !pattern.isEmpty else { return .text("pattern is empty.", isError: true) }
        let location = paths.resolve(path ?? ".")
        guard case .host(let root, _) = location else {
            let flags = ignoreCase ? "-rniE" : "-rnE"
            return await guestCommand("grep \(flags) -- \(Self.quote(pattern)) \(Self.quote(location.guestPath)) | head -n \(Self.maxEntries)")
        }
        var options: NSRegularExpression.Options = []
        if ignoreCase { options.insert(.caseInsensitive) }
        var literal = false
        let regex: NSRegularExpression
        if let compiled = try? NSRegularExpression(pattern: pattern, options: options) {
            regex = compiled
        } else {
            // Not a valid regex (an unbalanced bracket, say): search for the text as written.
            literal = true
            regex = try! NSRegularExpression(pattern: NSRegularExpression.escapedPattern(for: pattern), options: options)
        }
        let glob = fileGlob.flatMap { $0.isEmpty ? nil : Glob($0) }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory) else {
            return .text("\(paths.display(location.guestPath)) doesn't exist.", isError: true)
        }
        let candidates: [(URL, String)] = isDirectory.boolValue
            ? Self.files(under: root).sorted { $0.1.localizedStandardCompare($1.1) == .orderedAscending }
            : [(root, root.lastPathComponent)]
        var matches: [String] = []
        var more = 0
        for (url, relative) in candidates {
            if let glob, !glob.matches(glob.matchesPaths ? relative : url.lastPathComponent) { continue }
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            guard size <= Self.maxGrepFileBytes, let data = try? Data(contentsOf: url), !Self.isBinary(data) else { continue }
            let shown = paths.display(paths.guestPath(forHost: url))
            for (index, line) in Self.lines(String(decoding: data, as: UTF8.self)).enumerated() {
                guard regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil else { continue }
                if matches.count >= Self.maxEntries { more += 1; continue }
                var text = line.trimmingCharacters(in: .whitespaces)
                if text.count > 200 { text = String(text.prefix(200)) + " …" }
                matches.append("\(shown):\(index + 1): \(text)")
            }
        }
        let note = literal ? " (searched as plain text: the pattern isn't a valid regex)" : ""
        if matches.isEmpty { return .text("No matches for \(pattern)\(note).") }
        var output = matches.joined(separator: "\n")
        if more > 0 { output += "\n… \(more) more matches. Narrow the search with path or file_glob." }
        if literal { output = "Searched as plain text: the pattern isn't a valid regex.\n" + output }
        return .text(output)
    }

    // MARK: Reading and writing

    enum Loaded {
        case success(Data)
        case failure(String)
    }

    private func load(_ location: GuestPaths.Location) async -> Loaded {
        let shown = paths.display(location.guestPath)
        switch location {
        case .host(let url, _):
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
                return .failure("\(shown) doesn't exist. Use list_files or find_files to see what's there.")
            }
            if isDirectory.boolValue { return .failure("\(shown) is a folder. Use list_files to see what's in it.") }
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            if size > Self.maxReadBytes {
                return .failure("\(shown) is \(Self.bytes(size)), too large to read. Use grep to find the lines you need.")
            }
            do {
                return .success(try Data(contentsOf: url))
            } catch {
                return .failure("Couldn't read \(shown): \(error.localizedDescription)")
            }
        case .guest(let guest):
            do {
                let result = try await runner.exec(.shell("if [ -d \"$1\" ]; then echo 'is a folder' >&2; exit 2; fi; cat -- \"$1\"", workdir: paths.projectGuest, timeout: .seconds(30), captureLimit: Self.maxReadBytes).appendingArgument(guest))
                if result.exitCode != 0 {
                    let message = result.stderr.string.trimmingCharacters(in: .whitespacesAndNewlines)
                    return .failure("Couldn't read \(shown): \(message.isEmpty ? "exit \(result.exitCode)" : message)")
                }
                if result.stdout.droppedBytes > 0 {
                    return .failure("\(shown) is too large to read. Use grep to find the lines you need.")
                }
                return .success(result.stdout.data)
            } catch {
                return .failure("Couldn't read \(shown): \(error.localizedDescription)")
            }
        }
    }

    /// Writes data to a resolved location; returns an error message on failure.
    private func write(location: GuestPaths.Location, data: Data) async -> String? {
        switch location {
        case .host(let url, _):
            do {
                try data.write(to: url, options: .atomic)
                return nil
            } catch {
                return error.localizedDescription
            }
        case .guest(let guest):
            return await writeInGuest(guest, data: data)
        }
    }

    private func writeInGuest(_ guest: String, data: Data) async -> String? {
        do {
            let spec = ExecSpec.shell("mkdir -p \"$(dirname \"$1\")\" && cat > \"$1\"", stdin: data, workdir: paths.projectGuest, timeout: .seconds(30)).appendingArgument(guest)
            let result = try await runner.exec(spec)
            guard result.exitCode == 0 else {
                let message = result.stderr.string.trimmingCharacters(in: .whitespacesAndNewlines)
                return message.isEmpty ? "exit \(result.exitCode)" : message
            }
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private func guestCommand(_ script: String) async -> ToolResult {
        do {
            let result = try await runner.exec(.shell(script, workdir: paths.projectGuest, timeout: .seconds(60), captureLimit: 256 << 10))
            let output = result.stdout.string.trimmingCharacters(in: .newlines)
            let errors = result.stderr.string.trimmingCharacters(in: .whitespacesAndNewlines)
            if output.isEmpty && !errors.isEmpty { return .text(errors, isError: true) }
            return .text(output.isEmpty ? "(nothing found)" : output)
        } catch {
            return .text(error.localizedDescription, isError: true)
        }
    }

    // MARK: Helpers

    /// Lines of a text, without the final empty line a trailing newline makes.
    static func lines(_ text: String) -> [String] {
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            line.hasSuffix("\r") ? String(line.dropLast()) : String(line)
        }
        if lines.last == "" { lines.removeLast() }
        return lines
    }

    static func isBinary(_ data: Data) -> Bool {
        data.prefix(8192).contains(0)
    }

    static func bytes(_ count: Int) -> String {
        if count < 1024 { return "\(count) B" }
        if count < 1 << 20 { return String(format: "%.1f KB", Double(count) / 1024) }
        return String(format: "%.1f MB", Double(count) / Double(1 << 20))
    }

    static func quote(_ string: String) -> String {
        "'" + string.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// A folder's entries, folders first, then by name; hidden files included.
    static func children(of url: URL) -> [(URL, Bool)] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey])) ?? []
        return urls.map { child in (child, (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false) }
            .filter { $0.0.lastPathComponent != ".DS_Store" }
            .sorted { lhs, rhs in
                if lhs.1 != rhs.1 { return lhs.1 }
                return lhs.0.lastPathComponent.localizedStandardCompare(rhs.0.lastPathComponent) == .orderedAscending
            }
    }

    /// Every file under `root` (skipping `skippedFolders`), with its path relative to `root`.
    static func files(under root: URL) -> [(URL, String)] {
        var result: [(URL, String)] = []
        func walk(_ url: URL, prefix: String) {
            for (child, isFolder) in children(of: url) {
                let relative = prefix.isEmpty ? child.lastPathComponent : prefix + "/" + child.lastPathComponent
                if isFolder {
                    if !skippedFolders.contains(child.lastPathComponent) { walk(child, prefix: relative) }
                } else {
                    result.append((child, relative))
                }
                if result.count > 20_000 { return }
            }
        }
        walk(root, prefix: "")
        return result
    }

    /// A few numbered lines around an edit, so the model sees the result without reading again.
    static func excerpt(_ text: String, aroundLine line: Int, newLineCount: Int) -> String {
        let lines = Self.lines(text)
        guard !lines.isEmpty else { return "(the file is now empty)" }
        let start = max(1, line - 2)
        let end = min(lines.count, line + max(newLineCount, 1) + 1)
        guard start <= end else { return "" }
        let width = String(end).count
        return (start...end).map { number in
            var content = lines[number - 1]
            if content.count > maxLineLength { content = String(content.prefix(maxLineLength)) + " …" }
            return String(repeating: " ", count: width - String(number).count) + "\(number)  \(content)"
        }.joined(separator: "\n")
    }
}

extension ExecSpec {
    /// Adds a positional argument for the `sh -c` script (`$1`, `$2`…).
    func appendingArgument(_ argument: String) -> ExecSpec {
        var copy = self
        if copy.argv.count == 3 { copy.argv.append("sh") }
        copy.argv.append(argument)
        return copy
    }
}
