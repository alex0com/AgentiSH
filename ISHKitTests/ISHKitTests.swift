import Foundation
import Testing
@testable import ISHKit

/// Boots the real kernel (in the host app's container) and runs commands in it.
@Suite("iSH kernel", .serialized)
struct ISHKitTests {
    let runtime = ISHRuntime()
    let projects = ISHKernel.Locations.standard.projects

    init() async throws {
        try await ISHKernel.shared.boot()
    }

    func run(_ script: String, stdin: String? = nil, workdir: String? = nil, timeout: Duration = .seconds(60)) async throws -> ISHCommandResult {
        try await runtime.run(.shell(script, stdin: stdin.map { Data($0.utf8) }, workdir: workdir, timeout: timeout))
    }

    @Test func bootsAlpine() async throws {
        #expect(ISHKernel.shared.state == .ready)
        let result = try await run("uname -m; cat /etc/alpine-release")
        #expect(result.exitCode == 0)
        #expect(String(decoding: result.stdout, as: UTF8.self).hasPrefix("i686\n3."))
    }

    @Test func separatesOutputAndReportsExitCodes() async throws {
        let result = try await run("echo out; echo err >&2; exit 3")
        #expect(result.exitCode == 3)
        #expect(String(decoding: result.stdout, as: UTF8.self) == "out\n")
        #expect(String(decoding: result.stderr, as: UTF8.self) == "err\n")
        #expect(!result.timedOut)
    }

    @Test func passesStdin() async throws {
        let result = try await run("tr a-z A-Z", stdin: "abc\n")
        #expect(String(decoding: result.stdout, as: UTF8.self) == "ABC\n")
    }

    @Test func runsInTheWorkingDirectory() async throws {
        try FileManager.default.createDirectory(at: projects.appendingPathComponent("ishkit-tests"), withIntermediateDirectories: true)
        let result = try await run("pwd", workdir: "/projects/ishkit-tests")
        #expect(String(decoding: result.stdout, as: UTF8.self) == "/projects/ishkit-tests\n")
        let missing = try await run("pwd", workdir: "/projects/does-not-exist")
        #expect(missing.exitCode != 0)
    }

    @Test func sharesProjectFilesWithTheApp() async throws {
        let folder = projects.appendingPathComponent("ishkit-tests", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        _ = try await run("echo from-linux > /projects/ishkit-tests/linux.txt")
        #expect(try String(contentsOf: folder.appendingPathComponent("linux.txt"), encoding: .utf8) == "from-linux\n")
        try Data("from-app\n".utf8).write(to: folder.appendingPathComponent("app.txt"))
        let result = try await run("cat /projects/ishkit-tests/app.txt")
        #expect(String(decoding: result.stdout, as: UTF8.self) == "from-app\n")
    }

    @Test func spawnedCommandsLeadTheirOwnGroup() async throws {
        let result = try await run("echo $$; ps -o pid,ppid,pgid,sid,args")
        let text = String(decoding: result.stdout, as: UTF8.self)
        let pid = text.split(separator: "\n").first.map(String.init) ?? ""
        let row = text.split(separator: "\n").first { $0.trimmingCharacters(in: .whitespaces).hasPrefix(pid + " ") }
        let columns = row?.split(separator: " ").map(String.init) ?? []
        #expect(columns.count >= 4 && columns[2] == pid && columns[3] == pid, "\(text)")
    }

    @Test func timeoutKillsTheProcessGroup() async throws {
        let started = ContinuousClock.now
        let result = try await run("sleep 100 & sleep 100; echo never", timeout: .seconds(1))
        #expect(result.timedOut)
        #expect(result.exitCode == 137)
        #expect(!String(decoding: result.stdout, as: UTF8.self).contains("never"))
        #expect(ContinuousClock.now - started < .seconds(10))
        try await expectGone("sleep 100")
    }

    @Test func cancellingKillsTheCommand() async throws {
        let runtime = self.runtime
        let task = Task { try await runtime.run(.shell("sleep 100")) }
        try await Task.sleep(for: .milliseconds(500))
        task.cancel()
        let started = ContinuousClock.now
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(ContinuousClock.now - started < .seconds(5))
        try await expectGone("sleep 100")
    }

    @Test func backgroundProgramsDontHoldTheResult() async throws {
        let started = ContinuousClock.now
        let result = try await run("sleep 30 & echo started")
        #expect(String(decoding: result.stdout, as: UTF8.self) == "started\n")
        #expect(ContinuousClock.now - started < .seconds(5))
        _ = try await run("pkill sleep")
    }

    @Test func capturesALotOfOutput() async throws {
        let result = try await runtime.run(ISHCommand(argv: ["/bin/sh", "-c", "seq 1 20000"], captureLimit: 1000))
        #expect(result.stdout.count == 1000)
        #expect(result.stdoutDropped > 0)
    }

    @Test func ptySessionsEchoAndExit() async throws {
        let session = ISHPtySession()
        let output = OutputBox()
        let exited = OutputBox()
        session.onOutput = { output.append($0) }
        session.onExit = { exited.append(Data("exit \($0)".utf8)) }
        try await session.start(directory: "/projects", cols: 80, rows: 24)
        session.write(Data("echo pty-$((6*7)); stty size; pwd\n".utf8))
        try await waitUntil { output.text.contains("/projects\r\n") }
        #expect(output.text.contains("pty-42"))
        #expect(output.text.contains("24 80"))
        session.write(Data("exit\n".utf8))
        try await waitUntil { exited.text == "exit 0" }
        session.close()
    }

    /// No process whose command line contains `command` is left (killed ones can linger a moment
    /// until init reaps them).
    func expectGone(_ command: String) async throws {
        var listing = ""
        for _ in 0..<30 {
            listing = String(decoding: try await run("ps -o pid,ppid,pgid,stat,args").stdout, as: UTF8.self)
            if !listing.contains(command) { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        Issue.record("still running:\n\(listing)")
    }

    func waitUntil(timeout: Duration = .seconds(15), _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now > deadline { Issue.record("timed out waiting"); return }
            try await Task.sleep(for: .milliseconds(50))
        }
    }
}

final class OutputBox: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func append(_ chunk: Data) { lock.withLock { data.append(chunk) } }
    var text: String { lock.withLock { String(decoding: data, as: UTF8.self) } }
}
