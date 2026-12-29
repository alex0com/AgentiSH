import AgentCore
import AgentTesting
import Foundation
import Testing
@testable import AgentTools

extension LinuxSystem {
    static let alpine = LinuxSystem(name: "Alpine Linux v3.25", osReleaseID: "alpine", kernel: "built-in kernel")
    static let debian = LinuxSystem(name: "Debian GNU/Linux 13 (trixie)", osReleaseID: "debian", kernel: "built-in kernel")
}

/// A tool source on a temporary project, with the host shell standing in for the project's Linux.
struct Fixture {
    let runner: HostCommandRunner
    let source: AgentToolSource
    let paths: GuestPaths

    init(system: LinuxSystem = .alpine, limits: AgentToolLimits = .remote, fetch: (@Sendable (URL) async throws -> (data: Data, contentType: String, status: Int, finalURL: URL))? = nil) throws {
        runner = try HostCommandRunner.temporary(slug: "demo")
        paths = runner.paths
        source = AgentToolSource(runner: runner, paths: paths, system: system, limits: limits, state: AgentToolState(), fetch: fetch)
    }

    func call(_ name: AgentToolSource.Name, _ arguments: JSONValue) async throws -> ToolResult {
        let tool = try #require(AgentToolSource.definitions.first { $0.name == name.rawValue })
        let context = ToolExecutionContext(workspaceID: UUID(), conversationID: UUID(), workingDirectory: paths.projectGuest, timeout: 30)
        return try await source.execute(tool, arguments: arguments, context: context)
    }

    func file(_ relative: String) -> URL { paths.projectHost.appendingPathComponent(relative) }

