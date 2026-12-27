import AgentCore
import Foundation

/// State the tools keep for the whole app session.
public actor AgentToolState {
    /// `apk update` ran in this session.
    private(set) var packageIndexReady = false

    public init() {}

    func markPackageIndexReady() { packageIndexReady = true }
}

/// run_command and install_package.
struct ShellTools: Sendable {
    let paths: GuestPaths
    let runner: any CommandRunner
    let state: AgentToolState
    let outputLimit: Int

    static let defaultTimeout = 60
    static let maxTimeout = 600

    // MARK: run_command

    func run(command raw: String, timeoutSeconds: Int?) async -> ToolResult {
        var command = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty else { return .text("command is empty.", isError: true) }
        var notes: [String] = []

        if let refusal = Self.refusal(for: command) { return .text(refusal, isError: true) }
        if let withoutSudo = Self.removingSudo(command) {
            command = withoutSudo
            notes.append("Removed sudo: you are root in iSH.")
        }

        let timeout = min(max(timeoutSeconds ?? Self.defaultTimeout, 1), Self.maxTimeout)
        let result: ExecResult
        do {
            result = try await runner.exec(ExecSpec(
                argv: ["/bin/sh", "-c", command],
                workdir: paths.projectGuest,
                timeout: .seconds(timeout),
                captureLimit: max(outputLimit * 4, 64 << 10)
            ))
        } catch is CancellationError {
            return .text("Cancelled.", isError: true)
        } catch {
            return .text("Couldn't run the command: \(error.localizedDescription)", isError: true)
        }

        var output = Self.format(result, outputLimit: outputLimit)
        if result.timedOut {
            output += "\n\nStopped after \(timeout) seconds. Give a larger timeout_seconds (up to \(Self.maxTimeout)), or run a long program in the background: nohup cmd > out.log 2>&1 &"
        } else if result.exitCode == 127, let missing = Self.missingCommand(in: result.stderr.string) {
            output += "\n\n" + (await installHint(for: missing))
        }
        if !notes.isEmpty { output = notes.joined(separator: " ") + "\n" + output }
        return .text(output, isError: result.timedOut || result.exitCode != 0)
    }

    /// Commands that can't work in iSH, answered with what to do instead.
    static func refusal(for command: String) -> String? {
        for segment in segments(command) {
            var words = segment.split(whereSeparator: \.isWhitespace).map(String.init)
            if words.first == "sudo" { words.removeFirst() }
            guard let first = words.first else { continue }
            switch first {
            case "apt", "apt-get", "aptitude", "yum", "dnf", "brew", "pacman", "zypper", "snap", "port":
                let wanted = words.drop { $0 != "install" && $0 != "add" && $0 != "-S" }.dropFirst().filter { !$0.hasPrefix("-") }
                let packages = PackageNames.alpine(for: Array(wanted)).packages
                let example = packages.isEmpty ? #"install_package(["python3"])"# : "install_package([\(packages.map { "\"\($0)\"" }.joined(separator: ", "))])"
                return "\(first) doesn't exist here: this is Alpine Linux (iSH), which uses apk. Use the install_package tool, for example \(example)."
            case "systemctl", "service", "journalctl":
                return "iSH has no init system or services. Run the program directly, or in the background: nohup program > program.log 2>&1 &"
            case "docker", "podman":
                return "Docker can't run in iSH. Install what you need with install_package and run it directly."
            default:
                continue
            }
        }
        return nil
    }

    /// The command without a leading `sudo`, or `nil` when there is none.
    static func removingSudo(_ command: String) -> String? {
        guard command.hasPrefix("sudo ") else { return nil }
        var rest = command.dropFirst(5).drop(while: \.isWhitespace)
        // sudo -E / -H / -u root …
        while rest.hasPrefix("-") {
            let flag = rest.prefix { !$0.isWhitespace }
            rest = rest.dropFirst(flag.count).drop(while: \.isWhitespace)
            if flag == "-u" { rest = rest.drop { !$0.isWhitespace }.drop(while: \.isWhitespace) }
        }
        return rest.isEmpty ? nil : String(rest)
    }

    /// The parts of a command line separated by `&&`, `||` and `;`.
    static func segments(_ command: String) -> [String] {
        command.replacingOccurrences(of: "&&", with: ";").replacingOccurrences(of: "||", with: ";")
            .split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
    }

