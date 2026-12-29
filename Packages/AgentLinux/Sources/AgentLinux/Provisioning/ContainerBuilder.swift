// Adapted from Swipterm (https://github.com/swipt-automation/Swipterm, Shared/LinuxContainerCreation.swift and
// Shared/ContainerCreation.swift), copyright (C) 2026 nekohasekai, GPLv3.

import AgentCore
import Foundation
import SwiptermKernel
import SwiptermKit

/// Sets a container up: downloads the release, writes its root image (with the distribution's kernel when
/// the project uses it), then runs `SetupScript` inside it. A setup that stopped continues where it was:
/// the download is kept until setup finishes, and the script skips the stages it finished.
@MainActor
struct ContainerBuilder {
    let container: LinuxContainer

    /// Software to install with the distribution's packages.
    var tools = SetupScript.defaultTools

    private var console: ConsoleLog { container.console }

    func build() async throws {
        let usesDistributionKernel = container.environment.kernel != .builtIn
        if container.installation == nil || !LinuxRootImage.isInstalled(at: container.rootURL) {
            try await writeRoot(usesDistributionKernel: usesDistributionKernel)
        }
        try await runSetup(usesDistributionKernel: usesDistributionKernel)
        guard var installation = container.installation else { throw CancellationError() }
        installation.setupCompleted = true
        if let release = try? OSRelease.read({ try LinuxRootImage.contents(of: $0, at: container.rootURL) }) {
            installation.osRelease = release
        }
        try container.saveInstallation(installation)
        try? FileManager.default.removeItem(at: container.downloadsURL)
    }

    // MARK: Root image

    /// A root filesystem archive to set up from instead of the catalog, for tests without the network.
    static var localArchive: URL? {
        guard let path = ProcessInfo.processInfo.environment["LOCALAGENT_LINUX_ARCHIVE"], FileManager.default.fileExists(atPath: path) else {
            return nil
        }
        return URL(fileURLWithPath: path)
    }

    private func writeRoot(usesDistributionKernel: Bool) async throws {
        guard let distribution = LinuxDistribution(rawValue: container.environment.distribution) else {
            throw LinuxSetupError("Unknown Linux distribution: \(container.environment.distribution)")
        }
        try FileManager.default.createDirectory(at: container.downloadsURL, withIntermediateDirectories: true)
        let release: LinuxReleaseImage
        let content: RootContent
        if let archive = Self.localArchive {
            release = LinuxReleaseImage(
                id: "local", distribution: distribution, releaseKey: "local", displayTitle: archive.lastPathComponent,
                buildSerial: "local", payload: .archive(archive), sortRank: 0, isRecommended: true
            )
            content = .archive(archive)
        } else {
            container.setProgress("Finding \(distribution.displayName)")
            let catalog = container.manager?.catalog ?? DistributionCatalog()
            await catalog.loadIfNeeded(for: distribution)
            if case .failed(let message) = catalog.loadState(for: distribution) {
                throw LinuxSetupError("Couldn't load the releases of \(distribution.displayName):\n\(message)")
            }
            guard let found = catalog.release(for: distribution, key: container.environment.release) else {
                throw LinuxSetupError("\(distribution.displayName) has no release for 64-bit ARM.")
            }
            release = found
            content = try await fetchContent(release)
        }
        try Task.checkCancellation()
        console.appendStep("Extracting")
        container.setProgress("Extracting", fraction: 0)
        try? FileManager.default.removeItem(at: container.rootURL)
        let builder = try LinuxRootImageBuilder(root: container.rootURL)
        let progress = progressHandler("Extracting")
        switch content {
        case .archive(let url):
            if try Self.isImageArchive(url) {
                _ = try await builder.addImageArchive(at: url, progress: progress)
            } else {
                try await builder.add(.archive(at: url), progress: progress)
            }
        case .layers(let layers):
            try await builder.addLayers(layers, progress: progress)
        }
        try Task.checkCancellation()

        try builder.prepareContainerTemplate()
        let osRelease = try OSRelease.read(builder.contents(of:))
        let found = osRelease?.distribution
        try found?.prepareRoot(builder, hostname: container.hostname)
        guard try found?.installsInit == true || Self.hasSystemInit(read: builder.contents(of:)) else {
            throw LinuxSetupError("This image has no init system, so it can't run as a container.")
        }
        var hasDistributionKernel = try Self.hasKernel(in: builder)
        if usesDistributionKernel, !hasDistributionKernel {
            switch found?.kernelSource ?? KernelSource.none {
            case .host:
                try await installKernel(found!, release: osRelease!, into: builder)
                hasDistributionKernel = true
            case .container:
                // The setup script installs it with the distribution's package manager.
                hasDistributionKernel = true
            case .bundled, .none:
                throw LinuxSetupError("\(distribution.displayName) has no kernel for this release. Use the Built-in kernel.")
            }
        }
        console.appendStep("Writing Disk")
        container.setProgress("Writing Disk")
        try await builder.finish()
        try container.saveInstallation(LinuxContainer.Installation(
            distribution: found ?? distribution,
            releaseKey: release.releaseKey,
            releaseTitle: release.title,
            buildSerial: release.buildSerial,
            osRelease: osRelease,
            hasDistributionKernel: hasDistributionKernel,
            setupCompleted: false,
            installedAt: Date()
        ))
    }

