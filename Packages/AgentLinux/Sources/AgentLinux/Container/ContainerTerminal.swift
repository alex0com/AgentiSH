import Foundation
import SwiptermKit

/// An interactive login shell on a terminal in a project's container, for the terminal pane.
public final class ContainerTerminal: @unchecked Sendable {
    /// Terminal output, called on a background task.
    public var onOutput: (@Sendable (Data) -> Void)?
    /// Called once with the exit code when the shell ends (also when the container stops).
    public var onExit: (@Sendable (Int32) -> Void)?

    private let container: LinuxContainer
    private let lock = NSLock()
    private var terminal: LinuxTerminal?
    private var process: LinuxProcess?
    private var isClosed = false
    /// Keystrokes, written in order by one task.
    private let input: AsyncStream<Data>
    private let inputContinuation: AsyncStream<Data>.Continuation

    public init(container: LinuxContainer) {
        self.container = container
        (input, inputContinuation) = AsyncStream.makeStream(of: Data.self)
    }

    deinit {
        terminal?.close()
    }

    /// Starts root's login shell in `directory` (setting the container up and booting it when needed).
    public func start(directory: String? = nil, cols: Int, rows: Int) async throws {
        let runtime = try await container.runningRuntime()
        let terminal = try await runtime.makeTerminal(size: TerminalSize(columns: UInt16(clamping: cols), rows: UInt16(clamping: rows)))
        let process: LinuxProcess
        do {
            process = try await runtime.login(
                user: "root",
                on: terminal,
                workingDirectory: directory,
                environment: [
                    "TERM": "xterm-256color",
                    "COLORTERM": "truecolor",
                    "LANG": "C.UTF-8",
                ]
            )
        } catch {
            terminal.close()
            throw error
        }
        let closed = lock.withLock {
            self.terminal = terminal
            self.process = process
            return isClosed
        }
        if closed {
            close()
            return
        }
        Task.detached { [input] in
            for await data in input {
                await terminal.write(data)
            }
        }
        Task.detached { [weak self] in
            for await chunk in terminal.output {
                self?.onOutput?(chunk)
            }
        }
        Task.detached { [weak self] in
            let termination = await process.termination
            let code: Int32 = switch termination {
            case .exited(let code): code
            case .signaled(let signal): 128 + signal.rawValue
            }
            self?.onExit?(code)
        }
    }

    /// Sends keystrokes.
    public func write(_ data: Data) {
        inputContinuation.yield(data)
    }

    public func resize(cols: Int, rows: Int) {
        guard let terminal = lock.withLock({ terminal }) else { return }
        terminal.resize(TerminalSize(columns: UInt16(clamping: cols), rows: UInt16(clamping: rows)))
    }

    /// Hangs up: the shell gets SIGHUP, and output stops.
    public func close() {
        let (terminal, process) = lock.withLock {
            isClosed = true
            defer {
                self.terminal = nil
                self.process = nil
            }
            return (self.terminal, self.process)
        }
        inputContinuation.finish()
        try? process?.send(ProcessSignal(rawValue: SIGHUP))
        terminal?.close()
    }

    public var isRunning: Bool { lock.withLock { process != nil } }
}
