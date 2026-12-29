import AgentCore
import Foundation

/// State the tools keep for the whole app session.
public actor AgentToolState {
    /// Projects whose package index was updated in this session, by project folder.
    private var updatedIndexes: Set<String> = []

    public init() {}

    func isPackageIndexReady(_ project: String) -> Bool { updatedIndexes.contains(project) }

    func markPackageIndexReady(_ project: String) { updatedIndexes.insert(project) }
}

/// run_command and install_package.
struct ShellTools: Sendable {
    let paths: GuestPaths
    let runner: any CommandRunner
    let system: LinuxSystem
    let state: AgentToolState
    let outputLimit: Int

    static let defaultTimeout = 60
    static let maxTimeout = 600

    // MARK: run_command

    func run(command raw: String, timeoutSeconds: Int?) async -> ToolResult {
        var command = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty else { return .text("command is empty.", isError: true) }
        var notes: [String] = []

        if let refusal = Self.refusal(for: command, system: system) { return .text(refusal, isError: true) }
        if let withoutSudo = Self.removingSudo(command) {
            command = withoutSudo
            notes.append("Removed sudo: you are root.")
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

    /// Package managers that don't exist on `system`, answered with what to do instead.
    static func refusal(for command: String, system: LinuxSystem) -> String? {
        let manager = system.packageManager
        for segment in segments(command) {
            var words = segment.split(whereSeparator: \.isWhitespace).map(String.init)
            if words.first == "sudo" { words.removeFirst() }
            guard let first = words.first else { continue }
            guard PackageManager.allCommandNames.contains(first), !manager.commandNames.contains(first) else { continue }
            let wanted = words.drop { !["install", "add", "-S"].contains($0) }.dropFirst().filter { !$0.hasPrefix("-") }
            let packages = PackageNames.map(Array(wanted), for: manager).packages
            let example = packages.isEmpty ? #"install_package(["git"])"# : "install_package([\(packages.map { "\"\($0)\"" }.joined(separator: ", "))])"
            return "\(first) doesn't exist here: this is \(system.name), which uses \(manager.displayName). Use the install_package tool, for example \(example)."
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

    /// `sh: python: not found` (dash, BusyBox) or `sh: python: command not found` (bash) → `python`.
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
        let manager = system.packageManager
        var package = PackageNames.packageProviding(command: command, for: manager)
        if package == nil, manager == .apk {
            package = await search(["cmd:\(command)"]).first
        }
        if let package {
            return "\(command) is not installed. Install it with install_package([\"\(package)\"])."
        }
        if let search = manager.searchCommand(FileTools.quote(command)) {
            return "\(command) is not installed. Find its package with install_package, or search with run_command: \(search)"
        }
        return "\(command) is not installed. Find its package and install it with install_package."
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
            return .text("Not valid package names: \(invalid.joined(separator: ", ")). Give names only, like python3 or git.", isError: true)
        }
        let manager = system.packageManager
        let mapped = PackageNames.map(names, for: manager)
        let quoted = mapped.packages.map(FileTools.quote).joined(separator: " ")
        guard let installCommand = manager.installCommand(quoted) else {
            return .text("install_package doesn't know how to install packages on \(system.name). Use run_command with the system's package manager.", isError: true)
        }
        var lines: [String] = []
        if !mapped.renamed.isEmpty {
            lines.append("Package names here: " + mapped.renamed.map { "\($0.from) → \($0.to)" }.joined(separator: ", "))
        }

        if let update = manager.updateCommand, !(await state.isPackageIndexReady(paths.slug)) {
            let result = try? await runner.exec(.shell(update, workdir: paths.projectGuest, timeout: .seconds(300), captureLimit: 64 << 10))
            if let result, result.exitCode == 0 {
                await state.markPackageIndexReady(paths.slug)
            } else {
                let detail = result.map { Self.format($0, outputLimit: 1500) } ?? "\(manager.displayName) didn't run"
                return .text((lines + ["Couldn't update the package index (is the iPhone online?).", detail]).joined(separator: "\n"), isError: true)
            }
        }

        let result: ExecResult
        do {
            result = try await runner.exec(.shell(installCommand, workdir: paths.projectGuest, timeout: .seconds(Self.maxTimeout), captureLimit: 256 << 10))
        } catch is CancellationError {
            return .text("Cancelled.", isError: true)
        } catch {
            return .text("Couldn't run \(manager.displayName): \(error.localizedDescription)", isError: true)
        }

        if result.exitCode == 0 {
            lines.append("Installed: \(mapped.packages.joined(separator: " "))")
            let tail = result.stdout.string.split(separator: "\n").suffix(3).joined(separator: "\n")
            if !tail.isEmpty { lines.append(tail) }
            return .text(lines.joined(separator: "\n"))
        }

        let output = result.stdout.string + "\n" + result.stderr.string
        let missing = manager.unknownPackages(in: output)
        if missing.isEmpty {
            lines.append("\(manager.displayName) failed.")
            lines.append(Self.format(result, outputLimit: 2000))
            return .text(lines.joined(separator: "\n"), isError: true)
        }
        for name in missing {
            let suggestions = await search(manager == .apk ? [name, "cmd:\(name)"] : [name])
            if suggestions.isEmpty {
                lines.append("No package named \(name).")
            } else {
                lines.append("No package named \(name). Similar packages: \(suggestions.joined(separator: ", "))")
            }
        }
        lines.append("Nothing was installed. Try again with the right names.")
        return .text(lines.joined(separator: "\n"), isError: true)
    }

    /// The package manager's search for each query, merged, at most 8 names.
    private func search(_ queries: [String]) async -> [String] {
        var names: [String] = []
        for query in queries {
            guard let command = system.packageManager.searchCommand(FileTools.quote(query)),
                  let result = try? await runner.exec(.shell(command, workdir: paths.projectGuest, timeout: .seconds(60), captureLimit: 16 << 10)),
                  result.exitCode == 0 else { continue }
            for name in result.stdout.string.split(separator: "\n").map(String.init) where !names.contains(name) {
                names.append(name)
            }
        }
        return Array(names.prefix(8))
    }
}

/// Package names from other systems in the names of the system's package manager. Debian's names are
/// the common ground: other names map to them, and they map to each manager's.
enum PackageNames {
    /// Alpine, Arch, Homebrew and short names → Debian names.
    static let debianNames: [String: [String]] = [
        "python": ["python3"], "pip": ["python3-pip"], "pip3": ["python3-pip"], "py3-pip": ["python3-pip"],
        "python-pip": ["python3-pip"], "python-is-python3": ["python3"],
        "build-base": ["build-essential"], "base-devel": ["build-essential"], "gcc": ["build-essential"],
        "g++": ["build-essential"], "cc": ["build-essential"],
        "node": ["nodejs"], "nodejs-npm": ["npm"],
        "ssh": ["openssh-client"], "openssh": ["openssh-client"], "openssh-clients": ["openssh-client"],
        "golang": ["golang-go"], "go": ["golang-go"], "rust": ["rustc"],
        "sqlite": ["sqlite3"], "sqlite-dev": ["libsqlite3-dev"], "openssl-dev": ["libssl-dev"], "zlib-dev": ["zlib1g-dev"],
        "bind-tools": ["dnsutils"], "bind-utils": ["dnsutils"], "netcat": ["netcat-openbsd"], "nc": ["netcat-openbsd"],
        "ps": ["procps"], "procps-ng": ["procps"], "rg": ["ripgrep"], "fd": ["fd-find"], "lua": ["lua5.4"],
        "vim-nox": ["vim"], "xz": ["xz-utils"],
    ]

    /// Debian names → each manager's, where they differ.
    static let managerNames: [PackageManager: [String: [String]]] = [
        .apk: [
            "python3-pip": ["py3-pip"], "python3-venv": ["python3"], "build-essential": ["build-base"],
            "golang-go": ["go"], "rustc": ["rust"], "sqlite3": ["sqlite"], "libsqlite3-dev": ["sqlite-dev"],
            "libssl-dev": ["openssl-dev"], "zlib1g-dev": ["zlib-dev"], "dnsutils": ["bind-tools"], "fd-find": ["fd"],
            "xz-utils": ["xz"],
        ],
        .dnf: rpmNames(openSSH: "openssh-clients"),
        .tdnf: rpmNames(openSSH: "openssh-clients"),
        .zypper: rpmNames(openSSH: "openssh-clients"),
        .pacman: [
            "python3": ["python"], "python3-pip": ["python-pip"], "python3-venv": ["python"], "build-essential": ["base-devel"],
            "golang-go": ["go"], "rustc": ["rust"], "sqlite3": ["sqlite"], "libsqlite3-dev": ["sqlite"],
            "openssh-client": ["openssh"], "dnsutils": ["bind"], "netcat-openbsd": ["openbsd-netcat"], "procps": ["procps-ng"],
            "fd-find": ["fd"], "lua5.4": ["lua"], "xz-utils": ["xz"], "libssl-dev": ["openssl"], "zlib1g-dev": ["zlib"],
        ],
        .xbps: [
            "python3-venv": ["python3"], "build-essential": ["base-devel"], "golang-go": ["go"], "rustc": ["rust"],
            "sqlite3": ["sqlite"], "libsqlite3-dev": ["sqlite-devel"], "openssh-client": ["openssh"], "dnsutils": ["bind-utils"],
            "fd-find": ["fd"], "xz-utils": ["xz"], "libssl-dev": ["openssl-devel"], "zlib1g-dev": ["zlib-devel"],
        ],
    ]

    private static func rpmNames(openSSH: String) -> [String: [String]] {
        [
            "python3-venv": ["python3"], "build-essential": ["gcc", "gcc-c++", "make"], "golang-go": ["golang"],
            "rustc": ["rust", "cargo"], "sqlite3": ["sqlite"], "libsqlite3-dev": ["sqlite-devel"], "openssh-client": [openSSH],
            "dnsutils": ["bind-utils"], "procps": ["procps-ng"], "libssl-dev": ["openssl-devel"], "zlib1g-dev": ["zlib-devel"],
            "xz-utils": ["xz"], "lua5.4": ["lua"],
        ]
    }

    /// Commands → the Debian package that provides them, for "not found" hints without a network call.
    static let commands: [String: String] = [
        "python": "python3", "python3": "python3", "pip": "python3-pip", "pip3": "python3-pip",
        "node": "nodejs", "npm": "npm", "npx": "npm", "gcc": "build-essential", "cc": "build-essential",
        "g++": "build-essential", "make": "build-essential", "git": "git", "curl": "curl", "wget": "wget", "bash": "bash",
        "rg": "ripgrep", "jq": "jq", "vim": "vim", "nano": "nano", "ssh": "openssh-client",
        "sqlite3": "sqlite3", "go": "golang-go", "ruby": "ruby", "perl": "perl", "lua": "lua5.4",
        "file": "file", "less": "less", "tree": "tree", "zip": "zip", "unzip": "unzip", "htop": "htop",
        "clang": "clang", "cargo": "cargo", "rustc": "rustc", "php": "php", "tmux": "tmux", "ps": "procps",
    ]

    struct Mapped: Equatable {
        var packages: [String]
        var renamed: [(from: String, to: String)]

        static func == (lhs: Mapped, rhs: Mapped) -> Bool {
            lhs.packages == rhs.packages && lhs.renamed.map(\.from) == rhs.renamed.map(\.from) && lhs.renamed.map(\.to) == rhs.renamed.map(\.to)
        }
    }

    /// `names` in `manager`'s names. Managers without a table (Portage, Nix, Slackware) get them as given.
    static func map(_ names: [String], for manager: PackageManager) -> Mapped {
        var packages: [String] = []
        var renamed: [(String, String)] = []
        for name in names {
            let targets = targets(for: name, manager: manager)
            if targets != [name] { renamed.append((name, targets.joined(separator: " "))) }
            for target in targets where !packages.contains(target) { packages.append(target) }
        }
        return Mapped(packages: packages, renamed: renamed)
    }

    private static func targets(for name: String, manager: PackageManager) -> [String] {
        switch manager {
        case .emerge, .nix, .slackpkg, .unknown:
            return [name]
        default:
            let debian = debianNames[name.lowercased()] ?? [name]
            let table = managerNames[manager] ?? [:]
            var result: [String] = []
            for package in debian {
                for target in table[package] ?? [package] where !result.contains(target) { result.append(target) }
            }
            return result
        }
    }

    static func packageProviding(command: String, for manager: PackageManager) -> String? {
        guard let debian = commands[command] else { return nil }
        return targets(for: debian, manager: manager).first
    }

    static func isValid(_ name: String) -> Bool {
        !name.isEmpty && name.count < 100 && name.allSatisfy { $0.isLetter || $0.isNumber || "._+-/@".contains($0) } && !name.hasPrefix("-")
    }
}
