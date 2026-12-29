import Foundation

/// The Linux the agent's commands run in, as the prompt and the package tools describe it.
public struct LinuxSystem: Sendable, Hashable {
    /// For example "Debian GNU/Linux 13 (trixie)".
    public var name: String
    public var packageManager: PackageManager
    /// For example "built-in kernel".
    public var kernel: String
    /// musl libc (Alpine, Chimera, Void musl): programs built for glibc don't run.
    public var usesMusl: Bool

    public init(name: String, packageManager: PackageManager, kernel: String, usesMusl: Bool = false) {
        self.name = name
        self.packageManager = packageManager
        self.kernel = kernel
        self.usesMusl = usesMusl
    }

    /// From `/etc/os-release`'s `ID` and `ID_LIKE`.
    public init(name: String, osReleaseID: String, idLike: [String] = [], kernel: String) {
        let manager = PackageManager(osReleaseID: osReleaseID, idLike: idLike)
        self.init(name: name, packageManager: manager, kernel: kernel, usesMusl: ["alpine", "chimera"].contains(osReleaseID))
    }
}

/// A distribution's package manager: the commands install_package runs.
public enum PackageManager: String, Sendable, Hashable, CaseIterable {
    case apk, apt, dnf, tdnf, zypper, pacman, xbps, emerge, nix, slackpkg
    case unknown

    public init(osReleaseID id: String, idLike: [String] = []) {
        for candidate in [id] + idLike {
            if let manager = Self.byID[candidate] {
                self = manager
                return
            }
        }
        self = .unknown
    }

    private static let byID: [String: PackageManager] = [
        "alpine": .apk, "chimera": .apk, "openwrt": .apk,
        "debian": .apt, "ubuntu": .apt, "kali": .apt, "parrot": .apt, "devuan": .apt, "aosc": .apt, "altlinux": .apt,
        "fedora": .dnf, "rhel": .dnf, "centos": .dnf, "almalinux": .dnf, "rocky": .dnf, "ol": .dnf, "amzn": .dnf,
        "mageia": .dnf, "openmandriva": .dnf,
        "azurelinux": .tdnf, "mariner": .tdnf,
        "opensuse-leap": .zypper, "opensuse-tumbleweed": .zypper, "sles": .zypper, "suse": .zypper, "opensuse": .zypper,
        "arch": .pacman, "archarm": .pacman, "artix": .pacman,
        "void": .xbps,
        "gentoo": .emerge,
        "nixos": .nix,
        "slackware": .slackpkg,
    ]

    /// The commands that are this manager (others are refused with a pointer to install_package).
    var commandNames: Set<String> {
        switch self {
        case .apk: ["apk"]
        case .apt: ["apt", "apt-get", "apt-cache", "dpkg", "aptitude"]
        case .dnf: ["dnf", "yum", "rpm", "microdnf"]
        case .tdnf: ["tdnf", "dnf", "yum", "rpm"]
        case .zypper: ["zypper", "rpm"]
        case .pacman: ["pacman"]
        case .xbps: ["xbps-install", "xbps-query", "xbps-remove"]
        case .emerge: ["emerge"]
        case .nix: ["nix", "nix-env", "nix-shell"]
        case .slackpkg: ["slackpkg", "installpkg"]
        case .unknown: []
        }
    }

    /// Package managers of any system, for refusing the ones that don't exist here.
    static let allCommandNames: Set<String> = Set(allCases.flatMap(\.commandNames)).union(["brew", "port", "snap", "flatpak"])

    /// Refreshes the package index before the first install in a session, if the manager needs it.
    var updateCommand: String? {
        switch self {
        case .apk: "apk update"
        case .apt: "apt-get update"
        case .zypper: "zypper --non-interactive refresh"
        case .pacman: "pacman -Sy --noconfirm"
        case .xbps: "xbps-install -S"
        case .slackpkg: "slackpkg -batch=on -default_answer=y update"
        case .dnf, .tdnf, .emerge, .nix, .unknown: nil
        }
    }

