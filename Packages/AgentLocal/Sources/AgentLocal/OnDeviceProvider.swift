import Foundation
import AgentCore

/// The provider behind the "On This iPhone" server: MLX for every downloaded model.
public struct OnDeviceProvider: InferenceProvider {
    public var mlx: MLXProvider

    public init(mlx: MLXProvider = MLXProvider()) {
        self.mlx = mlx
    }

    /// Makes on-device models available to the chat engine, the model picker and status checks.
    /// Call once at launch.
    public static func register() {
        ProviderFactory.registerOnDeviceProvider { _ in OnDeviceProvider() }
    }

    public func makeURLRequest(_ request: ChatRequest) throws -> URLRequest {
        throw InferenceError.invalidRequest("On-device models don't use HTTP.")
    }

    public func listModels() async throws -> [RemoteModel] {
        try await mlx.listModels()
    }

    public func stream(_ request: ChatRequest) -> AsyncThrowingStream<StreamEvent, Error> {
        mlx.stream(request)
    }
}
