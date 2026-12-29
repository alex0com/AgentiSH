import AgentCore
import Foundation
import Observation

/// Every project's container, and the one machine they share: at most one container sets up or runs at a
/// time. A container that needs the machine stops the one that has it, unless the agent is running a
/// command there or it's setting up.
@MainActor
@Observable
public final class LinuxContainers {
    public struct BusyError: LocalizedError {
        public let project: String?

        public var errorDescription: String? {
            "Linux is busy in \(project.map { "“\($0)”" } ?? "another project"). Try again when its command or setup has finished."
        }
    }

    public let catalog: DistributionCatalog
    /// `Application Support/LocalAgentShell/containers`.
    public let directory: URL
    /// `Documents/Projects`: each project's folder is mounted at `/projects/<folder>`.
    public let projectsDirectory: URL
    /// Called when a container's environment changes (another kernel, a reset to another distribution), to
    /// save it in the project.
    @ObservationIgnored public var onEnvironmentChange: (@MainActor (UUID, LinuxEnvironment) -> Void)?
    /// Names for "busy" messages, by project ID.
    @ObservationIgnored public var projectName: (@MainActor (UUID) -> String?)?

    private var containers: [UUID: LinuxContainer] = [:]
    /// The container that sets up or runs.
    public private(set) var machineOwner: LinuxContainer?
    @ObservationIgnored private var isSuspended = false

    public init(
        directory: URL = LinuxContainers.defaultDirectory,
        projectsDirectory: URL,
        catalog: DistributionCatalog = DistributionCatalog()
    ) {
        self.directory = directory
        self.projectsDirectory = projectsDirectory
        self.catalog = catalog
    }

    public nonisolated static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LocalAgentShell/containers", isDirectory: true)
    }

    /// The project's container (made on first use; nothing is installed until it's prepared).
    public func container(for projectID: UUID, folder: String, environment: LinuxEnvironment) -> LinuxContainer {
        if let existing = containers[projectID] { return existing }
        let container = LinuxContainer(
            id: projectID,
            environment: environment,
            directory: directory.appendingPathComponent(projectID.uuidString, isDirectory: true),
            projectHost: projectsDirectory.appendingPathComponent(folder, isDirectory: true),
            projectGuest: "/projects/\(folder)",
            hostname: Self.hostname(for: folder)
        )
        container.manager = self
        containers[projectID] = container
        return container
    }

    /// The container if it was made in this session.
    public func existingContainer(for projectID: UUID) -> LinuxContainer? {
        containers[projectID]
    }

    /// Stops and deletes a project's container (the project folder stays).
    public func deleteContainer(for projectID: UUID) async {
        if let container = containers.removeValue(forKey: projectID) {
            await container.delete()
        } else {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(projectID.uuidString, isDirectory: true))
        }
    }

    // MARK: Machine

    func claimMachine(for container: LinuxContainer) async throws {
        while let owner = machineOwner, owner !== container {
            guard owner.isIdle else { throw BusyError(project: projectName?(owner.id)) }
            await owner.stop()
            // `stop` releases the machine unless the owner was setting up.
            if machineOwner === owner { machineOwner = nil }
        }
        machineOwner = container
    }

    func releaseMachine(from container: LinuxContainer) {
        if machineOwner === container { machineOwner = nil }
    }

    func environmentDidChange(_ container: LinuxContainer) {
        onEnvironmentChange?(container.id, container.environment)
    }

    // MARK: App lifecycle

    /// The app went to the background: the guest stops running until `resume`.
    public func suspend() {
        guard !isSuspended else { return }
        isSuspended = true
        machineOwner?.suspend()
    }

    public func resume() {
        guard isSuspended else { return }
        isSuspended = false
        machineOwner?.resume()
    }

    /// Memory is low: the guest returns the memory it doesn't use.
    public func reclaimMemory() {
        machineOwner?.reclaimMemory()
    }

    /// Stops the running container (for example before a large on-device model loads).
    public func stopRunning() async {
        guard let owner = machineOwner, owner.isIdle else { return }
        await owner.stop()
    }

    /// A host name from a project folder: letters, digits and dashes, at most 63 characters.
    static func hostname(for folder: String) -> String {
        let allowed = folder.lowercased().map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" }
        let name = String(allowed).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return name.isEmpty ? "project" : String(name.prefix(63))
    }
}
