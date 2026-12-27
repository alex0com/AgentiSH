import Foundation
import Network
import os

/// The iSH kernel: one per app process, booted once and never shut down.
///
/// Calls that create processes go through `queue`, one at a time, because iSH keeps the task
/// being set up in a thread-local variable.
public final class ISHKernel: @unchecked Sendable {
    public static let shared = ISHKernel()

    public enum State: Sendable, Equatable {
        case idle
        /// Unpacking the root filesystem (first launch or after a reset).
        case installing(Double)
        case booting
        case ready
        case failed(String)
    }

    /// Where the kernel's files live.
    public struct Locations: Sendable {
        /// The Alpine root filesystem archive bundled with the app.
        public var archive: URL
        /// The unpacked root (`data/` and `meta.db`).
        public var root: URL
        /// The folder mounted at `/projects`.
        public var projects: URL

        public init(archive: URL, root: URL, projects: URL) {
            self.archive = archive
            self.root = root
            self.projects = projects
        }

        /// `Application Support/agentios/rootfs/default` and `Documents/Projects`, with the archive
        /// from ISHKit's bundle.
        public static var standard: Locations {
            let fileManager = FileManager.default
            let support = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            let documents = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
            return Locations(
                archive: ISHKernel.bundledArchive ?? support.appendingPathComponent("rootfs.tar.gz"),
                root: support.appendingPathComponent("agentios/rootfs/default", isDirectory: true),
                projects: documents.appendingPathComponent("Projects", isDirectory: true)
            )
        }
    }

    /// pid 1's configuration: no gettys or services, init only adopts and reaps processes.
    static let inittab = """
    # Written by agentios at every boot. The app opens its own terminals, so there are no gettys,
    # and iSH has no services to start: init only adopts and reaps processes.
    ::sysinit:/bin/mkdir -p /run /tmp /var/tmp

    """

    /// The root filesystem archive in ISHKit's bundle.
    public static var bundledArchive: URL? {
        Bundle(for: ISHKernel.self).url(forResource: "rootfs", withExtension: "tar.gz")
    }

    let queue = DispatchQueue(label: "local.agentios.ish.kernel", qos: .userInitiated)
    private let lock = NSLock()
    private var _state: State = .idle
    private var bootTask: Task<Void, Error>?
    private var observers: [UUID: @Sendable (State) -> Void] = [:]
    private var exitWaiters: [Int32: CheckedContinuation<Int32?, Never>] = [:]
    /// Exits that arrived before anyone waited for them (a command can finish very quickly).
    private var unclaimedExits: [Int32: (status: Int32, time: Date)] = [:]
    private var pathMonitor: NWPathMonitor?
    private let log = Logger(subsystem: "local.agentios.app", category: "ish")

    init() {}

    public var state: State { lock.withLock { _state } }

    private func setState(_ state: State) {
        let observers = lock.withLock {
            _state = state
            return Array(self.observers.values)
        }
        for observer in observers { observer(state) }
    }

    /// Calls `observer` now and whenever the state changes; returns a token for `removeObserver`.
    @discardableResult
    public func addObserver(_ observer: @escaping @Sendable (State) -> Void) -> UUID {
        let id = UUID()
        let state = lock.withLock {
            observers[id] = observer
            return _state
        }
        observer(state)
        return id
    }

    public func removeObserver(_ id: UUID) {
        lock.withLock { observers[id] = nil }
    }

    // MARK: Boot

    /// Installs the root filesystem if needed and boots. Safe to call more than once: later calls
    /// wait for the first.
    public func boot(_ locations: Locations = .standard) async throws {
        let task: Task<Void, Error> = lock.withLock {
            if let bootTask { return bootTask }
            let task = Task.detached(priority: .userInitiated) { [self] in try await self.performBoot(locations) }
            bootTask = task
            return task
        }
        try await task.value
    }

    /// Waits until the kernel is ready, booting it with the standard locations if nobody has.
    public func waitUntilReady() async throws {
        if state == .ready { return }
        try await boot()
    }

