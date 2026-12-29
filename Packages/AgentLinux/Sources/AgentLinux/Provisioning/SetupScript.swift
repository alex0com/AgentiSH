// Adapted from Swipterm (https://github.com/swipt-automation/Swipterm, Provisioning/ContainerProvisioner.swift),
// copyright (C) 2026 nekohasekai, GPLv3. Trimmed to what Local Agent Shell sets up: root only, no SSH, Docker, shells or
// coding agents.

import Foundation
import SwiptermKit

/// The script that finishes a new container from inside it: the kernel's packages, an init system, the
/// software the agent starts with, the root account and a cleanup. It runs once, in a temporary runtime, and
/// can be run again after a failure: finished stages are recorded in the guest and skipped.
enum SetupScript {
    /// Software installed with the distribution's packages at setup.
    enum Tool: String, CaseIterable, Sendable {
        case buildEssentials = "build-essentials"
        case git
        case gnupg
        case python
    }

    /// What new containers start with: enough for the agent to work on code without a first install.
    static let defaultTools: [Tool] = [.git, .python]

    static let path = "/run/wrappers/bin:/run/current-system/sw/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/run/host-bin"

    /// The shell that runs the script: `/bin/sh`, or NixOS's own from `/sbin/init`.
    static func interpreter(for release: OSRelease?, read: (String) throws -> Data?) throws -> String {
        guard release?.distribution == .nixos, let initScript = try read("/sbin/init") else {
            return "/bin/sh"
        }
        let shebang = String(decoding: initScript.prefix { $0 != UInt8(ascii: "\n") }, as: UTF8.self)
        return shebang.dropFirst(2).split(separator: " ").first.map(String.init) ?? "/bin/sh"
    }

    static func configuration(
        terminal: LinuxTerminal,
        release: OSRelease?,
        interpreter: String,
        usesDistributionKernel: Bool,
        tools: [Tool]
    ) -> LinuxProcess.Configuration {
        let distribution = release?.distribution
        var environment = [
            "PATH": path,
            "HOME": "/root",
            "TERM": "xterm-256color",
            "COLORTERM": "truecolor",
            "LANG": "C.UTF-8",
            "DEBIAN_FRONTEND": "noninteractive",
            "LOCALAGENT_DISTRIBUTION": distribution?.rawValue ?? "",
            "LOCALAGENT_VERSION_ID": release?.versionID ?? "",
            "LOCALAGENT_KERNEL_STAGING": KernelBootstrap.stagingDirectory,
            "LOCALAGENT_TOOLS": Tool.allCases.filter(tools.contains).map(\.rawValue).joined(separator: " "),
        ]
        for (id, title) in stepTitles {
            environment["LOCALAGENT_STEP_\(id)"] = title
        }
        for (id, text) in messages {
            environment["LOCALAGENT_TEXT_\(id)"] = text
        }
        if usesDistributionKernel, let source = distribution?.kernelSource, source != .none {
            environment["LOCALAGENT_KERNEL"] = source.rawValue
        }
        if distribution == .nixos {
            environment["LOCALAGENT_NIXOS_CONFIGURATION"] = nixOSConfiguration(stateVersion: release?.versionID ?? "")
            environment["LOCALAGENT_NIXOS_MODULE"] = nixOSModule(usesDistributionKernel: usesDistributionKernel, tools: tools)
        }
        return LinuxProcess.Configuration(
            executablePath: interpreter,
            arguments: ["-c", script, "localagent-setup"],
            environment: environment,
            workingDirectory: "/",
            standardInput: .null,
            standardOutput: .terminal(terminal),
            standardError: .terminal(terminal)
        )
    }

    /// The titles of the script's steps, which it prints as `==> Title` lines.
    static let stepTitles: KeyValuePairs<String, String> = [
        "kernel": "Registering Kernel",
        "locale": "Generating Locales",
        "keyring": "Initializing Keyring",
        "packages": "Installing Packages",
        "nixos": "Building System",
        "account": "Configuring Account",
        "cleanup": "Cleaning Up",
    ]

    private static let messages: KeyValuePairs<String, String> = [
        "error": "error:",
        "warning": "warning:",
        "not_installed": "%s is not installed.",
        "unrecognized_distribution": "The distribution is not recognized; skipping the selected software.",
    ]

    private static func nixOSConfiguration(stateVersion: String) -> String {
        """
        { modulesPath, ... }:

        {
          imports = [
            "${modulesPath}/virtualisation/lxc-container.nix"
            ./localagent.nix
          ];

          system.stateVersion = \(nixString(stateVersion));
        }

        """
    }

