import Foundation
import Observation
import SwiptermKit

/// A port that a program in the guest listens on, and whether the device shares it: a shared port is
/// mirrored on the device's own addresses (127.0.0.1 and ::1), so Safari and other apps can connect.
public struct LinuxPort: Identifiable, Equatable, Sendable {
    public struct ID: Hashable, Codable, Sendable, CustomStringConvertible {
        public var isUDP: Bool
        public var number: UInt16

        public init(number: UInt16, isUDP: Bool = false) {
            self.number = number
            self.isUDP = isUDP
        }

        public var transport: String { isUDP ? "UDP" : "TCP" }
        public var description: String { "\(number)/\(isUDP ? "udp" : "tcp")" }

        /// iOS uses the port too; sharing it may break system features.
        public var conflictsWithSystem: Bool {
            switch (isUDP, number) {
            case (true, 67), (true, 68), (true, 546), (_, 53), (true, 500), (true, 4500): true
            default: false
            }
        }

        var containerPort: ContainerPort { ContainerPort(isUDP ? .udp : .tcp, number) }

        init(_ port: ContainerPort) {
            self.init(number: port.number, isUDP: port.transportProtocol == .udp)
        }
    }

    /// A program listening on the port.
    public struct Listener: Equatable, Sendable {
        /// The guest address it listens on, such as 0.0.0.0, :: or 127.0.0.1.
        public var address: String
        public var pid: Int32?
        public var name: String?
        /// Started from a terminal or an agent command (not by the init system): shared automatically.
        public var isSession: Bool

        /// Listens on every address, the way a server reachable from outside does.
        var isUnspecified: Bool { address == "0.0.0.0" || address == "::" }
    }

    public enum Problem: Equatable, Sendable {
        /// Another program on the device has the port.
        case addressInUse
        case failed(String)

        public var message: String {
            switch self {
            case .addressInUse: "Port in use"
            case .failed(let message): message
            }
        }
    }

    public let id: ID
    /// Sharing is on (by the user, or automatically for a session's program).
    public let isForwarded: Bool
    public let listeners: [Listener]
    /// Why sharing doesn't work although it's on.
    public let problem: Problem?

    /// Sharing is on and works.
    public var isShared: Bool { isForwarded && problem == nil }

    init(_ port: ContainerNetworkStatus.Port) {
        id = ID(port.id)
        isForwarded = port.isForwarded
        listeners = port.processes.map {
            Listener(address: $0.address, pid: $0.pid, name: $0.name, isSession: $0.isSession)
        }
        problem = Self.problem(of: port)
    }

    // As Swipterm's `ContainerNetworkStatus.Port.failure`.
    private static func problem(of port: ContainerNetworkStatus.Port) -> Problem? {
        guard port.isForwarded else { return nil }
        let failed = port.bindings.filter { $0.state != .bound && $0.state != .pending }
        guard failed.count > 1, !failed.allSatisfy({ $0.state == .addressInUse }) else {
            return failed.first.map { problem(of: $0.state) }
        }
        return .failed(failed.map { "\($0.address): \(problem(of: $0.state).message)" }.joined(separator: "\n"))
    }

    private static func problem(of state: ContainerNetworkStatus.Binding.State) -> Problem {
        if case .failed(let message) = state { return .failed(message) }
        return .addressInUse
    }
}

/// A container's ports and which of them the device shares. Programs started in a session (the terminal,
/// the agent's commands) are shared automatically; others, such as services the init system starts
/// (nginx, databases), only when the user turns them on. The choices are kept with the container and
/// applied at each boot. Adapted from Swipterm's `NetworkMonitor` and `PortForwardingStore`.
@MainActor
@Observable
public final class PortForwarding {
    public typealias Failure = (port: LinuxPort.ID, problem: LinuxPort.Problem)

    private struct Entry: Codable {
        var port: LinuxPort.ID
        /// `nil`: as SwiptermKit decides (shared for a session's programs).
        var isForwarded: Bool?
        /// The user has seen it while it wasn't shared: it no longer counts as new.
        var isSeen: Bool
    }

    private struct NoNetwork: LocalizedError {
        var errorDescription: String? { "Linux isn't running." }
    }

    /// The ports programs listen on now; empty while Linux isn't running.
    public private(set) var ports: [LinuxPort] = [] {
        didSet {
            let failing = Set(ports.filter { $0.problem != nil }.map(\.id))
            seenFailures = seenFailures.filter { failing.contains($0.key) }
            let recovered = ports.filter { $0.isShared && seenPorts.contains($0.id) }.map(\.id)
            if !recovered.isEmpty {
                seenPorts.subtract(recovered)
                try? update(recovered) { $0.isSeen = false }
            }
        }
    }

    private var seenPorts: Set<LinuxPort.ID> = []
    private var seenFailures: [LinuxPort.ID: LinuxPort.Problem] = [:]

