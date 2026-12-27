import Foundation

/// Shell-style patterns: `*` and `?` within a path component, `**` across folders, `[abc]` and
/// `{a,b}`.
public struct Glob: Sendable {
    public let pattern: String
    private let regex: NSRegularExpression?

    public init(_ pattern: String) {
        self.pattern = pattern
        regex = try? NSRegularExpression(pattern: "^" + Self.regexSource(pattern) + "$")
    }

    /// Whether the pattern names a path (has a `/`) rather than just a file name.
    public var matchesPaths: Bool { pattern.contains("/") }

    public func matches(_ string: String) -> Bool {
        guard let regex else { return false }
        return regex.firstMatch(in: string, range: NSRange(string.startIndex..., in: string)) != nil
    }

    static func regexSource(_ pattern: String) -> String {
        var output = ""
        var chars = Array(pattern)
        // `./src/*.py` and `src/*.py` mean the same.
        if chars.starts(with: [".", "/"]) { chars.removeFirst(2) }
        var index = 0
        var braceDepth = 0
        while index < chars.count {
            let char = chars[index]
            switch char {
            case "*":
                if index + 1 < chars.count, chars[index + 1] == "*" {
                    if index + 2 < chars.count, chars[index + 2] == "/" {
                        output += "(?:.*/)?"
                        index += 3
                    } else {
                        output += ".*"
                        index += 2
                    }
                    continue
                }
                output += "[^/]*"
            case "?":
                output += "[^/]"
            case "[":
                if let close = chars[(index + 1)...].firstIndex(of: "]") {
                    var set = String(chars[(index + 1)..<close])
                    if set.hasPrefix("!") { set = "^" + set.dropFirst() }
                    output += "[" + set.replacingOccurrences(of: "\\", with: "\\\\") + "]"
                    index = close + 1
                    continue
                }
                output += "\\["
            case "{":
                braceDepth += 1
                output += "(?:"
            case "}" where braceDepth > 0:
                braceDepth -= 1
                output += ")"
            case "," where braceDepth > 0:
                output += "|"
            default:
                output += NSRegularExpression.escapedPattern(for: String(char))
            }
            index += 1
        }
        return output
    }
}
