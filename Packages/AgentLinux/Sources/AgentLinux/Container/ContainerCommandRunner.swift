import AgentTools
import Foundation
import SwiptermKit

/// The agent's commands, run as root in a project's container (set up and booted when needed).
///
/// A command runs as `<root's shell> -c <wrapper>`, and the wrapper writes the command's exit status to
/// stderr behind a marker. The runner returns when it sees the marker (and a short drain), so a program
/// the command left running in the background, which still holds the output pipes, doesn't keep it
/// waiting. A timeout or cancellation kills the command's process group, background programs included.
public struct ContainerCommandRunner: CommandRunner {
    public let container: LinuxContainer
    /// How long to keep reading after the exit marker.
    var drainGrace: Duration = .milliseconds(300)

    public init(container: LinuxContainer) {
        self.container = container
    }

    /// The environment every command starts with; `ExecSpec.environment` adds to it. The guest's login
    /// sets `HOME`, `USER`, `LOGNAME` and `SHELL`.
    public static let baseEnvironment: [String: String] = [
        "PATH": "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
        "TERM": "dumb",
        "LANG": "C.UTF-8",
        "PAGER": "cat",
        "GIT_PAGER": "cat",
        "DEBIAN_FRONTEND": "noninteractive",
    ]

    public func exec(_ spec: ExecSpec) async throws -> ExecResult {
        guard !spec.argv.isEmpty else { throw POSIXError(.EINVAL) }
        let runtime = try await container.runningRuntime()
        await container.beginCommand()
        defer { Task { @MainActor [container] in container.endCommand() } }
        let started = ContinuousClock.now

        let token = String(UInt64.random(in: 0 ... .max), radix: 36)
        let stdin = try HostPipe()
        let stdout = try HostPipe()
        let stderr = try HostPipe()
        let input = PipeReader(fileDescriptor: stdin.read)
        let outputWriter = PipeWriter(fileDescriptor: stdout.write)
        let errorWriter = PipeWriter(fileDescriptor: stderr.write)
        let outputCapture = CaptureBuffer(limit: spec.captureLimit)
        let errorCapture = MarkedCapture(limit: spec.captureLimit, token: token)
        let outputReader = Self.collect(PipeReader(fileDescriptor: stdout.read)) { outputCapture.append($0) }
        let errorReader = Self.collect(PipeReader(fileDescriptor: stderr.read)) { errorCapture.append($0) }
        defer {
            input.close()
            outputWriter.close()
            errorWriter.close()
        }

        let process: LinuxProcess
        do {
            process = try await runtime.login(
                user: "root",
                standardInput: input,
                standardOutput: outputWriter,
                standardError: errorWriter,
                command: Self.wrapper(for: spec, token: token),
                environment: Self.baseEnvironment.merging(spec.environment) { $1 }
            )
        } catch {
            close(stdin.write)
            outputReader.cancel()
            errorReader.cancel()
            throw error
        }
        Self.feed(spec.stdin, to: stdin.write)

        // The exit marker, the process's end, the deadline or cancellation, whichever comes first.
        // `termination` ignores cancellation, so it's awaited in a task of its own and never joined.
        let terminated = Task { await process.termination }
        var timedOut = false
        var termination: ProcessTermination?
        let outcome = await withTaskCancellationHandler {
            await Race<Outcome>.first(timeout: spec.timeout, onTimeout: .timedOut) { finish in
                Task { finish(.terminated(await terminated.value)) }
                Task {
                    await errorCapture.waitForExit()
                    finish(.marked)
                }
            }
        } onCancel: {
            try? process.send(.kill)
        }
        errorCapture.cancelWaiting()
        switch outcome {
        case .terminated(let value):
            termination = value
        case .marked:
            termination = await Self.termination(terminated, within: drainGrace)
        case .timedOut:
            timedOut = !Task.isCancelled
            try? process.send(.kill)
            termination = await Self.termination(terminated, within: .seconds(5))
        }
        // Stops the guest's output from reaching the pipes, so the readers finish with what arrived.
        outputWriter.close()
        errorWriter.close()
        await outputReader.value
        await errorReader.value
        if Task.isCancelled { throw CancellationError() }

        let exitCode: Int32 = if let code = errorCapture.exitCode {
            code
        } else {
            switch termination {
            case .exited(let code): code
            case .signaled(let signal): 128 + signal.rawValue
            case nil: 137
            }
        }
        return ExecResult(
            exitCode: exitCode,
            stdout: outputCapture.snapshot,
            stderr: errorCapture.snapshot,
            timedOut: timedOut,
            duration: ContinuousClock.now - started
        )
    }

    /// `cd` to the working directory, run the command, then print its status behind the marker.
    static func wrapper(for spec: ExecSpec, token: String) -> String {
        var script = ""
        if let workdir = spec.workdir {
            script += "cd -- \(ExecSpec.shellQuoted(workdir)) || exit 1; "
        }
        script += spec.argv.map(ExecSpec.shellQuoted).joined(separator: " ")
        script += "; localagent_status=$?; printf '\\036\(token):%d\\036' \"$localagent_status\" >&2; exit \"$localagent_status\""
        return script
    }