    private func performBoot(_ locations: Locations) async throws {
        let fileManager = FileManager.default
        do {
            try fileManager.createDirectory(at: locations.projects, withIntermediateDirectories: true)
            if !fileManager.fileExists(atPath: locations.root.appendingPathComponent("meta.db").path) {
                try await install(locations)
            }
            setState(.booting)
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                queue.async { [self] in
                    let context = Unmanaged.passUnretained(self).toOpaque()
                    ish_set_exit_callback({ pid, status, context in
                        guard let context else { return }
                        Unmanaged<ISHKernel>.fromOpaque(context).takeUnretainedValue().processExited(pid: pid, status: status)
                    }, context)
                    var error = [CChar](repeating: 0, count: 512)
                    let result = ish_boot(locations.root.path, locations.projects.path, Self.inittab, NSTemporaryDirectory(), &error, error.count)
                    if result == 0 {
                        continuation.resume()
                    } else {
                        continuation.resume(throwing: ISHError.boot(String(cString: error)))
                    }
                }
            }
            watchNetwork()
            setState(.ready)
            log.info("iSH booted")
        } catch {
            log.error("iSH boot failed: \(error.localizedDescription, privacy: .public)")
            setState(.failed(error.localizedDescription))
            lock.withLock { bootTask = nil }
            throw error
        }
    }

    /// Unpacks the archive next to the root, then moves it into place, so an interrupted import
    /// never leaves a half-made root.
    private func install(_ locations: Locations) async throws {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: locations.archive.path) else {
            throw ISHError.boot("The Linux root filesystem is missing from the app.")
        }
        setState(.installing(0))
        let parent = locations.root.deletingLastPathComponent()
        try fileManager.createDirectory(at: parent, withIntermediateDirectories: true)
        let staging = parent.appendingPathComponent("importing-\(UUID().uuidString)", isDirectory: true)
        let box = ProgressBox { [weak self] fraction in self?.setState(.installing(fraction)) }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                var error = [CChar](repeating: 0, count: 512)
                let context = Unmanaged.passUnretained(box).toOpaque()
                let result = ish_import_rootfs(locations.archive.path, staging.path, { context, fraction in
                    guard let context else { return }
                    Unmanaged<ProgressBox>.fromOpaque(context).takeUnretainedValue().report(fraction)
                }, context, &error, error.count)
                withExtendedLifetime(box) {
                    if result == 0 {
                        continuation.resume()
                    } else {
                        try? FileManager.default.removeItem(at: staging)
                        continuation.resume(throwing: ISHError.boot("Couldn't unpack the Linux root filesystem: \(String(cString: error))"))
                    }
                }
            }
        }
        if fileManager.fileExists(atPath: locations.root.path) { try fileManager.removeItem(at: locations.root) }
        try fileManager.moveItem(at: staging, to: locations.root)
        var root = locations.root
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? root.setResourceValues(values)
    }

    /// Deletes the root filesystem; the next launch unpacks a fresh one. Installed packages and
    /// files outside `/projects` are lost. Only call before booting (the kernel can't restart).
    public static func resetRoot(_ locations: Locations = .standard) throws {
        if FileManager.default.fileExists(atPath: locations.root.path) {
            try FileManager.default.removeItem(at: locations.root)
        }
    }

    private func watchNetwork() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self, path.status == .satisfied else { return }
            self.queue.async { ish_update_dns() }
        }
        monitor.start(queue: DispatchQueue.global(qos: .utility))
        pathMonitor = monitor
    }

    // MARK: Processes

    /// Starts a process (see `ish_spawn`). The kernel owns the descriptors after a successful call.
    func spawn(argv: [String], environment: [String], stdin: Int32, stdout: Int32, stderr: Int32) throws -> Int32 {
        try queue.sync {
            var pid: Int32 = 0
            let result = withCStrings(argv) { argv in
                withCStrings(environment) { envp in
                    ish_spawn(argv, envp, stdin, stdout, stderr, &pid)
                }
            }
            if result < 0 { throw ISHError.spawn(result) }
            return pid
        }
    }

    /// Starts a program on a new pseudo-terminal.
    func spawnPty(argv: [String], environment: [String], cols: Int, rows: Int,
                  output: ish_pty_output_callback, context: UnsafeMutableRawPointer) throws -> (OpaquePointer, Int32) {
        try queue.sync {
            var pid: Int32 = 0
            var error: Int32 = 0
            let pty = withCStrings(argv) { argv in
                withCStrings(environment) { envp in
                    ish_pty_spawn(argv, envp, Int32(cols), Int32(rows), output, context, &pid, &error)
                }
            }
            guard let pty else { throw ISHError.spawn(error) }
            return (pty, pid)
        }
    }

    /// Sends `signal` to the process group `pgid` (a spawned process's pid). Returns `false` when
    /// the group no longer exists.
    @discardableResult
    func killGroup(_ pgid: Int32, signal: Int32 = 9) -> Bool {
        ish_kill_group(pgid, signal) != -3 // _ESRCH
    }

    /// Kills the process group a few more times: a process can fork while the first signal is on
    /// its way, and its children join the group too.
    func killStragglers(_ pgid: Int32) async {
        for _ in 0..<3 {
            try? await Task.sleep(for: .milliseconds(50))
            guard killGroup(pgid) else { return }
        }
    }

    /// The wait status of `pid` once it exits, or `nil` if the calling task is cancelled first.
    func waitForExit(_ pid: Int32) async -> Int32? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Int32?, Never>) in
                let early: Int32? = lock.withLock {
                    if let exit = unclaimedExits.removeValue(forKey: pid) { return exit.status }
                    if Task.isCancelled { return Int32.min }
                    exitWaiters[pid] = continuation
                    return nil
                }
                if let early { continuation.resume(returning: early == Int32.min ? nil : early) }
            }
        } onCancel: {
            let waiter = lock.withLock { exitWaiters.removeValue(forKey: pid) }
            waiter?.resume(returning: nil)
        }
    }

    /// From the kernel's exit hook: on the exiting task's thread, with iSH's process lock held.
    private func processExited(pid: Int32, status: Int32) {
        let waiter: CheckedContinuation<Int32?, Never>? = lock.withLock {
            if let waiter = exitWaiters.removeValue(forKey: pid) { return waiter }
            // Orphans init adopted also end up here; keep a few minutes of history at most.
            let now = Date()
            if unclaimedExits.count > 256 {
                unclaimedExits = unclaimedExits.filter { now.timeIntervalSince($0.value.time) < 120 }
            }
            unclaimedExits[pid] = (status, now)
            return nil
        }
        waiter?.resume(returning: status)
    }

    /// The exit code a shell would report for a wait status: the code, or 128 + the signal.
    static func exitCode(fromStatus status: Int32) -> Int32 {
        let signal = status & 0x7f
        return signal == 0 ? (status >> 8) & 0xff : 128 + signal
    }
}

