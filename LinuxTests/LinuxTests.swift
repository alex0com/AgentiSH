import AgentCore
import AgentLinux
import AgentTools
import Foundation
import Testing

/// Sets up a real container (Alpine, the smallest) in the host app's sandbox, boots it and runs commands.
/// Downloads from linuxcontainers.org, or uses the rootfs archive in `LOCALAGENT_LINUX_ARCHIVE`
/// (`Tools/fetch-test-rootfs.sh`).
@Suite("Linux containers", .serialized)
@MainActor
struct LinuxTests {
    static let base = FileManager.default.temporaryDirectory.appendingPathComponent("LinuxTests", isDirectory: true)
    static let projects = base.appendingPathComponent("Projects", isDirectory: true)
    static let containers = LinuxContainers(directory: base.appendingPathComponent("containers"), projectsDirectory: projects)
    static let projectID = UUID()
    static var container: LinuxContainer {
        containers.container(for: projectID, folder: "linux-tests", environment: LinuxEnvironment(distribution: "alpine"))
    }

    let runner = ContainerCommandRunner(container: LinuxTests.container)
    var folder: URL { Self.projects.appendingPathComponent("linux-tests", isDirectory: true) }

    func run(_ script: String, stdin: String? = nil, workdir: String? = "/projects/linux-tests", timeout: Duration = .seconds(60)) async throws -> ExecResult {
        try await runner.exec(.shell(script, stdin: stdin.map { Data($0.utf8) }, workdir: workdir, timeout: timeout))
    }

    @Test func setsUpAndBoots() async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let result = try await run("uname -m; cat /etc/alpine-release")
        #expect(result.exitCode == 0, "\(result.stderr.string)\n\(Self.container.console.lastLines(20))")
        #expect(result.stdout.string.hasPrefix("aarch64\n3."))
        #expect(Self.container.isRunning)
        #expect(Self.container.system.packageManager == .apk)
    }

    @Test func separatesOutputAndReportsExitCodes() async throws {
        let result = try await run("echo out; echo err >&2; exit 3")
        #expect(result.exitCode == 3)
        #expect(result.stdout.string == "out\n")
        #expect(result.stderr.string == "err\n")
        #expect(!result.timedOut)
    }

    @Test func passesStdin() async throws {
        let result = try await run("tr a-z A-Z", stdin: "abc\n")
        #expect(result.stdout.string == "ABC\n")
    }

    @Test func runsInTheWorkingDirectory() async throws {
        let result = try await run("pwd")
        #expect(result.stdout.string == "/projects/linux-tests\n")
        let missing = try await run("pwd", workdir: "/projects/does-not-exist")
        #expect(missing.exitCode != 0)
    }

    @Test func sharesProjectFilesWithTheApp() async throws {
        _ = try await run("echo from-linux > linux.txt")
        #expect(try String(contentsOf: folder.appendingPathComponent("linux.txt"), encoding: .utf8) == "from-linux\n")
        try Data("from-app\n".utf8).write(to: folder.appendingPathComponent("app.txt"))
        let result = try await run("cat app.txt")
        #expect(result.stdout.string == "from-app\n")
    }

    @Test func backgroundProgramsDontHoldTheCommand() async throws {
        let result = try await run("sleep 30 & echo started")
        #expect(result.stdout.string == "started\n")
        #expect(result.duration < .seconds(5))
    }

    @Test func timeoutsKillTheProcessGroup() async throws {
        let result = try await run("sleep 600 & sleep 600", timeout: .seconds(2))
        #expect(result.timedOut)
        // `[s]` keeps grep from matching its own command line.
        let left = try await run("ps -o args | grep -c '[s]leep 600' || true")
        #expect(left.stdout.string.trimmingCharacters(in: .whitespacesAndNewlines) == "0")
    }

    @Test func capsOutput() async throws {
        let result = try await runner.exec(.shell("head -c 3000000 /dev/zero", captureLimit: 1 << 20))
        #expect(result.stdout.data.count == 1 << 20)
        #expect(result.stdout.droppedBytes == 3_000_000 - (1 << 20))
    }

    @Test func terminalRunsALoginShell() async throws {
        let terminal = ContainerTerminal(container: Self.container)
        let output = OutputBox()
        terminal.onOutput = { output.append($0) }
        try await terminal.start(directory: "/projects/linux-tests", cols: 80, rows: 24)
        terminal.write(Data("echo marker-$((6*7))\n".utf8))
        for _ in 0 ..< 50 where !output.text.contains("marker-42") {
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(output.text.contains("marker-42"))
        terminal.close()
    }

    @Test func keepsPackagesAcrossRestarts() async throws {
        _ = try await run("echo kept > /root/kept.txt")
        await Self.container.stop()
        #expect(Self.container.state == .stopped)
        let result = try await run("cat /root/kept.txt")
        #expect(result.stdout.string == "kept\n")
    }

    @Test func anotherContainerStopsAnIdleOne() async throws {
        _ = try await run("true")
        let other = Self.containers.container(for: UUID(), folder: "linux-tests-2", environment: LinuxEnvironment(distribution: "alpine"))
        defer { Task { @MainActor in await Self.containers.deleteContainer(for: other.id) } }
        let result = try await ContainerCommandRunner(container: other).exec(.shell("echo second"))
        #expect(result.stdout.string == "second\n")
        #expect(!Self.container.isRunning)
        #expect(Self.containers.machineOwner === other)
        await other.stop()
    }
}

final class OutputBox: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func append(_ chunk: Data) { lock.withLock { data.append(chunk) } }

    var text: String { lock.withLock { String(decoding: data, as: UTF8.self) } }
}
