import Foundation

/// Bounds a tool result to a UTF-8 byte budget. The bound applies to the complete returned text,
/// truncation note included, and never splits a character.
public enum OutputCap {
    public static func apply(_ text: String, limit: Int) -> String {
        let total = text.utf8.count
        guard total > limit else { return text }
        guard limit > 0 else { return "" }
        let marker = { (omitted: Int) in "\n\n[… \(omitted) bytes omitted …]\n\n" }
        // The marker's own length depends on the omitted count; size it for the worst case.
        let markerBudget = marker(total).utf8.count
        guard limit > markerBudget + 2 else { return prefix(text, bytes: limit) }
        let room = limit - markerBudget
        let head = prefix(text, bytes: room * 6 / 10)
        let tail = suffix(text, bytes: room - head.utf8.count)
        return head + marker(total - head.utf8.count - tail.utf8.count) + tail
    }

    /// The longest prefix of whole characters within `bytes`.
    static func prefix(_ text: String, bytes: Int) -> String {
        var used = 0
        var end = text.startIndex
        for index in text.indices {
            let size = text[index...index].utf8.count
            if used + size > bytes { break }
            used += size
            end = text.index(after: index)
        }
        return String(text[..<end])
    }

    /// The longest suffix of whole characters within `bytes`.
    static func suffix(_ text: String, bytes: Int) -> String {
        var used = 0
        var start = text.endIndex
        for index in text.indices.reversed() {
            let size = text[index...index].utf8.count
            if used + size > bytes { break }
            used += size
            start = index
        }
        return String(text[start...])
    }
}