public enum ISHError: LocalizedError, Equatable {
    case boot(String)
    case spawn(Int32)
    case notReady

    public var errorDescription: String? {
        switch self {
        case .boot(let message): message
        case .spawn(let code): "Couldn't start the program in iSH (error \(-code))."
        case .notReady: "The Linux environment isn't ready."
        }
    }
}

/// Passes progress from the C import callback to Swift.
private final class ProgressBox: @unchecked Sendable {
    private let handler: @Sendable (Double) -> Void
    private var last = -1.0

    init(_ handler: @escaping @Sendable (Double) -> Void) { self.handler = handler }

    func report(_ fraction: Double) {
        // The callback fires for every file; report whole percents.
        guard fraction - last >= 0.01 || fraction >= 1 else { return }
        last = fraction
        handler(fraction)
    }
}

/// Calls `body` with a NULL-terminated C array of the strings.
func withCStrings<R>(_ strings: [String], _ body: (UnsafePointer<UnsafePointer<CChar>?>) -> R) -> R {
    let duplicates = strings.map { strdup($0) }
    defer { duplicates.forEach { free($0) } }
    var pointers: [UnsafePointer<CChar>?] = duplicates.map { UnsafePointer($0) }
    pointers.append(nil)
    return pointers.withUnsafeBufferPointer { body($0.baseAddress!) }
}