    @ObservationIgnored private let fileURL: URL
    @ObservationIgnored private var entries: [LinuxPort.ID: Entry] = [:]
    @ObservationIgnored private var network: ContainerNetwork?

    init(fileURL: URL) {
        self.fileURL = fileURL
        let saved = (try? Data(contentsOf: fileURL)).flatMap { try? JSONDecoder().decode([Entry].self, from: $0) } ?? []
        entries = Dictionary(saved.map { ($0.port, $0) }, uniquingKeysWith: { _, last in last })
    }

    /// A port the user hasn't looked at yet: not shared, listening on every address or started in a
    /// session, or shared but failing in a way not shown yet.
    public var hasNewPorts: Bool {
        ports.contains(where: isNew)
    }

    private func isNew(_ port: LinuxPort) -> Bool {
        if let problem = port.problem {
            return seenFailures[port.id] != problem
        }
        guard !port.isForwarded, !seenPorts.contains(port.id) else { return false }
        return port.listeners.contains { $0.isSession || $0.isUnspecified }
    }

    /// The saved choices, for the runtime's configuration at boot.
    var savedForwarding: [ContainerPort: Bool] {
        Dictionary(uniqueKeysWithValues: entries.values.compactMap { entry in
            entry.isForwarded.map { (entry.port.containerPort, $0) }
        })
    }

    /// Follows a booted runtime's network, or stops (`nil`) when it shuts down.
    func attach(_ network: ContainerNetwork?) {
        guard network !== self.network else { return }
        self.network = network
        seenPorts = Set(entries.values.filter(\.isSeen).map(\.port))
        seenFailures = [:]
        guard let network else {
            ports = []
            return
        }
        network.observe { [weak self, weak network] in
            Task { @MainActor in
                guard let self, let network, network === self.network else { return }
                self.ports = Self.ports(network)
            }
        }
        ports = Self.ports(network)
    }

    /// Shares a port with the device or stops sharing it, and remembers the choice. Returns why it
    /// couldn't be shared; a port that was off stays off then.
    @discardableResult
    public func setForwarding(_ port: LinuxPort.ID, enabled: Bool) -> LinuxPort.Problem? {
        guard let network else { return .failed(NoNetwork().localizedDescription) }
        let wasForwarded = ports.first { $0.id == port }?.isForwarded ?? entries[port]?.isForwarded ?? false
        network.setForwarding(port.containerPort, enabled: enabled)
        let updated = Self.ports(network)
        if enabled, let problem = updated.first(where: { $0.id == port })?.problem {
            if wasForwarded {
                seenFailures[port] = problem
            } else {
                network.setForwarding(port.containerPort, enabled: false)
            }
            ports = Self.ports(network)
            return problem
        }
        do {
            try update([port]) {
                $0.isForwarded = enabled
                $0.isSeen = !enabled
            }
        } catch {
            network.setForwarding(port.containerPort, enabled: wasForwarded)
            ports = Self.ports(network)
            return .failed(error.localizedDescription)
        }
        if enabled {
            seenPorts.remove(port)
        } else {
            seenPorts.insert(port)
        }
        ports = updated
        return nil
    }

    /// The user is looking at the ports: new ones aren't new any more. Returns the failures not shown yet.
    public func markSeen() -> [Failure] {
        let unseen = ports.filter(isNew)
        guard !unseen.isEmpty else { return [] }
        var failures: [Failure] = []
        var ids: [LinuxPort.ID] = []
        for port in unseen {
            if let problem = port.problem {
                seenFailures[port.id] = problem
                failures.append((port.id, problem))
            } else {
                ids.append(port.id)
            }
        }
        seenPorts.formUnion(ids)
        if !ids.isEmpty {
            try? update(ids) { $0.isSeen = true }
        }
        return failures
    }

    /// Writes the choices again (after the container's folder was deleted for a reset).
    func persist() {
        try? save()
    }

    private func update(_ ports: [LinuxPort.ID], _ change: (inout Entry) -> Void) throws {
        let previous = entries
        for port in ports {
            var entry = entries[port] ?? Entry(port: port, isForwarded: nil, isSeen: false)
            change(&entry)
            entries[port] = entry
        }
        do {
            try save()
        } catch {
            entries = previous
            throw error
        }
    }

    private func save() throws {
        guard !entries.isEmpty || FileManager.default.fileExists(atPath: fileURL.path) else { return }
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let sorted = entries.values.sorted { ($0.port.number, $0.port.isUDP ? 1 : 0) < ($1.port.number, $1.port.isUDP ? 1 : 0) }
        try encoder.encode(sorted).write(to: fileURL, options: .atomic)
    }

    private static func ports(_ network: ContainerNetwork) -> [LinuxPort] {
        network.status.ports.map(LinuxPort.init)
    }
}
