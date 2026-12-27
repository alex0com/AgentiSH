import Foundation

/// The text replacement behind edit_file, with the fallbacks small models need: line numbers
/// copied from read_file, and indentation or trailing spaces that don't match exactly.
enum TextEdit {
    struct Updated: Equatable {
        var text: String
        /// How many places were replaced.
        var count: Int
    }

    enum Outcome: Equatable {
        /// `firstLine` is the 1-based line where the first replacement starts.
        case success(Updated, note: String?, firstLine: Int)
        /// The message may contain `{file}`, replaced with the file's name by the caller.
        case failure(String)
    }

    static func apply(to original: String, oldText: String, newText: String, replaceAll: Bool) -> Outcome {
        var old = oldText
        var new = newText
        if original.contains("\r\n") {
            old = old.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "\r\n")
            new = new.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "\r\n")
        }

        // 1. Exact match.
        if let outcome = exact(original, old: old, new: new, replaceAll: replaceAll, note: nil) { return outcome }

        // 2. Line numbers copied from read_file ("12  text").
        if let stripped = strippingLineNumbers(old) {
            let strippedNew = strippingLineNumbers(new) ?? new
            if let outcome = exact(original, old: stripped, new: strippedNew, replaceAll: replaceAll, note: "removed line numbers copied from read_file") {
                return outcome
            }
            old = stripped
            new = strippedNew
        }

        // 3. The same lines with different indentation or trailing spaces.
        if let outcome = looseLines(original, old: old, new: new, replaceAll: replaceAll) { return outcome }

        return .failure(notFound(original, old: old))
    }

    // MARK: Matching

    private static func exact(_ original: String, old: String, new: String, replaceAll: Bool, note: String?) -> Outcome? {
        let ranges = original.ranges(of: old)
        guard !ranges.isEmpty else { return nil }
        if ranges.count > 1 && !replaceAll {
            let lines = ranges.prefix(10).map { String(lineNumber(of: $0.lowerBound, in: original)) }.joined(separator: ", ")
            return .failure("old_text matches \(ranges.count) places in {file} (lines \(lines)). Include more of the surrounding lines in old_text so it matches one place, or set replace_all to true.")
        }
        let firstLine = lineNumber(of: ranges[0].lowerBound, in: original)
        let text = replaceAll ? original.replacingOccurrences(of: old, with: new) : original.replacingCharacters(in: ranges[0], with: new)
        return .success(Updated(text: text, count: replaceAll ? ranges.count : 1), note: note, firstLine: firstLine)
    }

    /// Compares lines with leading and trailing whitespace removed, and re-indents `new` to the
    /// file's indentation.
    private static func looseLines(_ original: String, old: String, new: String, replaceAll: Bool) -> Outcome? {
        let separator = original.contains("\r\n") ? "\r\n" : "\n"
        var fileLines = original.components(separatedBy: separator)
        let oldLines = trimmedBlankEdges(old.components(separatedBy: separator))
        guard !oldLines.isEmpty, oldLines.count <= fileLines.count else { return nil }
        let wanted = oldLines.map { $0.trimmingCharacters(in: .whitespaces) }
        guard wanted.contains(where: { !$0.isEmpty }) else { return nil }

        var starts: [Int] = []
        var index = 0
        while index + wanted.count <= fileLines.count {
            let window = fileLines[index..<(index + wanted.count)].map { $0.trimmingCharacters(in: .whitespaces) }
            if window == wanted {
                starts.append(index)
                index += wanted.count
            } else {
                index += 1
            }
        }
        guard !starts.isEmpty else { return nil }
        if starts.count > 1 && !replaceAll {
            let lines = starts.prefix(10).map { String($0 + 1) }.joined(separator: ", ")
            return .failure("old_text matches \(starts.count) places in {file} (lines \(lines)). Include more of the surrounding lines in old_text so it matches one place, or set replace_all to true.")
        }
        let oldIndent = leadingWhitespace(oldLines.first { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? "")
        let newLines = trimmedBlankEdges(new.components(separatedBy: separator))
        for start in starts.reversed() {
            let fileIndent = leadingWhitespace(fileLines[start..<(start + wanted.count)].first { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? "")
            let reindented = newLines.map { line -> String in
                if line.trimmingCharacters(in: .whitespaces).isEmpty { return line }
                return line.hasPrefix(oldIndent) ? fileIndent + line.dropFirst(oldIndent.count) : line
            }
            fileLines.replaceSubrange(start..<(start + wanted.count), with: reindented)
        }
        return .success(
            Updated(text: fileLines.joined(separator: separator), count: starts.count),
            note: "matched ignoring spaces at the start and end of lines",
            firstLine: starts[0] + 1
        )
    }

    /// The closest places in the file, to show the model what the text really looks like.
    private static func notFound(_ original: String, old: String) -> String {
        let fileLines = original.components(separatedBy: "\n").map { $0.replacingOccurrences(of: "\r", with: "") }
        let oldLines = trimmedBlankEdges(old.replacingOccurrences(of: "\r", with: "").components(separatedBy: "\n"))
        let base = "old_text wasn't found in {file}. It must match the file exactly, including spaces and indentation."
        guard !oldLines.isEmpty, !fileLines.isEmpty else { return base + " Read the file with read_file and copy the exact text." }
        let size = min(oldLines.count, fileLines.count)
        let wanted = oldLines.prefix(size).map(tokens)
        var scored: [(start: Int, score: Double)] = []
        for start in 0...(fileLines.count - size) {
            var score = 0.0
            for offset in 0..<size {
                score += similarity(wanted[offset], tokens(fileLines[start + offset]))
            }
            if score > 0 { scored.append((start, score / Double(size))) }
        }
        var chosen: [Int] = []
        for candidate in scored.sorted(by: { $0.score > $1.score }) where candidate.score >= 0.3 {
            if chosen.contains(where: { abs($0 - candidate.start) < size }) { continue }
            chosen.append(candidate.start)
            if chosen.count == 3 { break }
        }
        guard !chosen.isEmpty else { return base + " Read the file with read_file and copy the exact text." }
        var message = base + " Closest matches:"
        for start in chosen.sorted() {
            let end = start + size
            message += "\n\nlines \(start + 1)-\(end):"
            for number in (start + 1)...end {
                message += "\n\(number)  \(fileLines[number - 1])"
            }
        }
        return message + "\n\nCopy the text from the file without the line numbers."
    }

    // MARK: Helpers

    /// `old` without "  12  " prefixes, if every non-empty line has one.
    static func strippingLineNumbers(_ text: String) -> String? {
        let lines = text.components(separatedBy: "\n")
        let pattern = try! NSRegularExpression(pattern: #"^\s*\d+(?:  |\t|: |\| |:\t)"#)
        var stripped: [String] = []
        var numbered = 0
        for line in lines {
            if line.trimmingCharacters(in: .whitespaces).isEmpty { stripped.append(line); continue }
            let range = NSRange(line.startIndex..., in: line)
            guard let match = pattern.firstMatch(in: line, range: range), let swiftRange = Range(match.range, in: line) else { return nil }
            stripped.append(String(line[swiftRange.upperBound...]))
            numbered += 1
        }
        return numbered > 0 ? stripped.joined(separator: "\n") : nil
    }

    static func lineNumber(of index: String.Index, in text: String) -> Int {
        text[..<index].reduce(1) { $1 == "\n" ? $0 + 1 : $0 }
    }

    private static func trimmedBlankEdges(_ lines: [String]) -> [String] {
        var lines = lines
        while let first = lines.first, first.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeFirst() }
        while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeLast() }
        return lines
    }

    private static func leadingWhitespace(_ line: String) -> String {
        String(line.prefix { $0 == " " || $0 == "\t" })
    }

    private static func tokens(_ line: String) -> Set<Substring> {
        Set(line.split { !$0.isLetter && !$0.isNumber && $0 != "_" })
    }

    private static func similarity(_ a: Set<Substring>, _ b: Set<Substring>) -> Double {
        if a.isEmpty && b.isEmpty { return 0 }
        let union = a.union(b).count
        return union == 0 ? 0 : Double(a.intersection(b).count) / Double(union)
    }
}