    private enum RootContent {
        case archive(URL)
        case layers([LinuxRootLayer])
    }

    private func fetchContent(_ release: LinuxReleaseImage) async throws -> RootContent {
        switch release.payload {
        case .archive(let url):
            let destination = container.downloadsURL.appendingPathComponent("rootfs-" + release.buildSerial.replacingOccurrences(of: "/", with: "-") + Self.archiveExtension(of: url.lastPathComponent))
            if !FileManager.default.fileExists(atPath: destination.path) {
                console.appendStep("Downloading \(release.distribution.displayName) \(release.title)")
                try await download(url, to: destination, name: url.host ?? url.lastPathComponent)
            }
            return .archive(destination)
        case .image(let reference):
            return .layers(try await pullImage(reference))
        }
    }

    private func download(_ url: URL, to destination: URL, name: String) async throws {
        let partial = destination.appendingPathExtension("partial")
        try? FileManager.default.removeItem(at: partial)
        container.setProgress("Downloading", fraction: 0)
        try await HTTPClient.download(from: url, to: partial, progress: downloadProgressHandler()).requireSuccess()
        try FileManager.default.moveItem(at: partial, to: destination)
    }

    private func pullImage(_ reference: OCIReference) async throws -> [LinuxRootLayer] {
        console.appendStep("Downloading \(reference)")
        container.setProgress("Downloading", fraction: 0)
        let client = OCIRegistryClient()
        let imageFile = container.downloadsURL.appendingPathComponent("image.json")
        let image: OCIImage
        if let data = try? Data(contentsOf: imageFile), let saved = try? JSONDecoder().decode(OCIImage.self, from: data) {
            image = saved
        } else {
            image = try await client.resolve(reference)
            try JSONEncoder().encode(image).write(to: imageFile, options: .atomic)
        }
        let layerDirectory = container.downloadsURL.appendingPathComponent("layers", isDirectory: true)
        try FileManager.default.createDirectory(at: layerDirectory, withIntermediateDirectories: true)
        let layers = image.layers.map { layer in
            (descriptor: layer, file: layerDirectory.appendingPathComponent(layer.digest.replacingOccurrences(of: ":", with: "-")))
        }
        let total = max(image.layers.reduce(0) { $0 + $1.size }, 1)
        var completed = layers.filter { FileManager.default.fileExists(atPath: $0.file.path) }.reduce(0) { $0 + $1.descriptor.size }
        for layer in layers where !FileManager.default.fileExists(atPath: layer.file.path) {
            let base = completed
            let report = progressHandler("Downloading")
            try await client.download(layer.descriptor, of: reference, to: layer.file) { bytesWritten, _ in
                report(Double(base + bytesWritten) / Double(total))
            }
            completed += layer.descriptor.size
        }
        return layers.map { LinuxRootLayer(url: $0.file, size: $0.descriptor.size) }
    }