    func write(_ relative: String, _ text: String) throws {
        let url = file(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    func read(_ relative: String) throws -> String {
        try String(contentsOf: file(relative), encoding: .utf8)
    }
}

@Suite("Guest paths")
struct GuestPathsTests {
    let paths = GuestPaths(projectsHost: URL(fileURLWithPath: "/tmp/localagent-paths/Projects"), slug: "demo")

    @Test func relativePathsStartAtTheProject() {
        #expect(paths.resolve("src/main.py") == .host(URL(fileURLWithPath: "/tmp/localagent-paths/Projects/demo/src/main.py"), guest: "/projects/demo/src/main.py"))
        #expect(paths.resolve(".").guestPath == "/projects/demo")
        #expect(paths.resolve("").guestPath == "/projects/demo")
        #expect(paths.resolve("./a/../b.txt").guestPath == "/projects/demo/b.txt")
    }

    @Test func otherPathsGoThroughISH() {
        #expect(paths.resolve("/etc/apk/repositories") == .guest("/etc/apk/repositories"))
        #expect(paths.resolve("~/.profile") == .guest("/root/.profile"))
        #expect(paths.resolve("../../etc/passwd") == .guest("/etc/passwd"))
        #expect(paths.resolve("/projectsX/a") == .guest("/projectsX/a"))
    }

    @Test func otherProjectsAreReachable() {
        #expect(paths.resolve("/projects/other/x").guestPath == "/projects/other/x")
        if case .host = paths.resolve("/projects/other/x") {} else { Issue.record("expected a host path") }
    }

    @Test func displayIsRelativeInsideTheProject() {
        #expect(paths.display("/projects/demo/src/a.py") == "src/a.py")
        #expect(paths.display("/projects/demo") == ".")
        #expect(paths.display("/etc/hosts") == "/etc/hosts")
    }

    @Test func symlinksOutOfTheProjectsFolderGoThroughISH() throws {
        let fixture = try Fixture()
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("localagent-outside-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: fixture.file("escape"), withDestinationURL: outside)
        #expect(fixture.paths.resolve("escape/secret.txt") == .guest("/projects/demo/escape/secret.txt"))
        if case .host = fixture.paths.resolve("new-folder/new.txt") {} else { Issue.record("a new file in the project is a host path") }
    }
}

@Suite("File tools")
struct FileToolTests {
    @Test func readsNumberedLines() async throws {
        let fixture = try Fixture()
        try fixture.write("a.txt", "one\ntwo\nthree\n")
        let result = try await fixture.call(.readFile, ["path": "a.txt"])
        #expect(!result.isError)
        #expect(result.textForModel == "a.txt (3 lines)\n1  one\n2  two\n3  three")
    }

    @Test func readsAWindowAndSaysHowToContinue() async throws {
        let fixture = try Fixture()
        try fixture.write("long.txt", (1...20).map { "line \($0)" }.joined(separator: "\n"))
        let result = try await fixture.call(.readFile, ["path": "long.txt", "start_line": "5", "max_lines": 3])
        #expect(result.textForModel.hasPrefix("long.txt (lines 5-7 of 20)\n5  line 5"))
        #expect(result.textForModel.hasSuffix("(13 more lines: read again with start_line=8)"))
    }

    @Test func readErrorsHelp() async throws {
        let fixture = try Fixture()
        try FileManager.default.createDirectory(at: fixture.file("src"), withIntermediateDirectories: true)
        try Data([0x89, 0x50, 0, 0, 1]).write(to: fixture.file("image.png"))
        let missing = try await fixture.call(.readFile, ["path": "nope.py"])
        #expect(missing.isError && missing.textForModel.contains("doesn't exist"))
        let folder = try await fixture.call(.readFile, ["path": "src"])
        #expect(folder.isError && folder.textForModel.contains("list_files"))
        let binary = try await fixture.call(.readFile, ["path": "image.png"])
        #expect(binary.isError && binary.textForModel.contains("binary"))
        let noPath = try await fixture.call(.readFile, [:])
        #expect(noPath.isError && noPath.textForModel.contains("Missing path"))
    }

    @Test func writesAndOverwrites() async throws {
        let fixture = try Fixture()
        let first = try await fixture.call(.writeFile, ["path": "src/app/main.py", "content": "print('hi')\n"])
        #expect(first.textForModel == "Wrote src/app/main.py: 1 line, 12 B.")
        #expect(try fixture.read("src/app/main.py") == "print('hi')\n")
        let second = try await fixture.call(.writeFile, ["path": "src/app/main.py", "content": "a\nb"])
        #expect(second.textForModel.hasPrefix("Overwrote"))
    }

    @Test func writesOutsideTheProjectThroughTheRunner() async throws {
        let fixture = try Fixture()
        _ = try await fixture.call(.writeFile, ["path": "/etc/motd", "content": "hello"])
        let scripts = await fixture.runner.scripts
        #expect(scripts.last?.contains("cat > \"$1\"") == true)
        let executed = await fixture.runner.executed
        #expect(executed.last?.argv.last == "/etc/motd")
        #expect(executed.last?.stdin == Data("hello".utf8))
    }

    @Test func editsExactText() async throws {
        let fixture = try Fixture()
        try fixture.write("main.py", "def main():\n    print('hi')\n\nmain()\n")
        let result = try await fixture.call(.editFile, ["path": "main.py", "old_text": "print('hi')", "new_text": "print('hello')"])
        #expect(!result.isError)
        #expect(result.textForModel.hasPrefix("Edited main.py: replaced 1 place."))
        #expect(result.textForModel.contains("2      print('hello')"))
        #expect(try fixture.read("main.py") == "def main():\n    print('hello')\n\nmain()\n")
    }

    @Test func ambiguousEditsAskForMoreContext() async throws {
        let fixture = try Fixture()
        try fixture.write("a.txt", "x = 1\ny = 2\nx = 1\n")
        let result = try await fixture.call(.editFile, ["path": "a.txt", "old_text": "x = 1", "new_text": "x = 3"])
        #expect(result.isError)
        #expect(result.textForModel.contains("matches 2 places in a.txt (lines 1, 3)"))
        let all = try await fixture.call(.editFile, ["path": "a.txt", "old_text": "x = 1", "new_text": "x = 3", "replace_all": true])
        #expect(all.textForModel.hasPrefix("Edited a.txt: replaced 2 places."))
        #expect(try fixture.read("a.txt") == "x = 3\ny = 2\nx = 3\n")
    }

    @Test func editsIgnoreLineNumbersCopiedFromReadFile() async throws {
        let fixture = try Fixture()
        try fixture.write("a.py", "a = 1\nb = 2\nc = 3\n")
        let result = try await fixture.call(.editFile, ["path": "a.py", "old_text": "2  b = 2\n3  c = 3", "new_text": "b = 20\nc = 30"])
        #expect(!result.isError)
        #expect(result.textForModel.contains("removed line numbers"))
        #expect(try fixture.read("a.py") == "a = 1\nb = 20\nc = 30\n")
    }

    @Test func editsToleratesIndentationAndReindents() async throws {
        let fixture = try Fixture()
        try fixture.write("a.py", "def f():\n    if x:\n        return 1\n    return 2\n")
        let result = try await fixture.call(.editFile, ["path": "a.py", "old_text": "if x:\n    return 1", "new_text": "if x:\n    return 10\nelse:\n    return 0"])
        #expect(!result.isError)
        #expect(result.textForModel.contains("ignoring spaces"))
        #expect(try fixture.read("a.py") == "def f():\n    if x:\n        return 10\n    else:\n        return 0\n    return 2\n")
    }

    @Test func missingTextShowsTheClosestLines() async throws {
        let fixture = try Fixture()
        try fixture.write("a.py", "import os\n\ndef greet(name):\n    print('Hello', name)\n")
        let result = try await fixture.call(.editFile, ["path": "a.py", "old_text": "print('Hi', name)", "new_text": "print('Hey', name)"])
        #expect(result.isError)
        #expect(result.textForModel.contains("wasn't found in a.py"))
        #expect(result.textForModel.contains("lines 4-4:\n4      print('Hello', name)"))
    }

    @Test func editsKeepCRLF() {
        let outcome = TextEdit.apply(to: "a\r\nb\r\n", oldText: "a\nb", newText: "a\nc", replaceAll: false)
        #expect(outcome == .success(.init(text: "a\r\nc\r\n", count: 1), note: nil, firstLine: 1))
    }

    @Test func listsATree() async throws {
        let fixture = try Fixture()
        try fixture.write("README.md", "hi")
        try fixture.write("src/main.py", "print(1)")
        try fixture.write("node_modules/x/index.js", "")
        let result = try await fixture.call(.listFiles, [:])
        #expect(result.textForModel == "Project folder\nnode_modules/ (not listed)\nsrc/\n  main.py  8 B\nREADME.md  2 B")
        let empty = try Fixture()
        #expect(try await empty.call(.listFiles, [:]).textForModel == ". is an empty folder.")
    }

    @Test func findsFilesByNameOrPath() async throws {
        let fixture = try Fixture()
        try fixture.write("a.py", "")
        try fixture.write("src/b.py", "")
        try fixture.write("src/deep/c.py", "")
        try fixture.write("src/d.js", "")
        #expect(try await fixture.call(.findFiles, ["pattern": "*.py"]).textForModel == "a.py\nsrc/b.py\nsrc/deep/c.py")
        #expect(try await fixture.call(.findFiles, ["pattern": "src/**/*.py"]).textForModel == "src/b.py\nsrc/deep/c.py")
        #expect(try await fixture.call(.findFiles, ["pattern": "src/*.{py,js}"]).textForModel == "src/b.py\nsrc/d.js")
        #expect(try await fixture.call(.findFiles, ["pattern": "*.rs"]).textForModel == "No files match *.rs.")
    }

    @Test func grepsWithRegexLiteralFallbackAndFilters() async throws {
        let fixture = try Fixture()
        try fixture.write("a.py", "def main():\n    return 1\n")
        try fixture.write("src/b.js", "function main() {}\n")
        #expect(try await fixture.call(.grep, ["pattern": "main\\("]).textForModel == "a.py:1: def main():\nsrc/b.js:1: function main() {}")
        #expect(try await fixture.call(.grep, ["pattern": "MAIN", "ignore_case": true, "file_glob": "*.py"]).textForModel == "a.py:1: def main():")
        let literal = try await fixture.call(.grep, ["pattern": "main("])
        #expect(literal.textForModel.hasPrefix("Searched as plain text"))
        #expect(literal.textForModel.contains("a.py:1: def main():"))
        #expect(try await fixture.call(.grep, ["pattern": "zzz"]).textForModel == "No matches for zzz.")
    }
}

@Suite("Shell tools")
struct ShellToolTests {
    @Test func runsCommandsInTheProject() async throws {
        let fixture = try Fixture()
        try fixture.write("hello.txt", "hi")
        let result = try await fixture.call(.runCommand, ["command": "ls && echo oops >&2"])
        #expect(!result.isError)
        #expect(result.textForModel == "exit 0\nhello.txt\n[stderr]\noops")
        let executed = await fixture.runner.executed
        #expect(executed.last?.workdir == "/projects/demo")
    }

    @Test func failingCommandsReportTheExitCode() async throws {
        let fixture = try Fixture()
        let result = try await fixture.call(.runCommand, ["command": "exit 3"])
        #expect(result.isError)
        #expect(result.textForModel == "exit 3 (no output)")
    }

    @Test func otherPackageManagersAreRefusedWithLocalNames() async throws {
        let fixture = try Fixture()
        let result = try await fixture.call(.runCommand, ["command": "sudo apt-get install -y python3-pip build-essential"])
        #expect(result.isError)
        #expect(result.textForModel.contains("this is Alpine Linux v3.25, which uses apk"))
        #expect(result.textForModel.contains(#"install_package(["py3-pip", "build-base"])"#))
        #expect(await fixture.runner.executed.isEmpty, "nothing runs")
        let chained = try await fixture.call(.runCommand, ["command": "cd x && apt update"])
        #expect(chained.isError)
        let brew = try await fixture.call(.runCommand, ["command": "brew install jq"])
        #expect(brew.textForModel.contains("brew doesn't exist here"))

        let debian = try Fixture(system: .debian)
        let apk = try await debian.call(.runCommand, ["command": "apk add py3-pip build-base"])
        #expect(apk.textForModel.contains(#"which uses apt. Use the install_package tool, for example install_package(["python3-pip", "build-essential"])"#))
        let apt = try await debian.call(.runCommand, ["command": "apt-get --version >/dev/null; echo ran"])
        #expect(!apt.textForModel.contains("doesn't exist here"), "the system's own package manager runs")
        #expect(apt.textForModel.contains("\nran"))
    }

    @Test func servicesAreNotRefused() async throws {
        let fixture = try Fixture(system: .debian)
        let result = try await fixture.call(.runCommand, ["command": "systemctl --version >/dev/null 2>&1; echo ran"])
        #expect(result.textForModel.contains("\nran"))
    }

    @Test func sudoIsRemoved() async throws {
        let fixture = try Fixture()
        let result = try await fixture.call(.runCommand, ["command": "sudo -E echo hi"])
        #expect(result.textForModel == "Removed sudo: you are root.\nexit 0\nhi")
    }

    @Test func missingCommandsGetAnInstallHint() async throws {
        #expect(ShellTools.missingCommand(in: "sh: python: not found") == "python")
        #expect(ShellTools.missingCommand(in: "/bin/sh: line 1: node: command not found") == "node")
        #expect(ShellTools.missingCommand(in: "error: file not found here") == nil)

        let fixture = try Fixture()
        await fixture.runner.stub("apk search", stdout: "")
        let result = try await fixture.call(.runCommand, ["command": "definitelynotacommand123 --version"])
        #expect(result.textForModel.contains("definitelynotacommand123 is not installed"))
    }

    @Test func timeoutsStopTheCommand() async throws {
        let fixture = try Fixture()
        let started = Date()
        let result = try await fixture.call(.runCommand, ["command": "sleep 20", "timeout_seconds": 1])
        #expect(Date().timeIntervalSince(started) < 10)
        #expect(result.isError)
        #expect(result.textForModel.contains("Stopped after 1 seconds"))
    }

    @Test func installMapsNamesAndUpdatesTheIndexOnce() async throws {
        let fixture = try Fixture()
        await fixture.runner.stub("apk update", stdout: "OK: 20000 distinct packages available")
        await fixture.runner.stub("apk add", stdout: "(1/2) Installing python3\nOK: 60 MiB in 30 packages")
        let result = try await fixture.call(.installPackage, ["packages": "python pip"])
        #expect(!result.isError)
        #expect(result.textForModel.hasPrefix("Package names here: python → python3, pip → py3-pip\nInstalled: python3 py3-pip"))
        _ = try await fixture.call(.installPackage, ["packages": ["git"]])
        let scripts = await fixture.runner.scripts
        #expect(scripts.filter { $0 == "apk update" }.count == 1)
        #expect(scripts.contains("apk add --no-progress 'python3' 'py3-pip'"))
    }

    @Test func aptInstallsWithDebianNames() async throws {
        let fixture = try Fixture(system: .debian)
        await fixture.runner.stub("apt-get update")
        await fixture.runner.stub("DEBIAN_FRONTEND=noninteractive apt-get install", stdout: "Setting up python3-pip")
        let result = try await fixture.call(.installPackage, ["packages": ["py3-pip", "build-base", "git"]])
        #expect(!result.isError)
        #expect(result.textForModel.hasPrefix("Package names here: py3-pip → python3-pip, build-base → build-essential\nInstalled: python3-pip build-essential git"))
        let scripts = await fixture.runner.scripts
        #expect(scripts.first == "apt-get update")
        #expect(scripts.contains("DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends 'python3-pip' 'build-essential' 'git'"))
    }

    @Test func aptReportsUnknownPackages() async throws {
        let fixture = try Fixture(system: .debian)
        await fixture.runner.stub("apt-get update")
        await fixture.runner.stub("DEBIAN_FRONTEND=noninteractive apt-get install", exitCode: 100, stderr: "E: Unable to locate package pyhton3")
        await fixture.runner.stub("apt-cache search", stdout: "python3\npython3-dev")
        let result = try await fixture.call(.installPackage, ["packages": ["pyhton3"]])
        #expect(result.isError)
        #expect(result.textForModel.contains("No package named pyhton3. Similar packages: python3, python3-dev"))
    }

    @Test func packageManagersFromOSRelease() {
        #expect(PackageManager(osReleaseID: "ubuntu") == .apt)
        #expect(PackageManager(osReleaseID: "rocky", idLike: ["rhel", "centos", "fedora"]) == .dnf)
        #expect(PackageManager(osReleaseID: "linuxmint", idLike: ["ubuntu", "debian"]) == .apt)
        #expect(PackageManager(osReleaseID: "archarm") == .pacman)
        #expect(PackageManager(osReleaseID: "something") == .unknown)
        #expect(PackageManager.pacman.unknownPackages(in: "error: target not found: pyhton") == ["pyhton"])
        #expect(PackageManager.dnf.unknownPackages(in: "No match for argument: pyhton") == ["pyhton"])
        #expect(PackageNames.map(["build-essential", "python3-pip"], for: .dnf).packages == ["gcc", "gcc-c++", "make", "python3-pip"])
        #expect(PackageNames.map(["python3", "pip"], for: .pacman).packages == ["python", "python-pip"])
    }

    @Test func unknownPackagesGetSuggestions() async throws {
        let fixture = try Fixture()
        await fixture.runner.stub("apk update")
        await fixture.runner.stub("apk add", exitCode: 1, stderr: "ERROR: unable to select packages:\n  pyhton3 (no such package):\n    required by: world[pyhton3]")
        await fixture.runner.stub("apk search", stdout: "python3\npython3-dev")
        let result = try await fixture.call(.installPackage, ["packages": ["pyhton3"]])
        #expect(result.isError)
        #expect(result.textForModel.contains("No package named pyhton3. Similar packages: python3, python3-dev"))
        let invalid = try await fixture.call(.installPackage, ["packages": ["rm -rf /"]])
        #expect(invalid.isError)
    }
}

@Suite("Tool source")
struct ToolSourceTests {
    @Test func definitionsAreCompleteAndSmall() throws {
        let described = AgentToolSource.definitions(for: .debian)
        #expect(described.first { $0.name == "install_package" }?.description?.hasPrefix("Install Debian GNU/Linux 13 (trixie) packages with apt") == true)
        let names = AgentToolSource.definitions.map(\.name)
        #expect(Set(names).count == names.count)
        #expect(names == AgentToolSource.Name.allCases.map(\.rawValue))
        for tool in AgentToolSource.definitions {
            #expect(tool.sourceKind == .app)
            #expect((tool.description ?? "").count < 140, "\(tool.name)'s description stays one short line")
            let properties = try #require(tool.parameters["properties"]?.objectValue)
            for required in tool.parameters["required"]?.arrayValue?.compactMap(\.stringValue) ?? [] {
                #expect(properties[required] != nil)
            }
        }
        let readOnly = AgentToolSource.definitions.filter { $0.readOnlyHint == true }.map(\.name)
        #expect(readOnly == ["read_file", "list_files", "find_files", "grep", "fetch_url"])
        let json = AgentToolSource.definitions.map { $0.openAIJSON.encodedString() }.joined()
        #expect(json.utf8.count < 4000, "the tool list stays small for on-device models")
    }

    @Test func outputIsCapped() async throws {
        let fixture = try Fixture(limits: AgentToolLimits(outputBytes: 500))
        let result = try await fixture.call(.runCommand, ["command": "seq 1 5000"])
        #expect(result.textForModel.utf8.count <= 500)
        #expect(result.textForModel.contains("bytes omitted"))
    }

    @Test func fetchTurnsHTMLIntoText() async throws {
        let fixture = try Fixture(fetch: { url in
            (Data("<html><head><title>x</title></head><body><h1>Hello</h1><p>World &amp; more</p><script>x()</script></body></html>".utf8), "text/html; charset=utf-8", 200, url)
        })
        let result = try await fixture.call(.fetchURL, ["url": "example.com"])
        #expect(result.textForModel == "HTTP 200 https://example.com (text/html; charset=utf-8)\n\n## Hello\nWorld & more")
    }

    @Test func promptDescribesTheSystem() {
        let prompt = AgentPrompts.system(projectPath: "/projects/demo", system: .debian, listing: ["main.py", "src/"], instructions: "Use tabs.")
        #expect(prompt.contains("/projects/demo"))
        #expect(prompt.contains("Debian GNU/Linux 13 (trixie), 64-bit ARM"))
        #expect(prompt.contains("install_package tool (apt)"))
        #expect(!prompt.contains("musl"))
        #expect(AgentPrompts.system(projectPath: "/projects/demo", system: .alpine, listing: [], instructions: nil).contains("musl libc"))
        #expect(prompt.contains("main.py, src/"))
        #expect(prompt.hasSuffix("Project instructions (AGENT.md):\nUse tabs."))
        #expect(prompt.utf8.count < 2000, "the system prompt stays small")
    }
}
