#if os(macOS)
import AgentTools
import Foundation

/// A `CommandRunner` that runs commands with the Mac's shell, in the project's host folder.
/// For tests only: it gives no isolation, and guest paths inside scripts aren't translated.
public actor HostCommandRunner: CommandRunner {
    public nonisolated let paths: GuestPaths
    public private(set) var executed: [ExecSpec] = []
    /// Scripted results for commands that start with a prefix (e.g. `apt-get`), checked before running.
    private var stubs: [(prefix: String, result: ExecResult)] = []

    public init(paths: GuestPaths) {
        self.paths = paths
    }

    /// A runner on a fresh temporary projects folder with an empty project `slug`.
    public static func temporary(slug: String = "test") throws -> HostCommandRunner {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("localagent-host-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let paths = GuestPaths(projectsHost: root, slug: slug)
        try FileManager.default.createDirectory(at: paths.projectHost, withIntermediateDirectories: true)
        return HostCommandRunner(paths: paths)
    }

    /// Answers commands whose script starts with `prefix` with `result` instead of running them.
    public func stub(_ prefix: String, exitCode: Int32 = 0, stdout: String = "", stderr: String = "") {
        stubs.append((prefix, ExecResult(
            exitCode: exitCode,
            stdout: CapturedOutput(data: Data(stdout.utf8)),
            stderr: CapturedOutput(data: Data(stderr.utf8)),
            timedOut: false,
            duration: .zero
        )))
    }

    public func exec(_ spec: ExecSpec) async throws -> ExecResult {
        executed.append(spec)
        let script = spec.argv.count >= 3 && spec.argv[1] == "-c" ? spec.argv[2] : spec.argv.joined(separator: " ")
        if let stub = stubs.last(where: { script.hasPrefix($0.prefix) }) { return stub.result }
        var directory = paths.projectHost
        if let workdir = spec.workdir, case .host(let url, _) = paths.resolve(workdir) { directory = url }
        var environment = ProcessInfo.processInfo.environment
        for (key, value) in spec.environment { environment[key] = value }
        let result = try await ProcessRunner.run(
            executable: URL(fileURLWithPath: "/usr/bin/env"),
            arguments: spec.argv,
            stdin: spec.stdin,
            environment: environment,
            workingDirectory: directory,
            timeout: spec.timeout,
            captureLimit: spec.captureLimit,
            killGrace: .milliseconds(200)
        )
        return ExecResult(exitCode: result.exitCode, stdout: result.stdout, stderr: result.stderr, timedOut: result.timedOut, duration: result.duration)
    }

    /// The scripts run so far (`sh -c` scripts, or the joined argv).
    public var scripts: [String] {
        executed.map { $0.argv.count >= 3 && $0.argv[1] == "-c" ? $0.argv[2] : $0.argv.joined(separator: " ") }
    }
}
#endif
