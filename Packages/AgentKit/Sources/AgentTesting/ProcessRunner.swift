#if os(macOS)
import AgentTools
import Foundation

/// Result of one host process run.
public struct ProcessResult: Sendable, Hashable {
    public var exitCode: Int32
    public var stdout: CapturedOutput
    public var stderr: CapturedOutput
    /// The run hit its deadline and was terminated.
    public var timedOut: Bool
    public var duration: Duration
}

/// Runs one host executable with optional stdin, a deadline, and bounded output capture.
/// Cancelling the calling task terminates the process (SIGTERM, then SIGKILL after `killGrace`).
public enum ProcessRunner {
    public static func run(
        executable: URL,
        arguments: [String],
        stdin: Data? = nil,
        environment: [String: String]? = nil,
        workingDirectory: URL? = nil,
        timeout: Duration? = nil,
        captureLimit: Int = 1 << 20,
        killGrace: Duration = .seconds(3)
    ) async throws -> ProcessResult {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        if let environment { process.environment = environment }
        if let workingDirectory { process.currentDirectoryURL = workingDirectory }
        let outPipe = Pipe(), errPipe = Pipe(), inPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        process.standardInput = stdin == nil ? FileHandle.nullDevice : inPipe

        let stdoutBox = CaptureBuffer(limit: captureLimit)
        let stderrBox = CaptureBuffer(limit: captureLimit)
        let state = RunState()
        let clock = ContinuousClock()
        let start = clock.now

        let exit: Int32 = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int32, Error>) in
                let drained = DispatchGroup()
                for (pipe, box) in [(outPipe, stdoutBox), (errPipe, stderrBox)] {
                    drained.enter()
                    pipe.fileHandleForReading.readabilityHandler = { handle in
                        let chunk = handle.availableData
                        if chunk.isEmpty {
                            handle.readabilityHandler = nil
                            drained.leave()
                        } else {
                            box.append(chunk)
                        }
                    }
                }
                process.terminationHandler = { finished in
                    // Wait for both pipes to reach EOF so no trailing output is lost.
                    drained.notify(queue: .global()) {
                        continuation.resume(returning: finished.terminationStatus)
                    }
                }
                do {
                    try process.run()
                } catch {
                    outPipe.fileHandleForReading.readabilityHandler = nil
                    errPipe.fileHandleForReading.readabilityHandler = nil
                    continuation.resume(throwing: error)
                    return
                }
                state.started(process)
                // Cancellation that arrived before `started` found no process to stop.
                if Task.isCancelled { Self.terminate(process, grace: killGrace) }
                if let stdin {
                    let writer = inPipe.fileHandleForWriting
                    DispatchQueue.global().async {
                        // A process that exits without reading stdin closes the pipe; ignore that write error.
                        try? writer.write(contentsOf: stdin)
                        try? writer.close()
                    }
                }
                if let timeout {
                    Task.detached {
                        try? await Task.sleep(for: timeout)
                        if state.isRunning {
                            state.markTimedOut()
                            Self.terminate(process, grace: killGrace)
                        }
                    }
                }
            }
        } onCancel: {
            if let process = state.process { Self.terminate(process, grace: killGrace) }
        }
        try Task.checkCancellation()
        return ProcessResult(
            exitCode: exit,
            stdout: stdoutBox.snapshot,
            stderr: stderrBox.snapshot,
            timedOut: state.didTimeOut,
            duration: clock.now - start
        )
    }

    static func terminate(_ process: Process, grace: Duration) {
        guard process.isRunning else { return }
        process.terminate()
        let pid = process.processIdentifier
        Task.detached {
            try? await Task.sleep(for: grace)
            if process.isRunning { kill(pid, SIGKILL) }
        }
    }
}

/// Process handle and timeout flag shared between the run, its deadline task, and cancellation.
final class RunState: @unchecked Sendable {
    private let lock = NSLock()
    private var handle: Process?
    private var timedOut = false

    func started(_ process: Process) { lock.withLock { handle = process } }
    var process: Process? { lock.withLock { handle } }
    var isRunning: Bool { lock.withLock { handle?.isRunning ?? false } }
    func markTimedOut() { lock.withLock { timedOut = true } }
    var didTimeOut: Bool { lock.withLock { timedOut } }
}
#endif
