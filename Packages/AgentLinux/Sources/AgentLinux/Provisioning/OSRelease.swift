// Adapted from Swipterm (https://github.com/swipt-automation/Swipterm, Provisioning/OSRelease.swift),
// copyright (C) 2026 nekohasekai, GPLv3.

import Foundation

/// `/etc/os-release`: which distribution and release a root is.
public struct OSRelease: Sendable, Hashable, Codable {
    public let id: String
    public let idLike: [String]
    public let versionID: String?
    public let versionCodename: String?
    /// For example "Debian GNU/Linux 13 (trixie)".
    public let prettyName: String?

    public init(_ text: String) {
        var fields: [String: String] = [:]
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.hasPrefix("#"), let separator = line.firstIndex(of: "=") else { continue }
            var value = String(line[line.index(after: separator)...])
            if value.count >= 2, let quote = value.first, quote == "\"" || quote == "'", value.last == quote {
                value = String(value.dropFirst().dropLast())
            }
            fields[String(line[..<separator])] = value
        }
        id = fields["ID"]?.lowercased() ?? ""
        versionID = fields["VERSION_ID"].flatMap { $0.isEmpty ? nil : $0 }
        versionCodename = fields["VERSION_CODENAME"].flatMap { $0.isEmpty ? nil : $0 }
        idLike = fields["ID_LIKE"]?.lowercased().split(separator: " ").map(String.init) ?? []
        prettyName = fields["PRETTY_NAME"].flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Reads `/etc/os-release` (or `/usr/lib/os-release`) with `read`.
    static func read(_ read: (String) throws -> Data?) throws -> OSRelease? {
        for path in ["/etc/os-release", "/usr/lib/os-release"] {
            if let data = try read(path) {
                return OSRelease(String(decoding: data, as: UTF8.self))
            }
        }
        return nil
    }

    public var distribution: LinuxDistribution? {
        switch id {
        case "almalinux": .alma
        case "alpine": .alpine
        case "altlinux": .alt
        case "amzn": .amazon
        case "aosc": .aosc
        case "arch", "archarm": .arch
        case "artix": .artix
        case "azurelinux", "mariner": .azure
        case "centos": .centos
        case "chimera": .chimera
        case "debian": .debian
        case "devuan": .devuan
        case "fedora": .fedora
        case "gentoo": .gentoo
        case "kali": .kali
        case "mageia": .mageia
        case "nixos": .nixos
        case "openmandriva": .openMandriva
        case "opensuse-leap", "opensuse-tumbleweed": .openSUSE
        case "openwrt": .openWrt
        case "ol": .oracle
        case "parrot": .parrot
        case "rhel": .rhel
        case "rocky": .rocky
        case "slackware": .slackware
        case "sles": .sles
        case "ubuntu": .ubuntu
        case "void": .void
        default: nil
        }
    }

    var isTumbleweed: Bool {
        id == "opensuse-tumbleweed"
    }

    var majorVersion: String? {
        versionID?.split(separator: ".").first.map(String.init)
    }
}
