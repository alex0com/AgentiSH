import Foundation
import MLX
import MLXLMCommon

/// Counts generated tokens as they're sampled, including tokens mlx-swift-lm doesn't stream as
/// text (it holds back a tool call until it's complete), so the app can show progress.
final class TokenCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private var lastReport = 0.0
    private let report: @Sendable (Int) -> Void

    /// `report` gets the running total, at most about ten times a second.
    init(report: @escaping @Sendable (Int) -> Void) {
        self.report = report
    }

    func increment() {
        let now = ProcessInfo.processInfo.systemUptime
        let send: Int? = lock.withLock {
            count += 1
            guard now - lastReport >= 0.1 else { return nil }
            lastReport = now
            return count
        }
        if let send { report(send) }
    }

    var total: Int { lock.withLock { count } }
}

/// A logit processor that leaves the logits alone and counts sampled tokens.
struct TokenCountingProcessor: LogitProcessor {
    let counter: TokenCount

    mutating func prompt(_ prompt: MLXArray) {}

    func process(logits: MLXArray) -> MLXArray { logits }

    mutating func didSample(token: MLXArray) {
        counter.increment()
    }
}