    /// `sh: python: not found` (BusyBox) or `sh: python: command not found` (bash) → `python`.
    static func missingCommand(in stderr: String) -> String? {
        for line in stderr.split(separator: "\n") {
            let parts = line.components(separatedBy: ": ")
            let last = parts.last?.trimmingCharacters(in: .whitespaces)
            guard parts.count >= 2, last == "not found" || last == "command not found" else { continue }
            let name = parts[parts.count - 2].trimmingCharacters(in: .whitespaces)
            if !name.isEmpty, !name.contains(" ") { return (name as NSString).lastPathComponent }
        }
        return nil
    }

    private func installHint(for command: String) async -> String {
        var package = PackageNames.packageProviding(command: command)
        if package == nil {
            package = await search(["cmd:\(command)"]).first
        }
        if let package {
            return "\(command) is not installed. Install it with install_package([\"\(package)\"])."
        }
        return "\(command) is not installed. Find its package with install_package, or search with run_command: apk search \(command)"
    }

    /// Exit code, then stdout, then stderr, each capped.
    static func format(_ result: ExecResult, outputLimit: Int) -> String {
        let stdout = result.stdout.string.trimmingCharacters(in: .newlines)
        let stderr = result.stderr.string.trimmingCharacters(in: .newlines)
        var text = "exit \(result.exitCode)"
        if stdout.isEmpty && stderr.isEmpty { return text + " (no output)" }
        // Errors are usually what matters: stderr gets up to a third of the room when both are long.
        let stderrRoom = stdout.isEmpty ? outputLimit : min(stderr.utf8.count, outputLimit / 3)
        let stdoutRoom = max(outputLimit - stderrRoom, 256)
        if !stdout.isEmpty {
            text += "\n" + OutputCap.apply(stdout, limit: stdoutRoom)
            if result.stdout.droppedBytes > 0 { text += "\n[\(result.stdout.droppedBytes) more bytes of output not captured]" }
        }
        if !stderr.isEmpty {
            text += "\n[stderr]\n" + OutputCap.apply(stderr, limit: max(stderrRoom, 256))
        }
        return text
    }

    // MARK: install_package

