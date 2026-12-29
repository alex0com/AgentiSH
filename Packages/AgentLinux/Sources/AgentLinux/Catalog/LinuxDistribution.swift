// Adapted from Swipterm (https://github.com/swipt-automation/Swipterm, Setup/LinuxDistributionCatalog.swift and
// Setup/ContainerSoftware.swift), copyright (C) 2026 nekohasekai, GPLv3.

import Foundation

/// A Linux distribution a project's container can run.
public enum LinuxDistribution: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case alma
    case alpine
    case alt
    case amazon
    case aosc
    case arch
    case artix
    case azure
    case centos
    case chimera
    case debian
    case devuan
    case fedora
    case gentoo
    case kali
    case mageia
    case nixos
    case openMandriva
    case openSUSE
    case openWrt
    case oracle
    case parrot
    case rhel
    case rocky
    case slackware
    case sles
    case ubuntu
    case void

    /// The distribution new projects use.
    public static let `default` = LinuxDistribution.debian

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .alma: "AlmaLinux"
        case .alpine: "Alpine Linux"
        case .alt: "ALT Linux"
        case .amazon: "Amazon Linux"
        case .aosc: "AOSC OS"
        case .arch: "Arch Linux"
        case .artix: "Artix Linux"
        case .azure: "Azure Linux"
        case .centos: "CentOS Stream"
        case .chimera: "Chimera Linux"
        case .debian: "Debian"
        case .devuan: "Devuan"
        case .fedora: "Fedora"
        case .gentoo: "Gentoo"
        case .kali: "Kali Linux"
        case .mageia: "Mageia"
        case .nixos: "NixOS"
        case .openMandriva: "OpenMandriva"
        case .openSUSE: "openSUSE"
        case .openWrt: "OpenWrt"
        case .oracle: "Oracle Linux"
        case .parrot: "Parrot OS"
        case .rhel: "Red Hat Enterprise Linux"
        case .rocky: "Rocky Linux"
        case .slackware: "Slackware"
        case .sles: "SUSE Linux Enterprise"
        case .ubuntu: "Ubuntu"
        case .void: "Void Linux"
        }
    }

    /// Distributions in the order pickers show them: the common ones first, then by name.
    public static var pickerOrder: [LinuxDistribution] {
        let common: [LinuxDistribution] = [.debian, .ubuntu, .alpine, .fedora, .arch]
        return common + allCases.filter { !common.contains($0) }.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
    }

    /// The `ID` in the distribution's `/etc/os-release`.
    public var osReleaseID: String {
        switch self {
        case .alma: "almalinux"
        case .alt: "altlinux"
        case .amazon: "amzn"
        case .azure: "azurelinux"
        case .oracle: "ol"
        case .openMandriva: "openmandriva"
        case .openSUSE: "opensuse-tumbleweed"
        case .openWrt: "openwrt"
        default: rawValue
        }
    }

    /// Where the distribution's own kernel comes from, for the Distribution kernel.
    public var kernelSource: KernelSource {
        switch self {
        case .alma, .alpine, .arch, .azure, .centos, .debian, .devuan, .fedora, .kali, .openSUSE, .oracle, .parrot, .rocky,
             .ubuntu, .void:
            .host
        case .alt, .amazon, .aosc, .chimera, .gentoo, .mageia, .nixos, .openMandriva, .openWrt, .slackware:
            .container
        case .artix:
            .bundled
        case .rhel, .sles:
            .none
        }
    }

    /// Whether the setup script installs an init system when the image has none.
    var installsInit: Bool {
        switch self {
        case .alma, .alpine, .amazon, .arch, .azure, .centos, .debian, .devuan, .fedora, .kali, .mageia, .openMandriva,
             .openSUSE, .oracle, .parrot, .rhel, .rocky, .sles, .ubuntu:
            true
        case .alt, .aosc, .artix, .chimera, .gentoo, .nixos, .openWrt, .slackware, .void:
            false
        }
    }

    var simplestreamsOSKey: String? {
        switch self {
        case .alma: "almalinux"
        case .alpine: "alpine"
        case .alt: "alt"
        case .arch: "archlinux"
        case .centos: "centos"
        case .debian: "debian"
        case .devuan: "devuan"
        case .fedora: "fedora"
        case .gentoo: "gentoo"
        case .kali: "kali"
        case .openSUSE: "opensuse"
        case .oracle: "oracle"
        case .rocky: "rockylinux"
        case .ubuntu: "ubuntu"
        case .void: "voidlinux"
        case .amazon, .aosc, .artix, .azure, .chimera, .mageia, .nixos, .openMandriva, .openWrt, .parrot, .rhel,
             .slackware, .sles: nil
        }
    }

    var catalogSource: DistributionCatalog.Source {
        switch self {
        case .alma, .alpine, .alt, .arch, .centos, .debian, .devuan, .fedora, .gentoo, .kali, .openSUSE, .oracle, .rocky,
             .ubuntu, .void: .linuxContainers
        case .amazon: .amazon
        case .aosc: .aosc
        case .artix: .artix
        case .azure: .azure
        case .chimera: .chimera
        case .mageia: .mageia
        case .nixos: .nixos
        case .openMandriva: .openMandriva
        case .openWrt: .openWrt
        case .parrot: .parrot
        case .rhel: .rhel
        case .slackware: .slackware
        case .sles: .sles
        }
    }

    var simplestreamsVariants: [String] {
        switch self {
        case .gentoo: ["openrc", "systemd"]
        case .void: ["default", "musl"]
        default: ["default"]
        }
    }

    static func fromSimplestreamsOS(_ os: String) -> LinuxDistribution? {
        let normalized = os.lowercased()
        return allCases.first { $0.simplestreamsOSKey == normalized }
    }

    var imageServerURL: URL {
        switch self {
        case .amazon: URL(string: "https://cdn.amazonlinux.com/al2023/os-images")!
        case .aosc: URL(string: "https://releases.aosc.io")!
        case .artix: URL(string: "https://armtix.artixlinux.org")!
        case .chimera: URL(string: "https://repo.chimera-linux.org")!
        case .mageia: URL(string: "https://raw.githubusercontent.com")!
        case .nixos: URL(string: "https://hydra.nixos.org")!
        case .openWrt: URL(string: "https://downloads.openwrt.org")!
        case .slackware: URL(string: "https://slackware.uk/slackwarearm/slackwarearm-devtools/minirootfs/roots")!
        default: DistributionCatalog.simplestreamsServerURL
        }
    }

    var unsupportedReleases: Set<String> {
        switch self {
        case .alma, .oracle, .rocky: ["8"]
        default: []
        }
    }
}

/// Where a distribution's own kernel comes from.
public enum KernelSource: String, Sendable {
    /// The app downloads the kernel packages from the distribution's repositories (`KernelBootstrap`).
    case host
    /// The setup script installs the kernel with the distribution's package manager.
    case container
    /// The image already has a kernel.
    case bundled
    /// No kernel is available: only the Built-in kernel works.
    case none
}
