import AgentCore
import AgentTools
import Foundation
import SwiptermKit
import Testing
@testable import AgentLinux

@Suite("Exit marker")
struct MarkedCaptureTests {
    @Test func takesOutTheMarker() {
        let capture = MarkedCapture(limit: 1 << 20, token: "abc")
        capture.append(Data("warning: x\n\u{1E}abc:3\u{1E}".utf8))
        #expect(capture.exitCode == 3)
        #expect(capture.snapshot.string == "warning: x\n")
    }

    @Test func findsAMarkerSplitAcrossChunks() {
        let capture = MarkedCapture(limit: 1 << 20, token: "token")
        for piece in ["err", "or\n\u{1E}to", "ken:", "12", "7\u{1E}"] {
            capture.append(Data(piece.utf8))
        }
        #expect(capture.exitCode == 127)
        #expect(capture.snapshot.string == "error\n")
    }

    @Test func keepsOutputWithoutAMarker() {
        let capture = MarkedCapture(limit: 1 << 20, token: "abc")
        capture.append(Data("no marker here, just a long enough line of text".utf8))
        #expect(capture.exitCode == nil)
        #expect(capture.snapshot.string == "no marker here, just a long enough line of text")
    }

    @Test func wakesWaiters() async {
        let capture = MarkedCapture(limit: 1 << 20, token: "t")
        async let waited: Void = capture.waitForExit()
        try? await Task.sleep(for: .milliseconds(50))
        capture.append(Data("\u{1E}t:0\u{1E}".utf8))
        await waited
        #expect(capture.exitCode == 0)
    }
}

@Suite("Runner wrapper")
struct WrapperTests {
    @Test func quotesArgumentsAndChangesDirectory() {
        let spec = ExecSpec(argv: ["/bin/sh", "-c", "echo 'hi'"], workdir: "/projects/my app")
        let wrapper = ContainerCommandRunner.wrapper(for: spec, token: "x1")
        #expect(wrapper.hasPrefix("cd -- '/projects/my app' || exit 1; '/bin/sh' '-c' 'echo '\\''hi'\\'''; "))
        #expect(wrapper.contains("printf '\\036x1:%d\\036'"))
    }

    @Test func runsInPOSIXShell() throws {
        // The wrapper prints the command's output and then the marker with its status.
        let spec = ExecSpec(argv: ["/bin/sh", "-c", "echo out; echo err >&2; exit 4"], workdir: "/tmp")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", ContainerCommandRunner.wrapper(for: spec, token: "tk")]
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 4)
        #expect(String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self) == "out\n")
        #expect(String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self) == "err\n\u{1E}tk:4\u{1E}")
    }
}

@Suite("Console")
struct ConsoleTests {
    @Test func plainTextDropsEscapes() {
        let data = Data("\u{1B}[1m==> Installing Packages\u{1B}[0m\r\nGet:1 http://x 10%\rGet:1 http://x 100%\r\ndone\n".utf8)
        #expect(ConsoleLog.plain(data) == "==> Installing Packages\nGet:1 http://x 100%\ndone")
    }

    @Test func findsTheLastStep() {
        let chunk = Data("\n\u{1B}[1m==> Generating Locales\u{1B}[0m\nx\n\u{1B}[1m==> Installing Packages\u{1B}[0m\n".utf8)
        #expect(ContainerBuilder.lastStep(in: chunk) == "Installing Packages")
        #expect(ContainerBuilder.lastStep(in: Data("plain output\n".utf8)) == nil)
    }

    @Test @MainActor func hostnames() {
        #expect(LinuxContainers.hostname(for: "my-app") == "my-app")
        #expect(LinuxContainers.hostname(for: "Ünïcode_project") == "n-code-project")
        #expect(LinuxContainers.hostname(for: "---") == "project")
    }
}

@Suite("OS release")
struct OSReleaseTests {
    @Test func parsesDebian() {
        let release = OSRelease("""
        PRETTY_NAME="Debian GNU/Linux 13 (trixie)"
        NAME="Debian GNU/Linux"
        VERSION_ID="13"
        VERSION_CODENAME=trixie
        ID=debian
        """)
        #expect(release.distribution == .debian)
        #expect(release.prettyName == "Debian GNU/Linux 13 (trixie)")
        #expect(release.versionCodename == "trixie")
        #expect(release.majorVersion == "13")
    }

    @Test func parsesIDLike() {
        let release = OSRelease("ID=ubuntu\nID_LIKE=debian\nVERSION_ID=\"24.04\"\n")
        #expect(release.distribution == .ubuntu)
        #expect(release.idLike == ["debian"])
    }
}

