import AgentCore
import Foundation

/// An `InferenceProvider` that plays back scripted responses and records every request.
/// Adapted from harness's HarnessTesting.
public actor FakeProvider: InferenceProvider {
    /// One scripted response.
    public enum Script: Sendable {
        /// Emits the events, then finishes.
        case events([StreamEvent])
        /// Emits the events, then waits until the consumer cancels.
        case eventsThenHang([StreamEvent])
        /// Fails with the error.
        case failure(InferenceError)
    }

    private var scripts: [Script]
    public private(set) var requests: [ChatRequest] = []

    public init(_ scripts: [Script]) { self.scripts = scripts }

    nonisolated public func makeURLRequest(_ request: ChatRequest) throws -> URLRequest {
        URLRequest(url: URL(string: "http://fake.invalid")!)
    }

    nonisolated public func listModels() async throws -> [RemoteModel] { [RemoteModel(id: "fake")] }

    nonisolated public func stream(_ request: ChatRequest) -> AsyncThrowingStream<StreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                let script = await self.next(request)
                switch script {
                case .events(let events):
                    for event in events { continuation.yield(event) }
                    continuation.finish()
                case .eventsThenHang(let events):
                    for event in events { continuation.yield(event) }
                    while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(20)) }
                    continuation.finish()
                case .failure(let error):
                    continuation.finish(throwing: error)
                case nil:
                    continuation.finish(throwing: InferenceError.server("FakeProvider has no script left"))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func next(_ request: ChatRequest) -> Script? {
        requests.append(request)
        return scripts.isEmpty ? nil : scripts.removeFirst()
    }

    /// A text reply, reporting `promptTokens` as the prompt size.
    public static func reply(_ text: String, promptTokens: Int = 10) -> Script {
        .events([.started(completionID: "c", model: "fake"), .contentDelta(text), .usage(TokenUsage(promptTokens: promptTokens, completionTokens: 2)), .finished(.stop)])
    }

    /// One tool call.
    public static func toolCall(_ name: String, _ arguments: JSONValue, id: String = "call_\(UUID().uuidString.prefix(6))", promptTokens: Int = 10) -> Script {
        .events([
            .started(completionID: "c", model: "fake"),
            .toolCallDelta(index: 0, id: id, name: name, argumentsFragment: arguments.encodedString()),
            .usage(TokenUsage(promptTokens: promptTokens, completionTokens: 5)),
            .finished(.toolCalls),
        ])
    }
}