    private func installKernel(_ distribution: LinuxDistribution, release: OSRelease, into builder: LinuxRootImageBuilder) async throws {
        console.appendStep("Installing Kernel")
        container.setProgress("Installing Kernel")
        let packageDirectory = container.downloadsURL.appendingPathComponent("kernel", isDirectory: true)
        let indexDirectory = container.downloadsURL.appendingPathComponent("kernel-index", isDirectory: true)
        try FileManager.default.createDirectory(at: indexDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: packageDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: indexDirectory) }
        let bootstrap = KernelBootstrap(distribution: distribution, release: release)
        let report = downloadProgressHandler()
        let packages = try await bootstrap.packages(in: builder) { url in
            let destination = indexDirectory.appendingPathComponent("\(UUID().uuidString)-\(url.lastPathComponent)")
            try await HTTPClient.download(from: url, to: destination, progress: report).requireSuccess()
            return destination
        }
        var installed: [KernelBootstrap.Installed] = []
        for package in packages {
            let file = packageDirectory.appendingPathComponent(package.url.lastPathComponent)
            if !FileManager.default.fileExists(atPath: file.path) {
                try await download(package.url, to: file, name: package.url.lastPathComponent)
            }
            console.append(Data("\(package.name)\r\n".utf8))
            let contents = try await builder.addPackage(at: file, progress: progressHandler("Installing Kernel"))
            installed.append(KernelBootstrap.Installed(package: package, file: file, contents: contents))
        }
        try await bootstrap.register(installed, in: builder)
    }

    // MARK: Setup script

    private func runSetup(usesDistributionKernel: Bool) async throws {
        guard let manager = container.manager else { throw CancellationError() }
        try await manager.claimMachine(for: container)
        console.appendStep("Starting Linux")
        container.setProgress("Starting Linux")
        let root = container.rootURL
        let (release, interpreter) = try await Task.detached {
            let read = { (path: String) in try LinuxRootImage.contents(of: path, at: root) }
            let release = try OSRelease.read(read)
            return try (release, SetupScript.interpreter(for: release, read: read))
        }.value
        let configuration = LinuxRuntime.Configuration(root: root, initMode: .managed, kernel: .native(.swipterm), hostname: container.hostname)
        let progress = downloadProgressHandler()
        let runtime = try await LinuxRuntime.boot(configuration) { runtime in
            try await FetchCommand.register(on: runtime, progress: { _, written, total in progress(written, total) })
        }
        do {
            try await runtime.waitReady(timeout: 300)
            let terminal = try await runtime.makeTerminal(size: TerminalSize(columns: 100, rows: 30))
            defer { terminal.close() }
            let process = try await runtime.spawn(SetupScript.configuration(
                terminal: terminal,
                release: release,
                interpreter: interpreter,
                usesDistributionKernel: usesDistributionKernel,
                tools: tools
            ))
            let output = Task { @MainActor in
                for await chunk in terminal.output {
                    console.append(chunk)
                    if let step = Self.lastStep(in: chunk) {
                        container.setProgress(step)
                    }
                }
            }
            let termination = await withTaskCancellationHandler {
                await process.termination
            } onCancel: {
                try? process.send(.kill)
            }
            terminal.close()
            await output.value
            try Task.checkCancellation()
            switch termination {
            case .exited(0):
                break
            case .exited(let code):
                throw LinuxSetupError("Setup failed (exit status \(code)).")
            case .signaled(let signal):
                throw LinuxSetupError("Setup was stopped (signal \(signal.rawValue)).")
            }
        } catch {
            await Task.detached { runtime.shutdown() }.value
            throw error
        }
        await Task.detached { runtime.shutdown() }.value
    }

    /// The title of the last `==> Title` line the script printed in `chunk`.
    nonisolated static func lastStep(in chunk: Data) -> String? {
        let text = String(decoding: chunk, as: UTF8.self)
        guard let range = text.range(of: "==> ", options: .backwards) else { return nil }
        let title = text[range.upperBound...].prefix { $0 != "\u{1B}" && $0 != "\n" && $0 != "\r" }
        return title.isEmpty ? nil : String(title)
    }

    // MARK: Progress

    private func progressHandler(_ step: String) -> @Sendable (Double) -> Void {
        let container = container
        return { fraction in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { container.setProgress(step, fraction: min(max(fraction, 0), 1)) }
            }
        }
    }

    private func downloadProgressHandler() -> @Sendable (Int64, Int64?) -> Void {
        let container = container
        return { written, total in
            let fraction = total.map { $0 > 0 ? Double(written) / Double($0) : 0 }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { container.setProgress("Downloading", fraction: fraction) }
            }
        }
    }

    // MARK: Inspection

    private nonisolated static let archiveSuffixes = [".tar.xz", ".tar.zst", ".tar.gz", ".tar.bz2", ".tgz", ".txz", ".tzst", ".tbz2", ".tar"]

    nonisolated static func archiveExtension(of name: String) -> String {
        let lower = name.lowercased()
        return archiveSuffixes.first { lower.hasSuffix($0) } ?? ".tar"
    }

    /// Whether an archive is a `docker save` or OCI layout archive rather than a root filesystem.
    nonisolated static func isImageArchive(_ archive: URL) throws -> Bool {
        let reader = try LinuxArchiveReader(contentsOf: archive)
        while let entry = try reader.next() {
            let components = entry.name.split(separator: "/").filter { $0 != "." }
            guard let first = components.first else { continue }
            if components.count == 1, entry.type != .directory, ["oci-layout", "index.json", "manifest.json"].contains(first) {
                return true
            }
            if ["bin", "etc", "sbin", "usr", "var"].contains(first) {
                return false
            }
        }
        return false
    }

    nonisolated static func hasSystemInit(read: (String) throws -> Data?) throws -> Bool {
        guard let initBinary = try read("/sbin/init") else { return false }
        for path in ["/bin/busybox", "/usr/bin/busybox"] {
            if try read(path) == initBinary {
                return try read("/sbin/openrc") != nil || read("/usr/bin/openrc") != nil
            }
        }
        return true
    }

    nonisolated static func hasKernel(in builder: LinuxRootImageBuilder) throws -> Bool {
        func moduleEntries(_ path: String) throws -> [String]? {
            do {
                return try builder.contentsOfDirectory(at: path)
            } catch let error as LinuxError where error.rawValue == ENOTDIR {
                return nil
            }
        }

        let system = "/nix/var/nix/profiles/system"
        if try builder.contentsOfDirectory(at: system)?.contains("kernel") == true {
            let base = system + "/kernel-modules/lib/modules"
            for release in try builder.contentsOfDirectory(at: base) ?? [] {
                if try moduleEntries(base + "/" + release)?.contains("modules.dep") == true {
                    return true
                }
            }
        }
        var directories: [String: Set<String>] = [:]
        for base in ["/lib/modules", "/usr/lib/modules"] {
            for release in try builder.contentsOfDirectory(at: base) ?? [] where directories[release] == nil {
                guard let entries = try moduleEntries(base + "/" + release) else { continue }
                if entries.contains(where: { name in
                    name == "modules.dep" || name == "modules.builtin" || [".ko", ".ko.gz", ".ko.xz", ".ko.zst"].contains { name.hasSuffix($0) }
                }) {
                    directories[release] = Set(entries)
                }
            }
        }
        let boot = try Set(builder.contentsOfDirectory(at: "/boot") ?? [])
        let single = directories.count == 1
        for (release, entries) in directories {
            if entries.contains("vmlinuz") || entries.contains("Image") {
                return true
            }
            var images = ["vmlinuz-\(release)", "vmlinux-\(release)", "Image-\(release)", "kernel-\(release)"]
            if let dash = release.lastIndex(of: "-"), release.index(after: dash) != release.endIndex {
                let suffix = release[release.index(after: dash)...]
                images += ["vmlinuz-\(suffix)", "Image-\(suffix)-\(release[..<dash])"]
                if single {
                    images.append("Image-\(suffix)")
                }
            }
            if single {
                images += ["Image.gz", "Image"]
            }
            if !boot.isDisjoint(with: images) {
                return true
            }
        }
        return false
    }
}
