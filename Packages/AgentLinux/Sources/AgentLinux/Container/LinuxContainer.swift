import AgentCore
import AgentTools
import Foundation
import Observation
import SwiptermKernel
import SwiptermKit

/// A project's Linux: a distribution's root filesystem in a disk image of its own, set up once and then
/// booted when the project's commands or terminal need it.
///
/// Containers share one machine: `LinuxContainers` lets one of them set up or run at a time.
@MainActor
@Observable
public final class LinuxContainer {
    public enum State: Equatable, Sendable {
        /// Nothing on disk yet, or a setup that stopped before it finished.
        case notInstalled
        case installing(SetupProgress)
        case stopped
        case booting
        case running
        case failed(Failure)
    }

    public struct SetupProgress: Equatable, Sendable {
        public var step: String
        /// `nil` while the step's length is unknown.
        public var fraction: Double?
    }

    public struct Failure: Equatable, Sendable, LocalizedError {
        public var message: String
        /// Setup failed (Retry continues it); otherwise booting failed.
        public var duringSetup: Bool
        /// A kernel to try instead, when booting with this one failed.
        public var alternativeKernel: LinuxEnvironment.Kernel?

        public var errorDescription: String? { message }
    }

    /// What is installed: written when setup finishes, kept in `container.json`.
    public struct Installation: Codable, Sendable, Equatable {
        public var distribution: LinuxDistribution
        public var releaseKey: String
        public var releaseTitle: String
        public var buildSerial: String
        public var osRelease: OSRelease?
        /// Whether setup installed the distribution's own kernel.
        public var hasDistributionKernel: Bool
        public var setupCompleted: Bool
        public var installedAt: Date
    }

    public let id: UUID
    public private(set) var environment: LinuxEnvironment
    public private(set) var installation: Installation?
    public private(set) var state: State
    /// Setup and boot output.
    public let console = ConsoleLog()
    /// The ports programs listen on, and which the device shares.
    public let ports: PortForwarding

    let directory: URL
    /// The project folder on the device, mounted in the guest at `projectGuest`.
    let projectHost: URL
    let projectGuest: String
    let hostname: String
    @ObservationIgnored weak var manager: LinuxContainers?
    @ObservationIgnored private(set) var runtime: LinuxRuntime?
    @ObservationIgnored private var operation: Task<Void, Never>?
    @ObservationIgnored private var bootGeneration = 0
    /// Agent commands running now: the container isn't stopped for another one while they run.
    @ObservationIgnored private(set) var activeCommands = 0

    var rootURL: URL { directory.appendingPathComponent("root", isDirectory: true) }
    var metadataURL: URL { directory.appendingPathComponent("container.json") }
    var downloadsURL: URL { directory.appendingPathComponent("downloads", isDirectory: true) }

    init(id: UUID, environment: LinuxEnvironment, directory: URL, projectHost: URL, projectGuest: String, hostname: String) {
        self.id = id
        self.environment = environment
        self.directory = directory
        self.projectHost = projectHost
        self.projectGuest = projectGuest
        self.hostname = hostname
        ports = PortForwarding(fileURL: directory.appendingPathComponent("ports.json"))
        let installation = (try? Data(contentsOf: directory.appendingPathComponent("container.json")))
            .flatMap { try? JSONDecoder().decode(Installation.self, from: $0) }
        self.installation = installation
        let installed = installation?.setupCompleted == true
            && LinuxRootImage.isInstalled(at: directory.appendingPathComponent("root", isDirectory: true))
        state = installed ? .stopped : .notInstalled
    }

    // MARK: Status

    public var distribution: LinuxDistribution {
        installation?.distribution ?? LinuxDistribution(rawValue: environment.distribution) ?? .default
    }

    public var isInstalled: Bool { installation?.setupCompleted == true }

    public var isRunning: Bool { state == .running }

    /// For example "Debian GNU/Linux 13 (trixie)".
    public var displayName: String {
        installation?.osRelease?.prettyName ?? "\(distribution.displayName) \(installation?.releaseTitle ?? "")".trimmingCharacters(in: .whitespaces)
    }

