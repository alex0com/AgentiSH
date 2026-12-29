import Foundation
import Observation

/// What a container printed while it was set up or booted: terminal output with escape sequences, kept to
/// the last 256 KB.
@MainActor
@Observable
public final class ConsoleLog {
    public private(set) var data = Data()
    /// Changes whenever output is added, for views that follow the log.
    public private(set) var revision = 0
    /// Bytes appended since the log was made (cleared or not), for readers that follow it.
    public private(set) var appendedCount = 0
    private let limit: Int

    public init(limit: Int = 256 << 10) {
        self.limit = limit
    }

    public func append(_ chunk: Data) {
        guard !chunk.isEmpty else { return }
        data.append(chunk)
        appendedCount += chunk.count
        if data.count > limit {
            data.removeFirst(data.count - limit / 2)
        }
        revision += 1
    }

    /// A line of its own in bold, the way the setup script shows its steps.
    public func appendStep(_ title: String) {
        append(Data("\r\n\u{1B}[1m==> \(title)\u{1B}[0m\r\n".utf8))
    }

    /// What was appended after `count` bytes (as much of it as the log still has).
    public func output(after count: Int) -> Data {
        let new = appendedCount - count
        guard new > 0 else { return Data() }
        return data.suffix(min(new, data.count))
    }

    public func clear() {
        data = Data()
        revision += 1
    }

    /// The text without escape sequences and carriage-return redraws.
    public var plainText: String { Self.plain(data) }

    /// The last `count` non-empty lines of the plain text.
    public func lastLines(_ count: Int) -> String {
        plainText.split(separator: "\n").suffix(count).joined(separator: "\n")
    }

    nonisolated static func plain(_ data: Data) -> String {
        let text = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n")
        var output = ""
        var line = ""
        var iterator = text.unicodeScalars.makeIterator()
        while let scalar = iterator.next() {
            switch scalar {
            case "\u{1B}":
                // CSI sequences end with a letter; others (charset, keypad) are two characters.
                guard let next = iterator.next() else { break }
                if next == "[" {
                    while let c = iterator.next(), !(c.properties.isAlphabetic || c == "~" || c == "@") {}
                } else if next == "]" {
                    // OSC: up to BEL or ST.
                    while let c = iterator.next(), c != "\u{07}", c != "\u{1B}" {}
                }
            case "\r":
                line = ""
            case "\n":
                output += line.trimmingCharacters(in: .whitespaces) + "\n"
                line = ""
            case "\u{08}":
                if !line.isEmpty { line.removeLast() }
            default:
                if scalar.value >= 0x20 || scalar == "\t" {
                    line.unicodeScalars.append(scalar)
                }
            }
        }
        output += line
        return output.split(separator: "\n", omittingEmptySubsequences: true).joined(separator: "\n")
    }
}