    private static func nixOSModule(usesDistributionKernel: Bool, tools: [Tool]) -> String {
        var lines = [
            "{ lib, pkgs, ... }:",
            "",
            "{",
            "  networking.hostName = \"\";",
            "  networking.useDHCP = false;",
            "  networking.dhcpcd.enable = false;",
            "  networking.resolvconf.enable = false;",
            "  networking.firewall.enable = false;",
            "",
            "  environment.etc.\"sysctl.d/55-nixos-aslr-entropy.conf\".enable = false;",
            "  environment.extraInit = ''",
            "    for localagent_profile in /etc/profile.d/*.sh; do",
            "      if [ -r \"$localagent_profile\" ]; then . \"$localagent_profile\"; fi",
            "    done",
            "    unset localagent_profile",
            "  '';",
            "",
            "  nix.settings.experimental-features = [ \"nix-command\" \"flakes\" ];",
            "  nix.settings.trusted-users = [ \"root\" ];",
            "  nixpkgs.flake.source = builtins.path { name = \"source\"; path = pkgs.path; };",
            "  nixpkgs.flake.setNixPath = false;",
            "  system.installer.channel.enable = false;",
            "",
            "  services.openssh.enable = false;",
        ]
        if usesDistributionKernel {
            lines += ["", "  boot.kernel.enable = lib.mkForce true;"]
        }
        var packages = usesDistributionKernel ? ["kmod"] : []
        packages += Tool.allCases.filter(tools.contains).flatMap { tool -> [String] in
            switch tool {
            case .buildEssentials: ["gcc", "gnumake"]
            case .git: ["git"]
            case .gnupg: ["gnupg"]
            case .python: ["(python3.withPackages (ps: [ ps.pip ]))"]
            }
        }
        if !packages.isEmpty {
            lines += ["", "  environment.systemPackages = with pkgs; [ \(packages.joined(separator: " ")) ];"]
        }
        lines += ["}", ""]
        return lines.joined(separator: "\n")
    }