/// Real containers: downloads a distribution and boots it. Set `TEST_RUNNER_AGENT_LINUX_INTEGRATION=1`
/// (`AGENT_LINUX_INTEGRATION=1` with `swift test`), and optionally `AGENT_LINUX_DISTRIBUTION`.
@Suite("Port forwarding")
@MainActor
struct PortForwardingTests {
    @Test func loadsSavedChoices() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("ports-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("""
        [{"port": {"isUDP": false, "number": 8080}, "isForwarded": true, "isSeen": false},
         {"port": {"isUDP": true, "number": 53}, "isForwarded": false, "isSeen": true},
         {"port": {"isUDP": false, "number": 3000}, "isSeen": true}]
        """.utf8).write(to: file)
        let ports = PortForwarding(fileURL: file)
        #expect(ports.savedForwarding == [ContainerPort(.tcp, 8080): true, ContainerPort(.udp, 53): false])
    }

    @Test func needsRunningLinuxToShare() {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("ports-\(UUID().uuidString).json")
        let ports = PortForwarding(fileURL: file)
        #expect(ports.setForwarding(LinuxPort.ID(number: 8080), enabled: true) == .failed("Linux isn't running."))
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(ports.ports.isEmpty && !ports.hasNewPorts)
    }
}

@Suite("Containers", .serialized, .enabled(if: Integration.isEnabled))
@MainActor
struct ContainerIntegrationTests {
    @Test func setsUpBootsAndRunsCommands() async throws {
        let (containers, container, project) = try Integration.make()
        defer { Task { @MainActor in await containers.deleteContainer(for: container.id) } }
        let runner = ContainerCommandRunner(container: container)

        let started = ContinuousClock.now
        let hello = try await runner.exec(.shell("echo hello; uname -m", workdir: container.projectGuest))
        print("Setup and boot took \(ContinuousClock.now - started). Console:\n\(container.console.lastLines(20))")
        #expect(hello.exitCode == 0, "\(hello.stderr.string)")
        #expect(hello.stdout.string == "hello\naarch64\n")

        let status = try await runner.exec(.shell("echo oops >&2; exit 3"))
        #expect(status.exitCode == 3)
        #expect(status.stderr.string == "oops\n")

        let input = try await runner.exec(ExecSpec(argv: ["cat"], stdin: Data("from stdin".utf8)))
        #expect(input.stdout.string == "from stdin")

        // A file written in the guest's project folder is on the host, and the other way round.
        _ = try await runner.exec(.shell("echo guest > from-guest.txt", workdir: container.projectGuest))
        #expect(try String(contentsOf: project.appendingPathComponent("from-guest.txt"), encoding: .utf8) == "guest\n")
        try "host\n".write(to: project.appendingPathComponent("from-host.txt"), atomically: true, encoding: .utf8)
        let read = try await runner.exec(.shell("cat from-host.txt", workdir: container.projectGuest))
        #expect(read.stdout.string == "host\n")

        // A background program that keeps the pipes open doesn't hold the command up.
        let background = try await runner.exec(.shell("sleep 30 & echo started"))
        #expect(background.stdout.string == "started\n")
        #expect(background.duration < .seconds(5))

        // A timeout kills the command and what it started.
        let slow = try await runner.exec(.shell("sleep 1000 & sleep 1000", timeout: .seconds(2)))
        #expect(slow.timedOut)
        let left = try await runner.exec(.shell("ps -o comm= 2>/dev/null | grep -c '^sleep' || true"))
        print("sleep processes left: \(left.stdout.string)")

        // Output beyond the limit is dropped.
        let big = try await runner.exec(.shell("head -c 2000000 /dev/zero", captureLimit: 1 << 20))
        #expect(big.stdout.data.count == 1 << 20)
        #expect(big.stdout.droppedBytes == 2_000_000 - (1 << 20))

        await container.stop()
        #expect(container.state == .stopped)
        let again = try await runner.exec(.shell("echo again"))
        #expect(again.stdout.string == "again\n")
        await container.stop()
    }

    @Test func cancellationKillsTheCommand() async throws {
        let (containers, container, _) = try Integration.make()
        defer { Task { @MainActor in await containers.deleteContainer(for: container.id) } }
        let runner = ContainerCommandRunner(container: container)
        _ = try await runner.exec(.shell("true"))
        let task = Task { try await runner.exec(.shell("sleep 1000")) }
        try await Task.sleep(for: .seconds(1))
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        await container.stop()
    }
}

enum Integration {
    static var isEnabled: Bool {
        let environment = ProcessInfo.processInfo.environment
        return environment["AGENT_LINUX_INTEGRATION"] == "1" || environment["TEST_RUNNER_AGENT_LINUX_INTEGRATION"] == "1"
    }

    static var distribution: String {
        ProcessInfo.processInfo.environment["AGENT_LINUX_DISTRIBUTION"] ?? "alpine"
    }

    @MainActor
    static func make() throws -> (LinuxContainers, LinuxContainer, URL) {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("AgentLinuxTests-\(UUID().uuidString)", isDirectory: true)
        let projects = base.appendingPathComponent("Projects", isDirectory: true)
        let project = projects.appendingPathComponent("test", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let containers = LinuxContainers(directory: base.appendingPathComponent("containers"), projectsDirectory: projects)
        let container = containers.container(for: UUID(), folder: "test", environment: LinuxEnvironment(distribution: distribution))
        return (containers, container, project)
    }
}
