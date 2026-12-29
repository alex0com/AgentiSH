import Foundation

/// Output captured from a command, bounded so a chatty command cannot exhaust memory.
public struct CapturedOutput: Sendable, Hashable {
    public var data: Data
    /// Bytes that arrived after the capture limit and were discarded.
    public var droppedBytes: Int

    public init(data: Data = Data(), droppedBytes: Int = 0) {
        self.data = data
        self.droppedBytes = droppedBytes
    }

    public var string: String { String(decoding: data, as: UTF8.self) }
}

/// One command to run in the Linux environment.
public struct ExecSpec: Sendable, Hashable {
    public var argv: [String]
    public var stdin: Data?
    /// Working directory (a guest path); `nil` uses the runner's default.
    public var workdir: String?
    public var environment: [String: String]
    /// Deadline after which the command's process group is killed.
    public var timeout: Duration
    /// Maximum bytes captured per stream.
    public var captureLimit: Int

    public init(
        argv: [String],
        stdin: Data? = nil,
        workdir: String? = nil,
        environment: [String: String] = [:],
        timeout: Duration = .seconds(60),
        captureLimit: Int = 1 << 20
    ) {
        self.argv = argv
        self.stdin = stdin
        self.workdir = workdir
        self.environment = environment
        self.timeout = timeout
        self.captureLimit = captureLimit
    }

    /// `string` in single quotes, for a POSIX shell.
    public static func shellQuoted(_ string: String) -> String {
        "'" + string.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// `/bin/sh -c <script>`.
    public static func shell(_ script: String, stdin: Data? = nil, workdir: String? = nil, timeout: Duration = .seconds(60), captureLimit: Int = 1 << 20) -> ExecSpec {
        ExecSpec(argv: ["/bin/sh", "-c", script], stdin: stdin, workdir: workdir, timeout: timeout, captureLimit: captureLimit)
    }
}

/// Result of one command.
public struct ExecResult: Sendable, Hashable {
    public var exitCode: Int32
    public var stdout: CapturedOutput
    public var stderr: CapturedOutput
    public var timedOut: Bool
    public var duration: Duration

    public init(exitCode: Int32, stdout: CapturedOutput, stderr: CapturedOutput, timedOut: Bool, duration: Duration) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
        self.timedOut = timedOut
        self.duration = duration
    }
}

/// Runs commands in the project's Linux: a container on the device (AgentLinux), the host shell in tests.
public protocol CommandRunner: Sendable {
    /// Runs one command. Cancelling the calling task kills the command.
    func exec(_ spec: ExecSpec) async throws -> ExecResult
}

/// Thread-safe bounded byte buffer, for runners that collect a stream's output.
public final class CaptureBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int
    private var output = CapturedOutput()

    public init(limit: Int) { self.limit = limit }

    public func append(_ chunk: Data) {
        lock.withLock {
            let room = max(0, limit - output.data.count)
            if room >= chunk.count {
                output.data.append(chunk)
            } else {
                output.data.append(chunk.prefix(room))
                output.droppedBytes += chunk.count - room
            }
        }
    }

    public var snapshot: CapturedOutput { lock.withLock { output } }
}