    private enum Outcome: Sendable {
        case terminated(ProcessTermination)
        case marked
        case timedOut
    }

    private static func termination(_ task: Task<ProcessTermination, Never>, within limit: Duration) async -> ProcessTermination? {
        await Race<ProcessTermination?>.first(timeout: limit, onTimeout: nil) { finish in
            Task { finish(await task.value) }
        }
    }

    private static func collect(_ reader: PipeReader, into append: @escaping @Sendable (Data) -> Void) -> Task<Void, Never> {
        Task.detached {
            while let chunk = try? await reader.read() {
                append(chunk)
            }
            reader.close()
        }
    }

    private static func feed(_ data: Data?, to descriptor: Int32) {
        guard let data, !data.isEmpty else {
            close(descriptor)
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            data.withUnsafeBytes { buffer in
                var offset = 0
                while offset < buffer.count {
                    let written = write(descriptor, buffer.baseAddress! + offset, buffer.count - offset)
                    if written > 0 {
                        offset += written
                    } else if written < 0, errno == EINTR {
                        continue
                    } else {
                        break
                    }
                }
            }
            close(descriptor)
        }
    }
}

/// The first of several results, without waiting for the others (unlike a task group, which joins its
/// children, so an await that ignores cancellation would hold it up). Cancellation counts as the timeout.
final class Race<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Never>?
    private var result: Value?

    private func finish(_ value: Value) {
        let continuation: CheckedContinuation<Value, Never>? = lock.withLock {
            guard result == nil else { return nil }
            result = value
            defer { self.continuation = nil }
            return self.continuation
        }
        continuation?.resume(returning: value)
    }

    /// Starts the racers with `start`; each calls `finish` with its result.
    static func first(
        timeout: Duration,
        onTimeout: Value,
        _ start: (@escaping @Sendable (Value) -> Void) -> Void
    ) async -> Value {
        let race = Race()
        let timer = Task {
            try? await Task.sleep(for: timeout)
            race.finish(onTimeout)
        }
        defer { timer.cancel() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let finished: Value? = race.lock.withLock {
                    if let result = race.result { return result }
                    race.continuation = continuation
                    return nil
                }
                if let finished {
                    continuation.resume(returning: finished)
                    return
                }
                start { race.finish($0) }
            }
        } onCancel: {
            race.finish(onTimeout)
        }
    }
}

/// A pipe's two ends, close-on-exec.
struct HostPipe {
    let read: Int32
    let write: Int32

    init() throws {
        var descriptors: [Int32] = [0, 0]
        guard pipe(&descriptors) == 0 else { throw POSIXError(errno, operation: "pipe") }
        for descriptor in descriptors {
            _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        }
        _ = fcntl(descriptors[1], F_SETNOSIGPIPE, 1)
        read = descriptors[0]
        write = descriptors[1]
    }
}

/// Captures stderr and takes out the wrapper's exit marker (`\u{1E}<token>:<status>\u{1E}`), which can
/// arrive split across chunks.
final class MarkedCapture: @unchecked Sendable {
    private let lock = NSLock()
    private let capture: CaptureBuffer
    private let prefix: Data
    private var pending = Data()
    private var _exitCode: Int32?
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var stopsWaiting = false

    init(limit: Int, token: String) {
        capture = CaptureBuffer(limit: limit)
        prefix = Data("\u{1E}\(token):".utf8)
    }

    var exitCode: Int32? { lock.withLock { _exitCode } }

    var snapshot: CapturedOutput {
        lock.withLock {
            if !pending.isEmpty {
                capture.append(pending)
                pending = Data()
            }
        }
        return capture.snapshot
    }

    func append(_ chunk: Data) {
        let ready: [CheckedContinuation<Void, Never>] = lock.withLock {
            pending.append(chunk)
            if _exitCode == nil, let start = pending.range(of: prefix) {
                let afterPrefix = start.upperBound
                if let end = pending[afterPrefix...].firstIndex(of: 0x1E) {
                    let status = String(decoding: pending[afterPrefix ..< end], as: UTF8.self)
                    _exitCode = Int32(status) ?? 1
                    var rest = pending[..<start.lowerBound]
                    rest.append(pending[pending.index(after: end)...])
                    capture.append(Data(rest))
                    pending = Data()
                    let ready = waiters
                    waiters = []
                    return ready
                }
                // Keep the partial marker until the rest arrives.
                capture.append(Data(pending[..<start.lowerBound]))
                pending = Data(pending[start.lowerBound...])
                return []
            }
            // Keep a tail that could be the start of a marker.
            let keep = min(pending.count, prefix.count + 12)
            capture.append(Data(pending.prefix(pending.count - keep)))
            pending = Data(pending.suffix(keep))
            return []
        }
        for waiter in ready { waiter.resume() }
    }

    func waitForExit() async {
        await withCheckedContinuation { continuation in
            let resumeNow = lock.withLock {
                if _exitCode != nil || stopsWaiting { return true }
                waiters.append(continuation)
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    /// Ends `waitForExit` calls without a marker.
    func cancelWaiting() {
        let ready = lock.withLock {
            stopsWaiting = true
            let ready = waiters
            waiters = []
            return ready
        }
        for waiter in ready { waiter.resume() }
    }
}