    /// Disk space the container's files take on the device.
    public func diskUsage() async -> Int64 {
        let directory = directory
        return await Task.detached {
            var total: Int64 = 0
            let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey]
            let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: keys)
            while let url = enumerator?.nextObject() as? URL {
                let values = try? url.resourceValues(forKeys: Set(keys))
                total += Int64(values?.totalFileAllocatedSize ?? values?.fileAllocatedSize ?? 0)
            }
            return total
        }.value
    }

    // MARK: Control

    /// Starts setting up when nothing is installed; otherwise does nothing.
    public func prepare() {
        guard operation == nil, state == .notInstalled else { return }
        begin { await self.install() }
    }

    /// Boots (setting up first when needed).
    public func start() {
        Task { _ = try? await runningRuntime() }
    }

    /// Tries the failed setup or boot again, optionally with another kernel.
    public func retry(kernel: LinuxEnvironment.Kernel? = nil) {
        guard operation == nil, case .failed = state else { return }
        if let kernel {
            environment.kernel = kernel
            manager?.environmentDidChange(self)
        }
        state = isInstalled ? .stopped : .notInstalled
        start()
    }

    /// Shuts the guest down. Its processes, including terminal shells, end.
    public func stop() async {
        operation?.cancel()
        await operation?.value
        bootGeneration += 1
        await shutDownRuntime()
        if isInstalled {
            state = .stopped
        } else if case .failed = state {
        } else {
            state = .notInstalled
        }
    }

    /// Changes the kernel and restarts the container when it runs.
    public func setKernel(_ kernel: LinuxEnvironment.Kernel) async {
        guard kernel != environment.kernel else { return }
        let wasRunning = isRunning
        await stop()
        environment.kernel = kernel
        manager?.environmentDidChange(self)
        if wasRunning { start() }
    }

    /// Whether the kernel can be chosen without setting the container up again.
    public func canUse(_ kernel: LinuxEnvironment.Kernel) -> Bool {
        switch kernel {
        case .builtIn: true
        case .distribution, .release: installation?.hasDistributionKernel == true || !installedKernels().isEmpty
        }
    }

    /// Kernel releases installed in the root.
    public func installedKernels() -> [String] {
        guard isInstalled else { return [] }
        return (try? LinuxRootImage.installedKernels(at: rootURL)) ?? []
    }

    /// Deletes everything but the project folder and sets the container up again, optionally as another
    /// distribution or with another kernel.
    public func reset(to environment: LinuxEnvironment? = nil) async {
        await stop()
        try? FileManager.default.removeItem(at: directory)
        // The ports to share belong to the project: they stay.
        ports.persist()
        installation = nil
        console.clear()
        if let environment {
            self.environment = environment
            manager?.environmentDidChange(self)
        }
        state = .notInstalled
        prepare()
    }

    /// Stops the container and deletes its files (not the project folder).
    func delete() async {
        await stop()
        try? FileManager.default.removeItem(at: directory)
        installation = nil
        state = .notInstalled
    }

    func suspend() { runtime?.suspend() }

    func resume() { runtime?.resume() }

    func reclaimMemory() { runtime?.reclaimMemory() }

    // MARK: Runtime for commands and terminals

    /// The running guest, after setting up and booting when needed. Fails with the container's failure.
    func runningRuntime() async throws -> LinuxRuntime {
        // Each is tried once per call: a failure the second time is the answer.
        var triedSetup = false
        var triedBoot = false
        while true {
            try Task.checkCancellation()
            if let operation {
                await operation.value
                continue
            }
            switch state {
            case .running:
                if let runtime { return runtime }
                state = .stopped
            case .notInstalled:
                guard !triedSetup else { throw Failure(message: "Linux isn't set up.", duringSetup: true) }
                triedSetup = true
                begin { await self.install() }
            case .stopped:
                guard !triedBoot else { throw Failure(message: "Linux didn't start.", duringSetup: false) }
                triedBoot = true
                begin { await self.boot() }
            case .failed(let failure):
                guard !(failure.duringSetup ? triedSetup : triedBoot) else { throw failure }
                state = isInstalled ? .stopped : .notInstalled
            case .installing, .booting:
                // An operation is always set in these states; wait for its end.
                try await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    func beginCommand() { activeCommands += 1 }

    func endCommand() { activeCommands -= 1 }

    /// Whether another container may stop this one to run.
    var isIdle: Bool {
        guard activeCommands == 0 else { return false }
        if case .installing = state { return false }
        return true
    }

    // MARK: Operations

    private func begin(_ body: @escaping @MainActor () async -> Void) {
        operation = Task {
            await body()
            operation = nil
        }
    }

    func setProgress(_ step: String, fraction: Double? = nil) {
        state = .installing(SetupProgress(step: step, fraction: fraction))
    }

    func saveInstallation(_ installation: Installation) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(installation).write(to: metadataURL, options: .atomic)
        self.installation = installation
    }

    private func install() async {
        do {
            try await ContainerBuilder(container: self).build()
            state = .stopped
        } catch is CancellationError {
            state = .notInstalled
        } catch {
            let output = console.lastLines(12)
            var message = error.diagnosticMessage
            if !output.isEmpty, !message.contains(output) {
                message += "\n\n" + output
            }
            state = .failed(Failure(message: message, duringSetup: true))
        }
        manager?.releaseMachine(from: self)
    }

    private func boot() async {
        do {
            try await manager?.claimMachine(for: self)
        } catch {
            state = .failed(Failure(message: error.diagnosticMessage, duringSetup: false))
            return
        }
        state = .booting
        console.clear()
        bootGeneration += 1
        let generation = bootGeneration
        let configuration = LinuxRuntime.Configuration(
            root: rootURL,
            initMode: .system,
            kernel: Self.runtimeKernel(for: environment.kernel),
            hostname: hostname,
            forwarding: ports.savedForwarding,
            consoleOutput: { [weak self] data in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.console.append(data) } }
            },
            haltHandler: { [weak self] reason in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.runtimeDidHalt(reason, generation: generation) } }
            }
        )
        let projectHost = projectHost
        let projectGuest = projectGuest
        do {
            try FileManager.default.createDirectory(at: projectHost, withIntermediateDirectories: true)
            let runtime = try await LinuxRuntime.boot(configuration) { runtime in
                do {
                    try await runtime.mount(projectHost, at: projectGuest, readOnly: false)
                } catch let error as LinuxError where error == .ENODEV {
                    throw LinuxSetupError("This kernel can't share the project folder with Linux (it has no virtiofs). Use the Built-in kernel.")
                }
                try await FetchCommand.register(on: runtime, progress: nil)
            }
            self.runtime = runtime
            ports.attach(runtime.network)
            try await runtime.waitReady(timeout: 300)
            guard generation == bootGeneration else { throw CancellationError() }
            state = .running
        } catch {
            await shutDownRuntime()
            guard generation == bootGeneration else { return }
            if error is CancellationError {
                state = .stopped
                return
            }
            var message = error.diagnosticMessage
            let output = console.lastLines(12)
            if !output.isEmpty, !message.contains(output) {
                message += "\n\n" + output
            }
            state = .failed(Failure(message: message, duringSetup: false, alternativeKernel: alternativeKernel()))
        }
    }

    private func alternativeKernel() -> LinuxEnvironment.Kernel? {
        switch environment.kernel {
        case .builtIn: canUse(.distribution) ? .distribution : nil
        case .distribution, .release: .builtIn
        }
    }

    private func runtimeDidHalt(_ reason: LinuxRuntime.HaltReason, generation: Int) {
        guard generation == bootGeneration, runtime != nil, state == .running else { return }
        switch reason {
        case .reboot:
            Task {
                await stop()
                start()
            }
        case .powerOff, .exited(.exited(0)):
            Task { await stop() }
        case .exited(let termination):
            let detail = switch termination {
            case .exited(let code): "init exited with status \(code)"
            case .signaled(let signal): "init was killed by signal \(signal.rawValue)"
            case nil: "init stopped"
            }
            Task {
                await stop()
                var message = "Linux stopped: \(detail)."
                let output = console.lastLines(12)
                if !output.isEmpty { message += "\n\n" + output }
                state = .failed(Failure(message: message, duringSetup: false, alternativeKernel: alternativeKernel()))
            }
        }
    }

    private func shutDownRuntime() async {
        guard let runtime else { return }
        self.runtime = nil
        ports.attach(nil)
        await Task.detached { runtime.shutdown() }.value
        manager?.releaseMachine(from: self)
    }

    static func runtimeKernel(for kernel: LinuxEnvironment.Kernel) -> LinuxRuntime.Configuration.Kernel {
        switch kernel {
        case .builtIn: .native(.swipterm)
        case .distribution: .installed
        case .release(let release): .release(release)
        }
    }
}

extension LinuxContainer {
    /// The container as the agent's prompt and package tools describe it. Before setup has read the
    /// root's `/etc/os-release`, it's the distribution chosen for the project.
    public var system: LinuxSystem {
        let kernel = switch environment.kernel {
        case .builtIn: "built-in kernel"
        case .distribution, .release: "\(distribution.displayName) kernel"
        }
        if let release = installation?.osRelease {
            return LinuxSystem(name: release.prettyName ?? distribution.displayName, osReleaseID: release.id, idLike: release.idLike, kernel: kernel)
        }
        return LinuxSystem(name: distribution.displayName, osReleaseID: distribution.osReleaseID, kernel: kernel)
    }
}
