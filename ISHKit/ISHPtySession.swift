import Foundation

/// An interactive program on a pseudo-terminal in iSH, for the terminal pane.
public final class ISHPtySession: @unchecked Sendable {
    /// Terminal output, called on a kernel thread.
    public var onOutput: (@Sendable (Data) -> Void)?
    /// Called once with the exit code when the program ends.
    public var onExit: (@Sendable (Int32) -> Void)?

    private let kernel: ISHKernel
    private let lock = NSLock()
    private var pty: OpaquePointer?
    public private(set) var pid: Int32 = 0

    public init(kernel: ISHKernel = .shared) {
        self.kernel = kernel
    }

    deinit {
        if let pty { ish_pty_close(pty) }
    }

    /// Starts `command` (default: a login shell) in `directory`.
    public func start(command: [String] = ["/bin/sh", "-l"], directory: String? = nil, cols: Int, rows: Int) async throws {
        try await kernel.waitUntilReady()
        var argv = command
        if let directory {
            argv = ["/bin/sh", "-c", "cd -- \"$0\" 2>/dev/null; exec \"$@\"", directory] + command
        }
        var environment = ISHRuntime.baseEnvironment
        environment["TERM"] = "xterm-256color"
        environment["PAGER"] = "less"
        environment["GIT_PAGER"] = "less"
        let context = Unmanaged.passUnretained(self).toOpaque()
        let (pty, pid) = try kernel.spawnPty(
            argv: argv,
            environment: environment.map { "\($0.key)=\($0.value)" }.sorted(),
            cols: cols, rows: rows,
            output: { bytes, length, context in
                guard let bytes, let context else { return }
                let session = Unmanaged<ISHPtySession>.fromOpaque(context).takeUnretainedValue()
                session.onOutput?(Data(bytes: bytes, count: length))
            },
            context: context
        )
        lock.withLock {
            self.pty = pty
            self.pid = pid
        }
        let kernel = self.kernel
        Task.detached { [weak self] in
            let status = await kernel.waitForExit(pid)
            guard let self else { return }
            self.onExit?(status.map(ISHKernel.exitCode(fromStatus:)) ?? 0)
        }
    }

    /// Sends keystrokes.
    public func write(_ data: Data) {
        guard let pty = lock.withLock({ pty }) else { return }
        data.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress?.assumingMemoryBound(to: CChar.self) else { return }
            ish_pty_write(pty, base, buffer.count)
        }
    }

    public func resize(cols: Int, rows: Int) {
        guard let pty = lock.withLock({ pty }) else { return }
        ish_pty_resize(pty, Int32(cols), Int32(rows))
    }

    /// Hangs up: the program gets SIGHUP, and output stops.
    public func close() {
        let pty: OpaquePointer? = lock.withLock {
            defer { self.pty = nil }
            return self.pty
        }
        if let pty { ish_pty_close(pty) }
    }

    public var isRunning: Bool { lock.withLock { pty != nil } }
}