    func install(packages requested: [String]) async -> ToolResult {
        let names = requested.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard !names.isEmpty else { return .text(#"packages is empty. Example: install_package(["python3"])"#, isError: true) }
        let invalid = names.filter { !PackageNames.isValid($0) }
        guard invalid.isEmpty else {
            return .text("Not valid package names: \(invalid.joined(separator: ", ")). Give names only, like python3 or py3-pip.", isError: true)
        }
        let mapped = PackageNames.alpine(for: names)
        var lines: [String] = []
        if !mapped.renamed.isEmpty {
            lines.append("Alpine names: " + mapped.renamed.map { "\($0.from) → \($0.to)" }.joined(separator: ", "))
        }

        if !(await state.packageIndexReady) {
            let update = try? await runner.exec(.shell("apk update", workdir: paths.projectGuest, timeout: .seconds(180), captureLimit: 64 << 10))
            if let update, update.exitCode == 0 {
                await state.markPackageIndexReady()
            } else {
                let detail = update.map { Self.format($0, outputLimit: 1500) } ?? "apk didn't run"
                return .text((lines + ["Couldn't update the package index (is the iPhone online?).", detail]).joined(separator: "\n"), isError: true)
            }
        }

        let quoted = mapped.packages.map(FileTools.quote).joined(separator: " ")
        let result: ExecResult
        do {
            result = try await runner.exec(.shell("apk add --no-progress \(quoted)", workdir: paths.projectGuest, timeout: .seconds(Self.maxTimeout), captureLimit: 256 << 10))
        } catch is CancellationError {
            return .text("Cancelled.", isError: true)
        } catch {
            return .text("Couldn't run apk: \(error.localizedDescription)", isError: true)
        }

        if result.exitCode == 0 {
            lines.append("Installed: \(mapped.packages.joined(separator: " "))")
            let tail = result.stdout.string.split(separator: "\n").suffix(3).joined(separator: "\n")
            if !tail.isEmpty { lines.append(tail) }
            return .text(lines.joined(separator: "\n"))
        }

        let output = result.stdout.string + "\n" + result.stderr.string
        let missing = Self.unknownPackages(in: output)
        if missing.isEmpty {
            lines.append("apk add failed.")
            lines.append(Self.format(result, outputLimit: 2000))
            return .text(lines.joined(separator: "\n"), isError: true)
        }
        for name in missing {
            let suggestions = await search([name, "cmd:\(name)"])
            if suggestions.isEmpty {
                lines.append("No package named \(name).")
            } else {
                lines.append("No package named \(name). Similar packages: \(suggestions.joined(separator: ", "))")
            }
        }
        lines.append("Nothing was installed. Try again with the right names.")
        return .text(lines.joined(separator: "\n"), isError: true)
    }

    /// Names apk couldn't find: `  foo (no such package):`.
    static func unknownPackages(in output: String) -> [String] {
        output.split(separator: "\n").compactMap { line in
            guard line.contains("(no such package)") else { return nil }
            return line.trimmingCharacters(in: .whitespaces).components(separatedBy: " ").first
        }
    }

    /// `apk search -q` for each query, merged, at most 8 names.
    private func search(_ queries: [String]) async -> [String] {
        var names: [String] = []
        for query in queries {
            guard let result = try? await runner.exec(.shell("apk search -q \(FileTools.quote(query)) | head -n 8", workdir: paths.projectGuest, timeout: .seconds(30), captureLimit: 16 << 10)),
                  result.exitCode == 0 else { continue }
            for name in result.stdout.string.split(separator: "\n").map(String.init) where !names.contains(name) {
                names.append(name)
            }
        }
        return Array(names.prefix(8))
    }
}

/// Package names from other systems, in Alpine.
enum PackageNames {
    /// Debian, Homebrew and common short names → Alpine package names.
    static let aliases: [String: [String]] = [
        "python": ["python3"], "python3-pip": ["py3-pip"], "pip": ["py3-pip"], "pip3": ["py3-pip"],
        "python3-venv": ["python3"], "python-is-python3": ["python3"],
        "build-essential": ["build-base"], "gcc": ["build-base"], "g++": ["build-base"], "cc": ["build-base"],
        "clang": ["clang"], "node": ["nodejs"], "nodejs-npm": ["npm"],
        "ssh": ["openssh-client"], "openssh": ["openssh-client"], "golang": ["go"], "rustc": ["rust"],
        "sqlite3": ["sqlite"], "libsqlite3-dev": ["sqlite-dev"], "libssl-dev": ["openssl-dev"],
        "dnsutils": ["bind-tools"], "netcat": ["netcat-openbsd"], "nc": ["netcat-openbsd"],
        "ps": ["procps"], "rg": ["ripgrep"], "fd-find": ["fd"], "lua": ["lua5.4"],
        "vim-nox": ["vim"], "neovim": ["neovim"], "xz-utils": ["xz"], "zlib1g-dev": ["zlib-dev"],
    ]

    /// Commands → the package that provides them, for "not found" hints without a network call.
    static let commands: [String: String] = [
        "python": "python3", "python3": "python3", "pip": "py3-pip", "pip3": "py3-pip",
        "node": "nodejs", "npm": "npm", "npx": "npm", "gcc": "build-base", "cc": "build-base",
        "g++": "build-base", "make": "build-base", "git": "git", "curl": "curl", "bash": "bash",
        "rg": "ripgrep", "jq": "jq", "vim": "vim", "nano": "nano", "ssh": "openssh-client",
        "sqlite3": "sqlite", "go": "go", "ruby": "ruby", "perl": "perl", "lua": "lua5.4",
        "file": "file", "less": "less", "tree": "tree", "zip": "zip", "htop": "htop",
        "clang": "clang", "cargo": "cargo", "rustc": "rust", "php": "php83", "tmux": "tmux",
    ]

    struct Mapped: Equatable {
        var packages: [String]
        var renamed: [(from: String, to: String)]

        static func == (lhs: Mapped, rhs: Mapped) -> Bool {
            lhs.packages == rhs.packages && lhs.renamed.map(\.from) == rhs.renamed.map(\.from) && lhs.renamed.map(\.to) == rhs.renamed.map(\.to)
        }
    }

    static func alpine(for names: [String]) -> Mapped {
        var packages: [String] = []
        var renamed: [(String, String)] = []
        for name in names {
            let lowered = name.lowercased()
            let targets = aliases[lowered] ?? [name]
            if targets != [name] { renamed.append((name, targets.joined(separator: " "))) }
            for target in targets where !packages.contains(target) { packages.append(target) }
        }
        return Mapped(packages: packages, renamed: renamed)
    }

    static func packageProviding(command: String) -> String? {
        commands[command]
    }

    static func isValid(_ name: String) -> Bool {
        !name.isEmpty && name.count < 100 && name.allSatisfy { $0.isLetter || $0.isNumber || "._+-".contains($0) } && !name.hasPrefix("-")
    }
}
