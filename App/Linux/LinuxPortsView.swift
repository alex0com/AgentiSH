import AgentLinux
import SwiftUI

/// The ports programs in a project's Linux listen on, grouped by program, each with a switch to share it
/// with this device (as 127.0.0.1:<port>). Programs started in the terminal or by the agent are shared
/// automatically; services started by the init system (nginx, databases) only when switched on here.
/// Adapted from Swipterm's network panel.
struct LinuxPortsView: View {
    let container: LinuxContainer

    @State private var alert: PortAlert?

    private var ports: PortForwarding { container.ports }

    var body: some View {
        let groups = Self.groups(ports.ports)
        List {
            if groups.isEmpty {
                ContentUnavailableView(
                    container.isRunning ? "No Ports" : "Linux Isn't Running",
                    systemImage: "network",
                    description: Text(container.isRunning
                        ? "No programs in this project's Linux listen on a port."
                        : "Ports show here while Linux runs.")
                )
                .listRowBackground(Color.clear)
            }
            ForEach(groups) { group in
                Section(group.name ?? "Unknown Program") {
                    ForEach(group.entries, id: \.port.id) { entry in
                        PortRow(port: entry.port, addresses: entry.addresses, isShared: binding(for: entry.port))
                    }
                }
            }
            Section {
            } footer: {
                Text("A shared port opens in Safari and other apps on this device as 127.0.0.1 and the port. Programs started in the terminal or by the agent are shared automatically; turn on services that Linux starts itself, such as nginx.")
            }
        }
        .navigationTitle("Ports")
        .navigationBarTitleDisplayMode(.inline)
        .alert(alert?.title ?? "", isPresented: Binding(get: { alert != nil }, set: { if !$0 { alert = nil } }), presenting: alert) { alert in
            if let retry = alert.retry {
                Button(alert.retryTitle) { share(retry) }
            }
            Button(alert.retry == nil ? "OK" : "Cancel", role: .cancel) {}
        } message: { alert in
            Text(alert.message)
        }
        .onChange(of: ports.hasNewPorts && alert == nil, initial: true) { _, hasNewPorts in
            if hasNewPorts { showFailures(ports.markSeen()) }
        }
    }

    private func binding(for port: LinuxPort) -> Binding<Bool> {
        Binding {
            port.isShared
        } set: { enabled in
            if !enabled {
                if case .failed(let message) = ports.setForwarding(port.id, enabled: false) {
                    alert = PortAlert(title: "Couldn’t Stop Sharing", message: message)
                }
            } else if port.id.conflictsWithSystem {
                alert = PortAlert(
                    title: "May Conflict with iOS",
                    message: "iOS also uses this port. Sharing it may stop system features from working.",
                    retry: port.id,
                    retryTitle: "Share Anyway"
                )
            } else {
                share(port.id)
            }
        }
    }

    private func share(_ port: LinuxPort.ID) {
        if let problem = ports.setForwarding(port, enabled: true) {
            Task { showFailures([(port, problem)]) }
        }
    }

    private func showFailures(_ failures: [PortForwarding.Failure]) {
        guard let first = failures.first else { return }
        if failures.count == 1, first.problem == .addressInUse {
            alert = PortAlert(
                title: "Port in Use",
                message: "Another program on this device is using port \(first.port.number).",
                retry: first.port,
                retryTitle: "Try Again"
            )
            return
        }
        let messages = failures.map { "\($0.port): \($0.problem.message)" }
        alert = PortAlert(title: "Couldn’t Share Port", message: messages.joined(separator: "\n"))
    }

    private static func groups(_ ports: [LinuxPort]) -> [PortGroup] {
        var groups: [String?: [PortGroup.Entry]] = [:]
        for port in ports {
            var addresses: [String?: [String]] = [:]
            for listener in port.listeners where addresses[listener.name]?.contains(listener.address) != true {
                addresses[listener.name, default: []].append(listener.address)
            }
            for (name, addresses) in addresses {
                groups[name, default: []].append(PortGroup.Entry(port: port, addresses: addresses))
            }
        }
        return groups
            .map { PortGroup(name: $0.key, entries: $0.value.sorted { $0.port.id.number < $1.port.id.number }) }
            .sorted { lhs, rhs in
                switch (lhs.name, rhs.name) {
                case let (lhs?, rhs?): lhs.localizedStandardCompare(rhs) == .orderedAscending
                case (_?, nil): true
                default: false
                }
            }
    }
}

private struct PortAlert: Identifiable {
    let id = UUID()
    var title: String
    var message: String
    /// Shares this port when the user chooses `retryTitle`.
    var retry: LinuxPort.ID?
    var retryTitle = ""
}

private struct PortGroup: Identifiable {
    struct Entry {
        let port: LinuxPort
        let addresses: [String]
    }

    let name: String?
    let entries: [Entry]

    var id: String { name ?? "" }
}

private struct PortRow: View {
    let port: LinuxPort
    let addresses: [String]
    @Binding var isShared: Bool

    @Environment(\.openURL) private var openURL

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(verbatim: String(port.id.number))
                        .font(.body.monospacedDigit())
                    Text(verbatim: port.id.transport)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                Text(verbatim: addresses.joined(separator: ", "))
                    .font(.footnote.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            if port.isShared, !port.id.isUDP, let url = URL(string: "http://127.0.0.1:\(port.id.number)") {
                Button("Open", systemImage: "safari") { openURL(url) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Open 127.0.0.1:\(port.id.number) in Safari")
            }
            Toggle("Share Port \(port.id.number)", isOn: $isShared)
                .labelsHidden()
        }
    }
}

/// Opens a project's ports from the terminal bar, with a dot when a port wants attention.
struct LinuxPortsButton: View {
    let container: LinuxContainer

    @State private var isPresented = false

    var body: some View {
        Button {
            isPresented = true
        } label: {
            Image(systemName: "network")
                .overlay(alignment: .topTrailing) {
                    if container.ports.hasNewPorts {
                        Circle().fill(.red).frame(width: 7, height: 7).offset(x: 3, y: -2)
                    }
                }
        }
        .accessibilityLabel(container.ports.hasNewPorts ? "Ports, new ports" : "Ports")
        .font(.caption)
        .sheet(isPresented: $isPresented) {
            NavigationStack {
                LinuxPortsView(container: container)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { isPresented = false }
                        }
                    }
            }
        }
    }
}
