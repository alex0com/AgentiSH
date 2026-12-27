import Foundation

/// One command to run in iSH.
public struct ISHCommand: Sendable, Hashable {
    public var argv: [String]
    public var stdin: Data?
    /// Folder to run in (a path inside iSH); `nil` runs in `/`.
    public var workdir: String?
    /// Added to `ISHRuntime.baseEnvironment`.
    public var environment: [String: String]
    /// After this the command's process group is killed.
    public var timeout: Duration
    /// Bytes kept per output stream.
    public var captureLimit: Int

    public init(argv: [String], stdin: Data? = nil, workdir: String? = nil, environment: [String: String] = [:], timeout: Duration = .seconds(60), captureLimit: Int = 1 << 20) {
        self.argv = argv
        self.stdin = stdin
        self.workdir = workdir
        self.environment = environment
        self.timeout = timeout
        self.captureLimit = captureLimit
    }

    /// `/bin/sh -c <script>`.
    public static func shell(_ script: String, stdin: Data? = nil, workdir: String? = nil, timeout: Duration = .seconds(60), captureLimit: Int = 1 << 20) -> ISHCommand {
        ISHCommand(argv: ["/bin/sh", "-c", script], stdin: stdin, workdir: workdir, timeout: timeout, captureLimit: captureLimit)
    }
}

/// What a command did.
public struct ISHCommandResult: Sendable, Hashable {
    public var exitCode: Int32
    public var stdout: Data
    /// Output bytes that arrived after `captureLimit` and were dropped.
    public var stdoutDropped: Int
    public var stderr: Data
    public var stderrDropped: Int
    public var timedOut: Bool
    public var duration: Duration
}

/// Runs commands in iSH: `/bin/sh` in the given folder, stdin and output over host pipes, killed
/// with its whole process group on timeout or cancellation.
public struct ISHRuntime: Sendable {
    public let kernel: ISHKernel
    /// How long to keep reading after the command exits: a program it started in the background
    /// may still hold the output pipes open.
    var drainGrace: Duration = .milliseconds(300)

    public init(kernel: ISHKernel = .shared) {
        self.kernel = kernel
    }

    /// The environment every command starts with; `ISHCommand.environment` adds to it.
    public static let baseEnvironment: [String: String] = [
        "PATH": "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
        "HOME": "/root",
        "USER": "root",
        "LOGNAME": "root",
        "SHELL": "/bin/sh",
        "TERM": "dumb",
        "LANG": "C.UTF-8",
        "PAGER": "cat",
        "GIT_PAGER": "cat",
    ]

    public func run(_ spec: ISHCommand) async throws -> ISHCommandResult {
        guard !spec.argv.isEmpty else { throw ISHError.spawn(-22) }
        try await kernel.waitUntilReady()
        let started = ContinuousClock.now

        // Pipes: the guest gets stdin's read end and the write ends of stdout and stderr.
        let stdinPipe = try HostPipe()
        let stdoutPipe = try HostPipe()
        let stderrPipe = try HostPipe()

        var argv = spec.argv
        if let workdir = spec.workdir {
            argv = ["/bin/sh", "-c", "cd -- \"$0\" || exit 1; exec \"$@\"", workdir] + argv
        }
        var environment = Self.baseEnvironment
        for (key, value) in spec.environment { environment[key] = value }

        let pid: Int32
        do {
            pid = try kernel.spawn(
                argv: argv,
                environment: environment.map { "\($0.key)=\($0.value)" }.sorted(),
                stdin: stdinPipe.read, stdout: stdoutPipe.write, stderr: stderrPipe.write
            )
        } catch {
            stdinPipe.closeBoth()
            stdoutPipe.closeBoth()
            stderrPipe.closeBoth()
            throw error
        }
        // The kernel owns the guest ends now.
        let stdout = PipeReader(fd: stdoutPipe.read, limit: spec.captureLimit)
        let stderr = PipeReader(fd: stderrPipe.read, limit: spec.captureLimit)
        Self.feed(spec.stdin, to: stdinPipe.write)

        // Wait for the exit, the deadline, or cancellation.
        let kernel = self.kernel
        var timedOut = false
        var status = await withTaskCancellationHandler {
            await Self.exitOrTimeout(pid: pid, timeout: spec.timeout, kernel: kernel)
        } onCancel: {
            kernel.killGroup(pid)
        }
        if status == nil {
            timedOut = !Task.isCancelled
            kernel.killGroup(pid)
            status = await Self.exitOrTimeout(pid: pid, timeout: .seconds(5), kernel: kernel)
            await kernel.killStragglers(pid)
        }
        await stdout.finish(within: drainGrace)
        await stderr.finish(within: drainGrace)
        if Task.isCancelled { throw CancellationError() }

        let code = status.map(ISHKernel.exitCode(fromStatus:)) ?? 137
        let out = stdout.output
        let err = stderr.output
        return ISHCommandResult(exitCode: code, stdout: out.data, stdoutDropped: out.dropped, stderr: err.data, stderrDropped: err.dropped, timedOut: timedOut, duration: ContinuousClock.now - started)
    }

