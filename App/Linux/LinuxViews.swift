import AgentCore
import AgentLinux
import SwiftUI

extension LinuxEnvironment {
    var distributionValue: LinuxDistribution { LinuxDistribution(rawValue: distribution) ?? .default }

    /// For example "Debian 13 (Trixie) · Built-in kernel".
    @MainActor
    func summary(catalog: DistributionCatalog) -> String {
        let release = catalog.release(for: distributionValue, key: release)?.title ?? release
        let name = [distributionValue.displayName, release].compactMap { $0 }.joined(separator: " ")
        return "\(name) · \(kernel.label) kernel"
    }
}

extension LinuxEnvironment.Kernel {
    var label: String {
        switch self {
        case .builtIn: "Built-in"
        case .distribution: "Distribution"
        case .release(let release): release
        }
    }
}

/// Picks a distribution, its release and the kernel.
struct LinuxEnvironmentForm: View {
    @Binding var environment: LinuxEnvironment
    @Environment(AppModel.self) private var app

    private var catalog: DistributionCatalog { app.linux.catalog }
    private var distribution: LinuxDistribution { environment.distributionValue }

    var body: some View {
        Form {
            Section {
                Picker("Distribution", selection: Binding(
                    get: { distribution },
                    set: { value in
                        environment.distribution = value.rawValue
                        environment.release = nil
                        if value.kernelSource == .none { environment.kernel = .builtIn }
                    }
                )) {
                    ForEach(LinuxDistribution.pickerOrder) { distribution in
                        Text(distribution.displayName).tag(distribution)
                    }
                }
                .pickerStyle(.navigationLink)
                releaseRow
            } footer: {
                Text("Each project has a Linux of its own. Setup downloads the distribution once, when the project is created.")
            }
            Section {
                Picker("Kernel", selection: $environment.kernel) {
                    Text("Built-in").tag(LinuxEnvironment.Kernel.builtIn)
                    if distribution.kernelSource != .none {
                        Text("Distribution").tag(LinuxEnvironment.Kernel.distribution)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } header: {
                Text("Kernel")
            } footer: {
                Text(environment.kernel == .builtIn
                     ? "The kernel built into the app runs as native code; only programs are emulated. Fastest."
                     : "\(distribution.displayName)'s own kernel, emulated together with its programs. Slower, but the real kernel and its modules. Setup downloads it.")
            }
        }
        .navigationTitle("Linux")
        .task(id: distribution) { await catalog.loadIfNeeded(for: distribution) }
    }

    @ViewBuilder
    private var releaseRow: some View {
        switch catalog.loadState(for: distribution) {
        case .loading:
            LabeledContent("Release") { ProgressView() }
        case .failed(let message):
            VStack(alignment: .leading, spacing: 6) {
                Text("Couldn't load the releases.").foregroundStyle(.secondary)
                Text(message).font(.caption).foregroundStyle(.secondary).lineLimit(4)
                Button("Try Again") { Task { await catalog.loadIfNeeded(for: distribution) } }
            }
        case .loaded:
            let releases = catalog.releases(for: distribution)
            Picker("Release", selection: $environment.release) {
                Text("Recommended (\(catalog.defaultRelease(for: distribution)?.title ?? "latest"))").tag(String?.none)
                ForEach(releases) { release in
                    Text(release.title).tag(String?.some(release.releaseKey))
                }
            }
        }
    }
}

/// A row that opens `LinuxEnvironmentForm`, for New Project and Settings.
struct LinuxEnvironmentRow: View {
    let title: String
    @Binding var environment: LinuxEnvironment
    @Environment(AppModel.self) private var app

    var body: some View {
        NavigationLink {
            LinuxEnvironmentForm(environment: $environment)
        } label: {
            LabeledContent(title) {
                Text(environment.summary(catalog: app.linux.catalog))
                    .multilineTextAlignment(.trailing)
            }
        }
        .task { await app.linux.catalog.loadIfNeeded(for: environment.distributionValue) }
    }
}

extension LinuxContainer.State {
    /// One line for the container's state.
    var label: String {
        switch self {
        case .notInstalled: "Not set up yet"
        case .installing(let progress):
            if let fraction = progress.fraction { "\(progress.step) (\(Int(fraction * 100))%)…" } else { "\(progress.step)…" }
        case .stopped: "Stopped"
        case .booting: "Starting…"
        case .running: "Running"
        case .failed(let failure): failure.duringSetup ? "Setup failed" : "Couldn't start"
        }
    }

    var isWorking: Bool {
        switch self {
        case .installing, .booting: true
        default: false
        }
    }
}

/// A container's name and state, with progress while it sets up or starts.
struct LinuxStatusRow: View {
    let container: LinuxContainer
    var title: String?

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "terminal")
                .foregroundStyle(color)
            VStack(alignment: .leading, spacing: 2) {
                Text(title ?? container.displayName)
                    .lineLimit(1)
                Text(title == nil ? container.state.label : "\(container.displayName) · \(container.state.label)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer()
            if case .installing(let progress) = container.state, let fraction = progress.fraction {
                ProgressView(value: fraction).frame(width: 60)
            } else if container.state.isWorking {
                ProgressView()
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var color: Color {
        switch container.state {
        case .running: .green
        case .failed: .red
        default: .secondary
        }
    }
}

/// Shown in a task while the project's Linux sets up, or when it failed: progress, or the error
/// with Retry and the other kernel.
struct LinuxSetupCard: View {
    let container: LinuxContainer
    let openTerminal: () -> Void

    var body: some View {
        switch container.state {
        case .installing, .booting, .notInstalled:
            card {
                LinuxStatusRow(container: container, title: "Setting up Linux")
                Button("Show Output", systemImage: "terminal", action: openTerminal)
                    .font(.footnote)
            }
        case .failed(let failure):
            card {
                Label(failure.duringSetup ? "Linux setup failed" : "Linux didn't start", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                    .font(.subheadline.weight(.semibold))
                Text(failure.message)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(8)
                    .textSelection(.enabled)
                HStack {
                    Button("Retry", systemImage: "arrow.clockwise") { container.retry() }
                    if let kernel = failure.alternativeKernel {
                        Button("Use \(kernel.label) Kernel") { container.retry(kernel: kernel) }
                    }
                }
                .font(.footnote)
                .buttonStyle(.bordered)
            }
        case .stopped, .running:
            EmptyView()
        }
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8, content: content)
            .padding(12)
            .frame(maxWidth: 520, alignment: .leading)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

/// The Inspector's Linux section: what runs, the kernel, disk use and resets.
struct LinuxInspectorSection: View {
    let container: LinuxContainer
    let openTerminal: () -> Void

    @Environment(AppModel.self) private var app
    @State private var diskUsage: Int64?
    @State private var confirmingReset = false
    @State private var changingDistribution = false
    @State private var newEnvironment = LinuxEnvironment()
    @State private var kernelMessage: String?

    var body: some View {
        Section {
            LinuxStatusRow(container: container)
            Picker("Kernel", selection: Binding(
                get: { container.environment.kernel == .builtIn ? LinuxEnvironment.Kernel.builtIn : .distribution },
                set: { kernel in
                    guard container.canUse(kernel) else {
                        kernelMessage = "This Linux has no \(container.distribution.displayName) kernel. Reset it with the Distribution kernel to install one."
                        return
                    }
                    Task { await container.setKernel(kernel) }
                }
            )) {
                Text("Built-in").tag(LinuxEnvironment.Kernel.builtIn)
                if container.distribution.kernelSource != .none {
                    Text("Distribution").tag(LinuxEnvironment.Kernel.distribution)
                }
            }
            if let diskUsage {
                LabeledContent("Disk Used", value: ByteCountFormatter.string(fromByteCount: diskUsage, countStyle: .file))
            }
            if container.isRunning {
                Button("Stop Linux", systemImage: "stop.circle") { Task { await container.stop() } }
            } else if case .stopped = container.state {
                Button("Start Linux", systemImage: "play.circle") { container.start() }
            }
            NavigationLink {
                LinuxPortsView(container: container)
            } label: {
                Label("Ports", systemImage: "network")
            }
            .badge(container.ports.hasNewPorts ? Text("New") : nil)
            Button("Show Linux Output", systemImage: "terminal", action: openTerminal)
            Button("Change Distribution…", systemImage: "shippingbox") {
                newEnvironment = container.environment
                changingDistribution = true
            }
            Button("Reset Linux…", systemImage: "arrow.counterclockwise", role: .destructive) { confirmingReset = true }
        } header: {
            Text("Linux")
        } footer: {
            Text("Packages and files outside /projects stay in this project's Linux. Resetting deletes them and sets it up again; the project folder is kept.")
        }
        .task(id: container.state) { diskUsage = await container.diskUsage() }
        .confirmationDialog("Reset Linux?", isPresented: $confirmingReset, titleVisibility: .visible) {
            Button("Reset Linux", role: .destructive) { Task { await container.reset() } }
            if container.environment.kernel == .builtIn, container.distribution.kernelSource != .none {
                Button("Reset with Distribution Kernel", role: .destructive) {
                    var environment = container.environment
                    environment.kernel = .distribution
                    Task { await container.reset(to: environment) }
                }
            }
        } message: {
            Text("Installed packages and files outside the project folder are deleted. The project folder and its files stay.")
        }
        .alert("Kernel", isPresented: Binding(get: { kernelMessage != nil }, set: { if !$0 { kernelMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(kernelMessage ?? "")
        }
        .sheet(isPresented: $changingDistribution) {
            NavigationStack {
                LinuxEnvironmentForm(environment: $newEnvironment)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel") { changingDistribution = false }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Set Up") {
                                changingDistribution = false
                                let environment = newEnvironment
                                Task { await container.reset(to: environment) }
                            }
                        }
                    }
            }
        }
    }
}
