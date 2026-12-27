import Foundation

/// Maps paths the model uses (guest paths in iSH) to files the app can reach directly.
///
/// The app's `Documents/Projects` folder is mounted in iSH at `/projects`, so a project is
/// `/projects/<slug>` inside iSH and `Documents/Projects/<slug>` on the device. File tools work on
/// those host files natively (fast, and the same in tests). Any other path (`/etc`, `/usr`, …)
/// lives in iSH's fakefs, whose metadata is in `meta.db`, so it is only ever touched through
/// commands in iSH, never written from outside.
public struct GuestPaths: Sendable, Hashable {
    /// Where the projects folder is mounted inside iSH.
    public static let projectsMount = "/projects"
    /// The guest home folder (`~`).
    public static let home = "/root"

    /// `Documents/Projects` on the device.
    public var projectsHost: URL
    /// The project's folder name.
    public var slug: String

    public init(projectsHost: URL, slug: String) {
        self.projectsHost = projectsHost.standardizedFileURL
        self.slug = slug
    }

    /// The project folder inside iSH.
    public var projectGuest: String { "\(Self.projectsMount)/\(slug)" }
    /// The project folder on the device.
    public var projectHost: URL { projectsHost.appendingPathComponent(slug, isDirectory: true) }

    /// Where a path the model gave points.
    public enum Location: Sendable, Hashable {
        /// Inside `/projects`: a file the app reads and writes directly.
        case host(URL, guest: String)
        /// Anywhere else: reached through commands in iSH.
        case guest(String)

        public var guestPath: String {
            switch self {
            case .host(_, let guest): guest
            case .guest(let path): path
            }
        }
    }

    /// Resolves a path: relative paths start at the project folder, `~` is `/root`, and `.` and
    /// `..` are applied. A path inside `/projects` whose symlinks lead outside it is treated as a
    /// guest path, so host file access never leaves the projects folder.
    public func resolve(_ raw: String) -> Location {
        var path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if path.isEmpty || path == "." { path = projectGuest }
        if path == "~" {
            path = Self.home
        } else if path.hasPrefix("~/") {
            path = Self.home + path.dropFirst(1)
        } else if !path.hasPrefix("/") {
            path = projectGuest + "/" + path
        }
        let guest = Self.normalize(path)
        let mount = Self.projectsMount
        guard guest == mount || guest.hasPrefix(mount + "/") else { return .guest(guest) }
        let relative = String(guest.dropFirst(mount.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let host = relative.isEmpty ? projectsHost : projectsHost.appendingPathComponent(relative)
        // Symlinks are followed for the existing part of the path; a link out of the projects
        // folder sends the path through iSH instead.
        let resolvedRoot = Self.resolvingExistingPart(projectsHost)
        let resolved = Self.resolvingExistingPart(host)
        guard resolved == resolvedRoot || resolved.hasPrefix(resolvedRoot + "/") else { return .guest(guest) }
        return .host(host, guest: guest)
    }

    /// Resolves symlinks in the longest existing prefix of `url` and appends the rest unchanged
    /// (`resolvingSymlinksInPath` leaves paths that don't exist yet untouched).
    static func resolvingExistingPart(_ url: URL) -> String {
        var existing = url.standardizedFileURL
        var rest: [String] = []
        while !FileManager.default.fileExists(atPath: existing.path), existing.pathComponents.count > 1 {
            rest.insert(existing.lastPathComponent, at: 0)
            existing.deleteLastPathComponent()
        }
        var path = existing.resolvingSymlinksInPath().path
        for component in rest { path += (path.hasSuffix("/") ? "" : "/") + component }
        return path
    }

    /// A guest path as the model should see it: relative to the project when inside it.
    public func display(_ guest: String) -> String {
        if guest == projectGuest { return "." }
        if guest.hasPrefix(projectGuest + "/") { return String(guest.dropFirst(projectGuest.count + 1)) }
        return guest
    }

    /// A host URL inside the projects folder as a guest path.
    public func guestPath(forHost url: URL) -> String {
        let root = projectsHost.path
        let path = url.standardizedFileURL.path
        guard path.hasPrefix(root) else { return path }
        let relative = path.dropFirst(root.count).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return relative.isEmpty ? Self.projectsMount : Self.projectsMount + "/" + relative
    }

    /// POSIX-style normalization of an absolute path: no empty, `.` or `..` components.
    static func normalize(_ path: String) -> String {
        var parts: [Substring] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            switch part {
            case ".": continue
            case "..": if !parts.isEmpty { parts.removeLast() }
            default: parts.append(part)
            }
        }
        return "/" + parts.joined(separator: "/")
    }
}