    /// The wait status, or `nil` when the deadline passes first.
    static func exitOrTimeout(pid: Int32, timeout: Duration, kernel: ISHKernel) async -> Int32? {
        await withTaskGroup(of: Int32?.self) { group in
            group.addTask { await kernel.waitForExit(pid) }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    /// Writes stdin in the background and closes the pipe, so the command sees end of file.
    static func feed(_ data: Data?, to fd: Int32) {
        guard let data, !data.isEmpty else {
            close(fd)
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            data.withUnsafeBytes { buffer in
                var offset = 0
                while offset < buffer.count {
                    let written = write(fd, buffer.baseAddress! + offset, buffer.count - offset)
                    if written < 0 {
                        if errno == EINTR { continue }
                        break // the command closed stdin without reading it all
                    }
                    offset += written
                }
            }
            close(fd)
        }
    }
}

/// A host pipe; ends are closed by whoever owns them.
struct HostPipe {
    let read: Int32
    let write: Int32

    init() throws {
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        read = fds[0]
        write = fds[1]
        // The app's own ends shouldn't leak into anything else.
        _ = fcntl(read, F_SETFD, FD_CLOEXEC)
        _ = fcntl(write, F_SETFD, FD_CLOEXEC)
        // A command that exits without reading stdin must not kill the app with SIGPIPE.
        _ = fcntl(write, F_SETNOSIGPIPE, 1)
    }

    func closeBoth() {
        close(read)
        close(write)
    }
}

/// Collects a pipe's output until end of file, without blocking a thread.
final class PipeReader: @unchecked Sendable {
    private let source: DispatchSourceRead
    private let buffer: Capture
    private let done = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var finished = false

    init(fd: Int32, limit: Int) {
        buffer = Capture(limit: limit)
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: DispatchQueue.global(qos: .userInitiated))
        let buffer = self.buffer
        source.setEventHandler { [weak self] in
            var chunk = [UInt8](repeating: 0, count: 65536)
            while true {
                let count = read(fd, &chunk, chunk.count)
                if count > 0 {
                    buffer.append(Data(chunk[0..<count]))
                } else if count == 0 {
                    self?.source.cancel()
                    return
                } else {
                    if errno == EINTR { continue }
                    if errno != EAGAIN { self?.source.cancel() }
                    return
                }
            }
        }
        source.setCancelHandler { [weak self] in
            close(fd)
            self?.markFinished()
        }
        source.resume()
    }

    private func markFinished() {
        let signal: Bool = lock.withLock {
            if finished { return false }
            finished = true
            return true
        }
        if signal { done.signal() }
    }

    /// Waits for end of file, at most `grace`; then stops reading.
    func finish(within grace: Duration) async {
        let done = self.done
        let seconds = Double(grace.components.seconds) + Double(grace.components.attoseconds) / 1e18
        let reachedEnd = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let result = done.wait(timeout: .now() + seconds)
                if result == .success { done.signal() }
                continuation.resume(returning: result == .success)
            }
        }
        if !reachedEnd { source.cancel() }
    }

    var output: (data: Data, dropped: Int) { buffer.snapshot }
}

/// A bounded byte buffer filled from a reader thread.
final class Capture: @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int
    private var data = Data()
    private var dropped = 0

    init(limit: Int) { self.limit = limit }

    func append(_ chunk: Data) {
        lock.withLock {
            let room = max(0, limit - data.count)
            if room >= chunk.count {
                data.append(chunk)
            } else {
                data.append(chunk.prefix(room))
                dropped += chunk.count - room
            }
        }
    }

    var snapshot: (data: Data, dropped: Int) { lock.withLock { (data, dropped) } }
}