    /// Installs the (already quoted) packages.
    func installCommand(_ quotedPackages: String) -> String? {
        switch self {
        case .apk: "apk add --no-progress \(quotedPackages)"
        case .apt: "DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \(quotedPackages)"
        case .dnf: "dnf -y --setopt=install_weak_deps=False install \(quotedPackages)"
        case .tdnf: "tdnf -y install \(quotedPackages)"
        case .zypper: "zypper --non-interactive install --no-recommends \(quotedPackages)"
        case .pacman: "pacman -S --needed --noconfirm \(quotedPackages)"
        case .xbps: "xbps-install -y \(quotedPackages)"
        case .emerge: "emerge --ask=n --getbinpkg --usepkg --noreplace \(quotedPackages)"
        case .nix: "nix profile install " + quotedPackages.split(separator: " ").map { "nixpkgs#" + $0.trimmingCharacters(in: CharacterSet(charactersIn: "'")) }.joined(separator: " ")
        case .slackpkg: "slackpkg -batch=on -default_answer=y install \(quotedPackages)"
        case .unknown: nil
        }
    }

    /// Lists up to 8 package names matching `query` (quoted), one per line.
    func searchCommand(_ quotedQuery: String) -> String? {
        switch self {
        case .apk: "apk search -q \(quotedQuery) | head -n 8"
        case .apt: "apt-cache search --names-only \(quotedQuery) | cut -d ' ' -f 1 | head -n 8"
        case .dnf: "dnf -q repoquery --qf '%{name}\\n' \(quotedQuery) 2>/dev/null | sort -u | head -n 8"
        case .pacman: "pacman -Ssq \(quotedQuery) | head -n 8"
        case .tdnf, .zypper, .xbps, .emerge, .nix, .slackpkg, .unknown: nil
        }
    }

    /// Package names the manager reported as unknown, from an install's output.
    func unknownPackages(in output: String) -> [String] {
        output.split(separator: "\n").compactMap { rawLine -> String? in
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            func after(_ marker: String) -> String? {
                guard let range = line.range(of: marker) else { return nil }
                let rest = line[range.upperBound...].trimmingCharacters(in: CharacterSet(charactersIn: " '\"`.:"))
                return rest.split(separator: " ").first.map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: "'\"`.:")) }
            }
            switch self {
            case .apk:
                guard line.contains("(no such package)") else { return nil }
                return line.components(separatedBy: " ").first
            case .apt: return after("Unable to locate package")
            case .dnf, .tdnf: return after("No match for argument:")
            case .zypper: return after("No provider of")
            case .pacman: return after("target not found:")
            case .xbps:
                guard line.contains("not found in repository pool") else { return nil }
                return after("Package")
            default: return nil
            }
        }
    }

    /// For the prompt and tool descriptions.
    public var displayName: String {
        switch self {
        case .apk: "apk"
        case .apt: "apt"
        case .dnf: "dnf"
        case .tdnf: "tdnf"
        case .zypper: "zypper"
        case .pacman: "pacman"
        case .xbps: "xbps"
        case .emerge: "Portage (emerge)"
        case .nix: "Nix"
        case .slackpkg: "slackpkg"
        case .unknown: "the system's package manager"
        }
    }

    /// Common packages under this manager's names, for the prompt.
    var examples: String {
        switch self {
        case .apk: "python3, py3-pip, build-base (gcc, make), nodejs, npm, git, curl"
        case .apt: "python3, python3-pip, python3-venv, build-essential (gcc, make), nodejs, npm, git, curl"
        case .dnf, .tdnf: "python3, python3-pip, gcc, gcc-c++, make, nodejs, npm, git, curl"
        case .zypper: "python3, python3-pip, gcc, gcc-c++, make, nodejs, npm, git, curl"
        case .pacman: "python, python-pip, base-devel (gcc, make), nodejs, npm, git, curl"
        case .xbps: "python3, python3-pip, base-devel, nodejs, git, curl"
        case .emerge: "dev-lang/python, dev-vcs/git, net-misc/curl"
        case .nix: "python3, nodejs, git, curl"
        case .slackpkg: "python3, git, curl"
        case .unknown: "python3, git, curl"
        }
    }
}