    private static func nixString(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "${", with: "\\${")
        return "\"\(escaped)\""
    }

    static let script = #"""
    set -eu
    umask 022

    nixos_unit() {
        executable=$(sed -n 's/^ExecStart=\([^ ]*\).*/\1/p' "/etc/systemd/system/$1.service")
        "$executable"
    }

    nixos_activate() {
        "$1/sw/bin/unshare" --mount --propagation private "$1/sw/bin/sh" -c \
            '"$0/sw/bin/mount" -t devpts devpts /dev/pts && "$0/activate" && "$0/sw/bin/systemd-tmpfiles" --create -E' "$1"
        mkdir -p /run/wrappers
        nixos_unit suid-sgid-wrappers
    }

    if [ "$LOCALAGENT_DISTRIBUTION" = nixos ]; then
        while IFS= read -r line; do
            case $line in
            systemConfig=*)
                nixos_activate "${line#systemConfig=}"
                break
                ;;
            esac
        done < /sbin/init
    fi

    user=root
    progress=/var/lib/localagent/setup-progress
    [ -d /tmp ] || mkdir -m 1777 /tmp
    if [ "$LOCALAGENT_DISTRIBUTION" = openWrt ]; then
        mkdir -p /var/run /var/lock
        chmod 1777 /var/lock
    fi
    rm -rf /tmp/localagent.*
    work=$(mktemp -d /tmp/localagent.XXXXXX)
    policy_rc_d=
    if grep -qsx '# localagent' /usr/sbin/policy-rc.d; then
        policy_rc_d=/usr/sbin/policy-rc.d
    fi
    cleanup() {
        if [ -n "$policy_rc_d" ]; then
            rm -f "$policy_rc_d"
        fi
        rm -rf "$work"
    }
    trap cleanup EXIT

    step() {
        eval "title=\$LOCALAGENT_STEP_$1"
        printf '\n\033[1m==> %s\033[0m\n' "$title"
    }

    stage() {
        if [ -e "$progress" ]; then
            grep -qx "$1" "$progress" && return 0
            status=$?
            [ "$status" -eq 1 ] || exit "$status"
        fi
        "$1"
        sync
        mkdir -p "${progress%/*}"
        printf '%s\n' "$1" >> "$progress"
    }

    fail() {
        eval "format=\$LOCALAGENT_TEXT_$1"
        shift
        printf "\033[1;31m%s\033[0m $format\n" "$LOCALAGENT_TEXT_error" "$@" >&2
        exit 1
    }

    diagnostic() {
        printf '\033[1;31m%s\033[0m %s\n' "$LOCALAGENT_TEXT_error" "$1" >&2
        exit 1
    }

    warn() {
        eval "format=\$LOCALAGENT_TEXT_$1"
        shift
        printf "\033[1;33m%s\033[0m $format\n" "$LOCALAGENT_TEXT_warning" "$@" >&2
    }

    have() {
        command -v "$1" >/dev/null 2>&1
    }

    exists() {
        for candidate in "$@"; do
            [ -e "$candidate" ] && return 0
        done
        return 1
    }

    set_option() {
        mkdir -p "${1%/*}"
        if [ -f "$1" ] && grep -q "^$2=" "$1"; then
            sed -i "s|^$2=.*|$2=$3|" "$1"
        else
            printf '%s=%s\n' "$2" "$3" >> "$1"
        fi
    }

    mask() {
        for path in "$@"; do
            mkdir -p "${path%/*}"
            ln -sf /dev/null "$path"
        done
    }

    want_tool() {
        case "$tools" in
        *" $1 "*) return 0 ;;
        esac
        return 1
    }

    version_at_least() {
        version=${LOCALAGENT_VERSION_ID%%_*}
        version_major=${version%%.*}
        version_minor=${version#"$version_major"}
        version_minor=${version_minor#.}
        version_minor=${version_minor%%.*}
        [ "${version_major:-0}" -gt "$1" ] ||
            { [ "${version_major:-0}" -eq "$1" ] && [ "${version_minor:-0}" -ge "${2:-0}" ]; }
    }

    openmandriva_rock() {
        (. /etc/os-release && [ "${VERSION##* }" = Rock ])
    }

    has_recent_packages() {
        case "$LOCALAGENT_DISTRIBUTION" in
        alma | oracle | rhel | rocky) version_at_least 9 ;;
        debian) [ -z "$LOCALAGENT_VERSION_ID" ] || version_at_least 14 ;;
        mageia) version_at_least 11 ;;
        openMandriva) ! openmandriva_rock ;;
        ubuntu) version_at_least 26 ;;
        alt | devuan | parrot) return 1 ;;
        *) return 0 ;;
        esac
    }

    commit_s6() {
        s6 set commit
        if [ -d /run/s6-rc ]; then
            s6 live install
        else
            s6 live install --init
        fi
    }

    enable_service() {
        case "$init" in
        systemd) systemctl enable "$1.service" ;;
        openrc) rc-update add "$1" default ;;
        runit)
            mkdir -p /etc/runit/runsvdir/default
            if [ -d /etc/runit/sv ]; then
                ln -sfn "/etc/runit/sv/$1" "/etc/runit/runsvdir/default/$1"
            else
                ln -sfn "/etc/sv/$1" "/etc/runit/runsvdir/default/$1"
            fi
            ;;
        dinit) ln -sfn "/usr/lib/dinit.d/$1" "/etc/dinit.d/boot.d/$1" ;;
        s6)
            s6 set enable --pull-dependencies "$1-srv"
            commit_s6
            ;;
        procd) "/etc/init.d/$1" enable ;;
        slackware) chmod +x "/etc/rc.d/rc.$1" ;;
        sysvinit) update-rc.d "$1" defaults ;;
        esac
    }

    disable_service() {
        case "$init" in
        systemd) systemctl disable "$1.service" ;;
        openrc) rm -f "/etc/runlevels/default/$1" ;;
        runit) rm -f "/etc/runit/runsvdir/default/$1" ;;
        dinit) rm -f "/etc/dinit.d/boot.d/$1" ;;
        s6)
            s6 set disable "$1-srv"
            commit_s6
            ;;
        procd) "/etc/init.d/$1" disable ;;
        slackware) chmod -x "/etc/rc.d/rc.$1" ;;
        esac
    }

    pacman_hook() {
        mkdir -p /etc/pacman.d/hooks
        cat > "/etc/pacman.d/hooks/$1.hook" <<EOF
    [Trigger]
    Operation = Install
    Operation = Upgrade
    Type = Path
    Target = $2

    [Action]
    Description = Patching /$2 for Local Agent Shell...
    When = PostTransaction
    Exec = $3
    EOF
    }

    slackpkg_batch() {
        slackpkg_status=0
        slackpkg -batch=on -default_answer=y "$@" || slackpkg_status=$?
        case "$slackpkg_status" in
        0 | 20 | 50) ;;
        *) exit "$slackpkg_status" ;;
        esac
    }

    download() {
        url=$1
        output=$2
        shift 2
        localagent-fetch --progress "$@" "$url" > "$output.part"
        mv -f "$output.part" "$output"
    }

    require_sha256() {
        [ -n "$1" ] || diagnostic "$2: missing SHA-256 checksum"
        case "$1" in
        *[!0-9A-Fa-f]*) diagnostic "$2: non-hexadecimal SHA-256 checksum" ;;
        esac
        [ "${#1}" -eq 64 ] || diagnostic "$2: expected 64 SHA-256 digits, found ${#1}"
    }

    generate_locale() {
        step locale
        if ! grep -q '^en_US\.UTF-8 UTF-8' /etc/locale.gen; then
            if grep -q '^#[[:space:]]*en_US\.UTF-8 UTF-8' /etc/locale.gen; then
                sed -i 's/^#[[:space:]]*\(en_US\.UTF-8 UTF-8\)/\1/' /etc/locale.gen
            else
                printf 'en_US.UTF-8 UTF-8\n' >> /etc/locale.gen
            fi
        fi
        locale-gen
    }

    init_keyring() {
        step keyring
        pacman-key --init
        if [ -f /usr/share/pacman/keyrings/archlinuxarm.gpg ]; then
            pacman-key --populate archlinuxarm
        else
            pacman-key --populate
        fi
    }

    prepare_dnf() {
        grep -qs '^\[main\]' /etc/dnf/dnf.conf || printf '[main]\n' >> /etc/dnf/dnf.conf
        set_option /etc/dnf/dnf.conf max_parallel_downloads 5
        case "$LOCALAGENT_DISTRIBUTION" in
        alma)
            for repo in /etc/yum.repos.d/almalinux*.repo; do
                [ -f "$repo" ] || continue
                sed -i '/^mirrorlist=https:\/\/mirrors\.almalinux\.org\/mirrorlist\/[^?]*$/s/$/?protocol=https/' "$repo"
            done
            ;;
        openMandriva)
            for repo in /etc/yum.repos.d/openmandriva-*.repo; do
                [ -f "$repo" ] || continue
                sed -i 's|^baseurl=http://abf-downloads\.openmandriva\.org/|baseurl=https://abf-downloads.openmandriva.org/|' "$repo"
            done
            ;;
        mageia)
            sed -i -e 's|^#baseurl=https://mirrors\.kernel\.org/|baseurl=https://mirrors.kernel.org/|' -e 's|^mirrorlist=|#mirrorlist=|' /etc/yum.repos.d/*.repo
            ;;
        esac
    }

    prepare_artix() {
        case "$init" in
        dinit)
            for service in root-ro udev-trigger udevd-early udev-settle udevd; do
                printf 'type = internal\n' > "/etc/dinit.d/$service"
            done
            printf 'type = internal\noptions = starts-rwfs\n' > /etc/dinit.d/early-root-rw.target
            ;;
        s6)
            expression='/s6-linux-init -N/!s/s6-linux-init /&-N /'
            sed -i "$expression" /usr/bin/s6-init
            pacman_hook 90-localagent-s6-init usr/bin/s6-init "/usr/bin/sed -i '$expression' /usr/bin/s6-init"
            ;;
        esac
        disable_service dhcpcd
    }

    prepare_mageia() {
        [ ! -e /usr/share/locale/C.UTF-8/LC_CTYPE ] || return 0
        step locale
        dnf -y upgrade glibc
        [ -e /usr/share/locale/C.UTF-8/LC_CTYPE ] || dnf -y reinstall glibc
    }

    prepare_slackware() {
        sed -i -E -e 's/^(c5|c6|s0):/#&/' \
            -e 's|/sbin/genpowerfail start$|/sbin/shutdown -h now|' \
            -e 's|/sbin/genpowerfail stop$|/sbin/shutdown -c|' /etc/inittab
        ln -sf hostname /etc/HOSTNAME
        for service in rpc font keymap platform; do
            [ ! -x "/etc/rc.d/rc.$service" ] || disable_service "$service"
        done
        printf '%s\n' "$slackware_mirror" > /etc/slackpkg/mirrors
        localagent-fetch "${slackware_mirror}GPG-KEY" > "$work/GPG-KEY"
        gpg1 --import "$work/GPG-KEY"
        if ! have diff; then
            localagent-fetch "${slackware_mirror}CHECKSUMS.md5" > "$work/CHECKSUMS.md5"
            package=$(awk '$2 ~ /^\.\/slackware\/ap\/diffutils-[^/]+\.txz$/ { print substr($2, 3); exit }' "$work/CHECKSUMS.md5")
            [ -n "$package" ] || diagnostic "${slackware_mirror}CHECKSUMS.md5: no slackware/ap/diffutils-*.txz entry"
            archive="$work/${package##*/}"
            download "$slackware_mirror$package" "$archive"
            download "$slackware_mirror$package.asc" "$archive.asc"
            gpg1 --verify "$archive.asc" "$archive"
            installpkg "$archive"
        fi
    }

    regenerate_ssh_host_keys() {
        rm -f /etc/ssh/ssh_host_*
        ssh-keygen -A
    }

    reconcile_kernel() {
        [ -d "$LOCALAGENT_KERNEL_STAGING" ] || return 0
        step kernel
        case "$LOCALAGENT_DISTRIBUTION" in
        debian | devuan | kali | parrot | ubuntu)
            set_option /etc/initramfs-tools/update-initramfs.conf update_initramfs no
            export INITRD=No
            install_packages -f
            ;;
        alpine)
            set_option /etc/mkinitfs/mkinitfs.conf disable_trigger yes
            ;;
        arch)
            mask /etc/pacman.d/hooks/90-mkinitcpio-install.hook
            ;;
        alma | azure | centos | fedora | openSUSE | oracle | rocky)
            mask /etc/kernel/install.d/50-dracut.install /etc/kernel/install.d/20-grub.install
            rpm -i --justdb --nodeps --noscripts --notriggers --nodigest --nosignature --replacepkgs "$LOCALAGENT_KERNEL_STAGING"/*.rpm
            ;;
        esac
        rm -rf "$LOCALAGENT_KERNEL_STAGING"
    }

    has_kernel() {
        for kernel_modules in /nix/var/nix/profiles/system/kernel-modules/lib/modules/*; do
            if [ -f /nix/var/nix/profiles/system/kernel ] && [ -f "$kernel_modules/modules.dep" ]; then
                return 0
            fi
        done
        kernel_directories=
        kernel_releases=' '
        for kernel_modules in /lib/modules/* /usr/lib/modules/*; do
            kernel_release=${kernel_modules##*/}
            case $kernel_releases in
            *" $kernel_release "*) continue ;;
            esac
            if [ -f "$kernel_modules/modules.dep" ]; then
                kernel_directories="$kernel_directories $kernel_modules"
                kernel_releases="$kernel_releases$kernel_release "
            fi
        done
        set -- $kernel_directories
        for kernel_modules; do
            kernel_release=${kernel_modules##*/}
            kernel_suffix=${kernel_release##*-}
            kernel_images="$kernel_modules/vmlinuz $kernel_modules/Image /boot/vmlinuz-$kernel_release /boot/vmlinux-$kernel_release /boot/Image-$kernel_release /boot/kernel-$kernel_release"
            if [ "$kernel_suffix" != "$kernel_release" ] && [ -n "$kernel_suffix" ]; then
                kernel_images="$kernel_images /boot/vmlinuz-$kernel_suffix /boot/Image-$kernel_suffix-${kernel_release%-*}"
                [ $# -ne 1 ] || kernel_images="$kernel_images /boot/Image-$kernel_suffix"
            fi
            [ $# -ne 1 ] || kernel_images="$kernel_images /boot/Image.gz /boot/Image"
            for kernel_image in $kernel_images; do
                if [ -f "$kernel_image" ]; then
                    return 0
                fi
            done
        done
        return 1
    }

    has_init() {
        [ -e /sbin/init ] || return 1
        [ "$LOCALAGENT_DISTRIBUTION" != alpine ] || have openrc
    }

    detect_init() {
        if have systemctl; then
            init=systemd
        elif have rc-update; then
            init=openrc
        elif have dinitctl; then
            init=dinit
        elif have s6-rc; then
            init=s6
        elif [ -d /etc/runit/runsvdir ]; then
            init=runit
        elif [ -x /sbin/procd ]; then
            init=procd
        elif [ -f /etc/rc.d/rc.M ]; then
            init=slackware
        else
            init=sysvinit
        fi
    }

    add_init() {
        case "$LOCALAGENT_DISTRIBUTION" in
        alpine) add openrc ;;
        arch | openSUSE) add systemd-sysvcompat ;;
        debian | kali | parrot | ubuntu) add systemd-sysv ;;
        devuan) add sysvinit-core ;;
        alma | amazon | centos | fedora | mageia | openMandriva | oracle | rocky) add systemd ;;
        azure | rhel) add systemd shadow-utils ;;
        sles) add systemd shadow ;;
        esac
    }

    add_kernel() {
        case "$LOCALAGENT_DISTRIBUTION" in
        alt)
            set_option /etc/sysconfig/installkernel MAKE_INITRD /bin/true
            add kernel-image-for-vm
            ;;
        amazon)
            mask /etc/kernel/install.d/50-dracut.install /etc/kernel/install.d/20-grub.install
            add kernel
            ;;
        aosc)
            add linux+kernel
            ;;
        mageia)
            set_option /etc/sysconfig/installkernel NOENTRY yes
            set_option /etc/sysconfig/installkernel NOINITRD yes
            add kernel-server-latest
            ;;
        openMandriva)
            mask /etc/kernel/install.d/50-dracut.install
            add kernel-server
            ;;
        openWrt)
            add kmod-vsock-virtio
            ;;
        slackware)
            : > /.norun-os-initrd-mgr
            add kernel_armv8
            ;;
        chimera)
            add linux-lts '!base-full-firmware' '!base-full-kernel'
            ;;
        gentoo)
            mkdir -p /etc/portage/package.use
            printf 'sys-kernel/gentoo-kernel-bin -initramfs\n' > /etc/portage/package.use/localagent
            add sys-kernel/gentoo-kernel-bin
            ;;
        esac
    }

    add() {
        packages="$packages $*"
    }

    collect_packages() {
        packages=
        if ! has_init; then
            add_init
        fi
        if [ "${LOCALAGENT_KERNEL:-}" = container ] && ! has_kernel; then
            add_kernel
        fi
        if [ "$LOCALAGENT_DISTRIBUTION" = mageia ]; then
            have depmod || add kmod
            [ -e /usr/lib64/libkmod.so.2 ] || add lib64kmod2
        fi
        if [ "$LOCALAGENT_DISTRIBUTION" = openWrt ]; then
            have usermod || add shadow-usermod
            have su || add shadow-su
            [ -e /usr/share/terminfo/x/xterm-256color ] || add terminfo
        fi
        if want_tool build-essentials; then
            case "$LOCALAGENT_DISTRIBUTION" in
            alpine) add build-base ;;
            aosc) add devel-base ;;
            arch | artix | void) add base-devel ;;
            chimera) add clang gmake pkgconf ;;
            debian | devuan | kali | parrot | ubuntu) add build-essential ;;
            gentoo) ;;
            openMandriva) add clang make ;;
            slackware) add gcc gcc-g++ make guile gc kernel-headers ;;
            sles)
                if version_at_least 16; then
                    add gcc gcc-c++ make
                else
                    add gcc14 gcc14-c++ make
                fi
                ;;
            *) add gcc gcc-c++ make ;;
            esac
        fi
        if want_tool git && ! have git; then
            case "$LOCALAGENT_DISTRIBUTION" in
            alt) add git-core ;;
            gentoo) add dev-vcs/git ;;
            openWrt) add git git-http ;;
            slackware) add git curl brotli nghttp2 nghttp3 ngtcp2 cyrus-sasl ;;
            *) add git ;;
            esac
        fi
        if want_tool gnupg; then
            case "$LOCALAGENT_DISTRIBUTION" in
            alma | amazon | azure | centos | fedora | mageia | openWrt | oracle | rhel | rocky) have gpg || add gnupg2 ;;
            alt) have gpg2 || add gnupg2 ;;
            gentoo) have gpg || add app-crypt/gnupg ;;
            openSUSE | sles) have gpg || add gpg2 ;;
            slackware) have gpg || add gnupg2 gnutls libassuan libgcrypt libksba libtasn1 nettle npth p11-kit cyrus-sasl sqlite icu4c ;;
            *) have gpg || add gnupg ;;
            esac
        fi
        if want_tool python; then
            case "$LOCALAGENT_DISTRIBUTION" in
            alpine) add python3 py3-pip ;;
            alt) add python3 python3-module-pip ;;
            aosc) add python-3 pip ;;
            arch | artix | chimera) add python python-pip ;;
            debian | devuan | kali | parrot | ubuntu) add python3 python3-pip python3-venv ;;
            gentoo) add dev-python/pip ;;
            openMandriva) add python python-pip ;;
            slackware) add python3 python-pip sqlite icu4c gdbm ;;
            sles)
                if version_at_least 16; then
                    add python313 python313-pip
                else
                    add python311 python311-pip
                fi
                ;;
            *) add python3 python3-pip ;;
            esac
        fi
    }

    sync_packages() {
        [ -z "$packages_synced" ] || return 0
        packages_synced=1
        case "$LOCALAGENT_DISTRIBUTION" in
        debian | devuan | kali | parrot | ubuntu)
            if [ ! -e /usr/sbin/policy-rc.d ]; then
                mkdir -p /usr/sbin
                printf '#!/bin/sh\n# localagent\nexit 101\n' > /usr/sbin/policy-rc.d
                chmod 0755 /usr/sbin/policy-rc.d
                policy_rc_d=/usr/sbin/policy-rc.d
            fi
            apt-get update
            ;;
        alt | aosc)
            apt-get update
            ;;
        alpine | openWrt)
            apk update
            ;;
        chimera)
            apk update
            apk add chimera-repo-user
            apk update
            apk upgrade
            ;;
        gentoo)
            [ -d /var/db/repos/gentoo/profiles ] || emerge-webrsync
            ;;
        arch | artix)
            if [ -e /var/lib/pacman/db.lck ] && ! pgrep -x pacman >/dev/null 2>&1; then
                rm -f /var/lib/pacman/db.lck
            fi
            pacman -Sy --disable-download-timeout
            ;;
        alma | amazon | centos | fedora | mageia | openMandriva | oracle | rhel | rocky)
            if [ "$LOCALAGENT_DISTRIBUTION" = oracle ]; then
                dnf -y install "oraclelinux-release-el${LOCALAGENT_VERSION_ID%%.*}"
                rm -f /etc/yum.repos.d/base.repo /etc/yum.repos.d/base_latest.repo
            fi
            if [ "$LOCALAGENT_DISTRIBUTION" = openMandriva ] && ! openmandriva_rock; then
                dnf -y --setopt=install_weak_deps=False distro-sync
            fi
            ;;
        azure)
            tdnf makecache
            ;;
        openSUSE | sles)
            zypper --non-interactive refresh
            ;;
        slackware)
            slackpkg_batch update
            slackpkg_batch upgrade-all
            ;;
        void)
            xbps-install -Suy xbps
            ;;
        esac
    }

    install_packages() {
        sync_packages
        case "$LOCALAGENT_DISTRIBUTION" in
        aosc | debian | devuan | kali | parrot | ubuntu)
            apt-get install -y --no-install-recommends -o Dpkg::Options::=--force-confold "$@"
            ;;
        alt)
            apt-get install -y "$@"
            ;;
        alpine | chimera | openWrt)
            apk add "$@"
            ;;
        arch | artix)
            pacman -Su --noconfirm --needed --disable-download-timeout "$@"
            ;;
        gentoo)
            emerge --ask=n --getbinpkg --usepkg --noreplace "$@"
            ;;
        alma | amazon | centos | fedora | mageia | openMandriva | oracle | rhel | rocky)
            dnf -y --setopt=install_weak_deps=False install "$@"
            ;;
        azure)
            tdnf -y --setopt=install_weak_deps=False install "$@"
            ;;
        openSUSE | sles)
            zypper --non-interactive --no-refresh install --no-recommends --allow-downgrade "$@"
            ;;
        slackware)
            slackware_packages=
            for name in "$@"; do
                slackware_packages="$slackware_packages $(awk -v name="$name" '$2 == name { print $6; exit }' /var/lib/slackpkg/pkglist)"
            done
            slackpkg_batch install $slackware_packages
            ;;
        void)
            xbps-install -y "$@"
            ;;
        esac
    }

    remove_bundled_kernels() {
        mask /etc/pacman.d/hooks/90-mkinitcpio-install.hook /etc/pacman.d/hooks/60-mkinitcpio-remove.hook
        pacman -Qq > "$work/installed"
        if [ -n "${LOCALAGENT_KERNEL:-}" ]; then
            bundled=$(sed -nE '/^linux-(aarch64-(lts|headers)|firmware)/p' "$work/installed")
        else
            bundled=$(sed -nE '/^linux-(aarch64|firmware)/p' "$work/installed")
        fi
        if [ -n "$bundled" ]; then
            pacman -Rnsu --noconfirm $bundled
        fi
        rm -f /boot/initramfs-linux*.img
    }

    install_system_packages() {
        collect_packages
        if [ -n "$packages" ]; then
            step packages
            install_packages $packages
        fi
        case "$LOCALAGENT_DISTRIBUTION" in
        openWrt)
            if [ "${LOCALAGENT_KERNEL:-}" = container ]; then
                install_openwrt_kernel
            fi
            ;;
        slackware)
            rm -f /.norun-os-initrd-mgr
            ;;
        sles)
            for link in gcc:gcc-14 g++:g++-14 cc:gcc-14 c++:g++-14 python3:python3.11 pip3:pip3.11; do
                if [ ! -e "/usr/bin/${link%%:*}" ] && [ -x "/usr/bin/${link#*:}" ]; then
                    ln -s "${link#*:}" "/usr/bin/${link%%:*}"
                fi
            done
            ;;
        esac
        detect_init
        disable_firewall
    }

    disable_firewall() {
        [ "$init" = systemd ] || return 0
        for service in firewalld iptables ip6tables nftables ufw; do
            if systemctl --root=/ --quiet is-enabled "$service.service" 2>/dev/null; then
                disable_service "$service"
            fi
        done
    }

    openwrt_build_id() {
        case "$1" in
        *[!r0-9a-f-]*) printf '<invalid>' ;;
        r[0-9]*-[0-9a-f]*) printf '%.48s' "$1" ;;
        *) printf '<invalid>' ;;
        esac
    }

    install_openwrt_kernel() {
        case "$LOCALAGENT_VERSION_ID" in
        snapshot) directory=https://downloads.openwrt.org/snapshots/targets/armsr/armv8 ;;
        *) directory=https://downloads.openwrt.org/releases/$LOCALAGENT_VERSION_ID/targets/armsr/armv8 ;;
        esac
        for modules in /lib/modules/*; do
            set -- "$modules"/*.ko
            [ -e "$1" ] || continue
            if [ ! -e "$modules/Image" ]; then
                build=$(localagent-fetch "$directory/version.buildinfo")
                [ -n "$build" ] || diagnostic "OpenWrt armsr/armv8/version.buildinfo: empty build ID"
                installed_build=$(. /etc/os-release && printf '%s' "${BUILD_ID:-}")
                [ -n "$installed_build" ] || diagnostic "OpenWrt /etc/os-release: missing BUILD_ID"
                if [ "$build" != "$installed_build" ]; then
                    diagnostic "OpenWrt armsr/armv8/version.buildinfo ($(openwrt_build_id "$build")) does not match /etc/os-release BUILD_ID ($(openwrt_build_id "$installed_build"))"
                fi
                localagent-fetch "$directory/sha256sums" > "$work/sha256sums"
                kernel=$(sed -n 's/^.* \*\(openwrt-.*armsr-armv8-generic-kernel\.bin\)$/\1/p' "$work/sha256sums" | head -n 1)
                [ -n "$kernel" ] || diagnostic "OpenWrt sha256sums: no openwrt-*armsr-armv8-generic-kernel.bin entry"
                checksum=$(grep " \*$kernel\$" "$work/sha256sums" | cut -d ' ' -f 1)
                require_sha256 "$checksum" "OpenWrt sha256sums for armsr-armv8-generic-kernel.bin"
                download "$directory/$kernel" "$modules/Image" --sha256 "$checksum"
            fi
            for module in "$modules"/*.ko; do
                [ -e "$module" ] || continue
                dependencies=
                for dependency in $(tr '\0' '\n' < "$module" | sed -n 's/^depends=//p' | tr ',' ' '); do
                    dependencies="$dependencies $dependency.ko"
                done
                printf '%s:%s\n' "${module##*/}" "$dependencies"
            done > "$modules/modules.dep"
        done
    }

    remove_template_user() {
        template=$1
        [ "$template" != "$user" ] || return 0
        id "$template" >/dev/null 2>&1 || return 0
        userdel -r "$template"
    }

    set_password_hash() {
        if have usermod; then
            usermod -p "$2" "$1"
        else
            printf '%s:%s\n' "$1" "$2" | chpasswd -e
        fi
    }

    configure_passwords() {
        set_password_hash root '*'
    }

    configure_account() {
        step account
        case "$LOCALAGENT_DISTRIBUTION" in
        ubuntu)
            if [ "$user" != ubuntu ]; then
                remove_template_user ubuntu
                rm -f /etc/sudoers.d/90-cloud-init-users
            fi
            ;;
        arch)
            remove_template_user alarm
            ;;
        artix)
            if [ "$user" != armtix ]; then
                remove_template_user armtix
                sed -i '/^armtix[[:space:]]/d' /etc/sudoers
            fi
            ;;
        openMandriva)
            if [ -d /home/omv ] && id omv >/dev/null 2>&1; then
                chown -R omv: /home/omv
            fi
            remove_template_user omv
            if [ -f /usr/bin/sudo ]; then
                chmod 04111 /usr/bin/sudo
            fi
            ;;
        esac
        configure_passwords
    }

    configure_ssh() {
        [ -n "$LOCALAGENT_DISTRIBUTION" ] || return 0
        case "$LOCALAGENT_DISTRIBUTION" in
        debian | devuan | kali | parrot | ubuntu) ssh_service=ssh ;;
        *) ssh_service=sshd ;;
        esac
        case "$init:$LOCALAGENT_DISTRIBUTION" in
        systemd:*)
            for socket in ssh.socket sshd.socket; do
                if systemctl --root=/ --quiet is-enabled "$socket" 2>/dev/null; then
                    systemctl --root=/ disable "$socket"
                fi
            done
            if systemctl --root=/ --quiet is-enabled "$ssh_service.service" 2>/dev/null; then
                disable_service "$ssh_service"
            fi
            ;;
        procd:openWrt) ! have dropbear || disable_service dropbear ;;
        *:alt | *:artix | *:slackware) ! have sshd || disable_service sshd ;;
        esac
    }

    clean_caches() {
        step cleanup
        case "$LOCALAGENT_DISTRIBUTION" in
        alt | aosc | debian | devuan | kali | parrot | ubuntu) apt-get clean ;;
        arch | artix) rm -rf /var/cache/pacman/pkg/* ;;
        azure) tdnf clean all ;;
        chimera | openWrt) apk cache purge ;;
        gentoo) rm -rf /var/cache/binpkgs/* /var/cache/distfiles/* ;;
        nixos)
            nix-collect-garbage -d --quiet
            nix-store --optimise
            ;;
        slackware) rm -rf /var/cache/packages/* ;;
        void) rm -rf /var/cache/xbps/* ;;
        esac
    }

    build_nixos() {
        step nixos
        if [ -e /nix-path-registration ]; then
            nixos_unit register-nix-paths
        fi
        if [ -e /etc/systemd/system/nix-channel-init.service ]; then
            nixos_unit nix-channel-init
        fi
        mkdir -p /etc/nixos
        printf '%s' "$LOCALAGENT_NIXOS_CONFIGURATION" > /etc/nixos/configuration.nix
        printf '%s' "$LOCALAGENT_NIXOS_MODULE" > /etc/nixos/localagent.nix
        NIX_PATH=nixpkgs=/nix/var/nix/profiles/per-user/root/channels/nixos:nixos-config=/etc/nixos/configuration.nix \
            nixos-rebuild boot
        system=$(readlink -f /nix/var/nix/profiles/system)
        nixos_activate "$system"
    }

    configure_nixos_account() {
        step account
        configure_passwords
    }

    if [ -z "$LOCALAGENT_DISTRIBUTION" ] && [ -n "$LOCALAGENT_TOOLS" ]; then
        warn unrecognized_distribution
        LOCALAGENT_TOOLS=''
    fi
    tools=" $LOCALAGENT_TOOLS "
    detect_init
    slackware_mirror=https://slackware.uk/slackwarearm/slackwareaarch64-current/
    packages_synced=

    if [ "$LOCALAGENT_DISTRIBUTION" = oracle ] && [ -f /etc/pki/rpm-gpg/RPM-GPG-KEY-oracle ]; then
        sed -i 's|file:///RPM-GPG-KEY-oracle|file:///etc/pki/rpm-gpg/RPM-GPG-KEY-oracle|' /etc/yum.repos.d/*.repo
    fi
    stage reconcile_kernel
    case "$LOCALAGENT_DISTRIBUTION" in
    arch)
        stage generate_locale
        stage init_keyring
        ;;
    artix)
        stage generate_locale
        stage remove_bundled_kernels
        stage prepare_artix
        ;;
    chimera) mask /etc/tmpfiles.d/resolv.conf ;;
    alma | amazon | centos | fedora | openMandriva | oracle | rhel | rocky) prepare_dnf ;;
    mageia)
        prepare_dnf
        stage prepare_mageia
        ;;
    slackware)
        stage prepare_slackware
        stage regenerate_ssh_host_keys
        ;;
    esac

    if [ "$LOCALAGENT_DISTRIBUTION" = nixos ]; then
        stage build_nixos
        stage configure_nixos_account
        stage clean_caches
        rm -f "$progress"
        exit 0
    fi

    if [ -n "$LOCALAGENT_DISTRIBUTION" ]; then
        stage install_system_packages
    fi

    stage configure_account
    stage configure_ssh
    stage clean_caches
    rm -f "$progress"
    """#
}
